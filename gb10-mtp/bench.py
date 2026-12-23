# SPDX-License-Identifier: MIT
"""Single-stream MTP trials on an idle, dedicated DGX Spark profiling instance."""
import argparse
import contextlib
import csv
import hashlib
import json
import re
import signal
import statistics
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

PROFILE = "localai-gb10-profile"
MODEL = "NemoChonk-Nano-95B-A7B-Uncensored-APEX-I-Quality"
WEIGHTS = f"llama-cpp/models/{MODEL}/{MODEL}.gguf"
HEAD = f"llama-cpp/models/{MODEL}/mtp-NemoChonk-Nano-95B-A7B-Preview.gguf"
CASES = {"off": ("off", 0, 0), **{f"fixed{i}": ("fixed", i, 0) for i in range(1, 5)},
         "auto6": ("auto", 6, 0.75)}
TASKS = {
    "code": "Write a complete Python LRU cache with type hints, tests and a usage example.",
    "text": "Explain virtual memory, page tables and page faults in detail with worked examples.",
    "chat": "In italiano, aiutami a programmare sette giorni in Sardegna, con un itinerario dettagliato giorno per giorno.",
}
OPTIONS = ["use_jinja:true", "localai_int8_dense_wide:true", "localai_expert_pf:false",
           "paged_kv:true", "paged_preempt:true", "parallel:4", "cache_ram:12288", "cache_reuse:256"]
ACCEPT = re.compile(r"draft acceptance\s*=.*?\(\s*(\d+) accepted\s*/\s*(\d+) generated\)")


# Let in-flight Docker mutations finish before unwinding the cleanup contexts.
stop_requested = False


def request_stop(*_):
    global stop_requested
    stop_requested = True


def checkpoint():
    if stop_requested:
        raise SystemExit("Benchmark interrupted")


def docker(*args, data=None, timeout=600):
    result = subprocess.run(["docker", *args], input=data, text=True, start_new_session=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"docker {args[0]} failed: {result.stdout[-350:]}")
    return result.stdout.strip()


def api(container, path, body=None, timeout=480):
    args = ["exec", "-i", container, "curl", "-fsS", "--max-time", str(timeout),
            "-H", "Content-Type: application/json", "-H", "Extra-Usage: true"]
    if body is not None:
        args += ["--data-binary", "@-"]
    return json.loads(docker(*args, "http://127.0.0.1:8080" + path,
                             data=json.dumps(body) if body is not None else "", timeout=timeout+10))


def resident(container):
    return next((row for row in api(container, "/system").get("loaded_models") or []
                 if row["id"] == MODEL), None)


def config(case):
    mode, n, p = CASES[case]
    cfg = dict(name=MODEL, backend="llama-cpp-development", context_size=131072, threads=20,
               parameters={"model": WEIGHTS}, options=OPTIONS + [f"spec_mode:{mode}"])
    if n:
        cfg["draft_model"] = HEAD
        cfg["options"] += ["spec_type:draft-mtp", f"spec_n_max:{n}", f"spec_p_min:{p}"]
    return cfg


def verify(row, case):
    mode, n, p = CASES[case]
    if not row:
        raise RuntimeError("model not resident in profiling server")
    fit = row["memory_fit"]
    engine = row["engine_defaults"]
    draft = engine.get("drafting") or {}
    switches = {v["option"]: v["state"] for v in engine["switches"]}
    if (fit["context_size"] != 131072 or fit["gpu_layers"] != 41
            or switches.get("localai_expert_pf") != "off"
            or switches.get("localai_int8_dense_wide") != "on"):
        raise RuntimeError(f"unexpected backend settings for {case}")
    if draft.get("mode", "off") != mode or (n and (
            draft.get("n_max") != n or "draft-mtp" not in draft.get("types", [])
            or draft.get("p_min") != p)):
        raise RuntimeError(f"{case} effective drafting mismatch: {draft}")
    return draft


def chat(container, prompt, count, no_thinking=False):
    body = {
        "model": MODEL, "messages": [{"role": "user", "content": prompt}],
        "temperature": 0, "max_tokens": count, "stream": False}
    if no_thinking:
        body["metadata"] = {"enable_thinking": "false"}
    response = api(container, "/v1/chat/completions", body)
    if not response.get("choices"):
        raise RuntimeError(f"missing completion, error code {response.get('error', {}).get('code')}")
    return response


@contextlib.contextmanager
def release_profile():
    row = resident(PROFILE)
    if not row:
        raise RuntimeError("The profiling model must already be loaded")
    verify(row, "off")
    live = row.get("live") or {}
    if live.get("in_flight") != 0 or live.get("generating") != 0:
        raise RuntimeError("Profiling model is busy or idle status is unknown")
    checkpoint()
    try:
        api(PROFILE, "/backend/shutdown", {"model": MODEL})
        for _ in range(60):
            if not resident(PROFILE):
                break
            time.sleep(1)
        else:
            raise RuntimeError("profile unload timed out")
        checkpoint()
        yield
    finally:
        print("Restoring profiling model...", flush=True)
        api(PROFILE, "/backend/load", {"model": MODEL})
        verify(resident(PROFILE), "off")
        print("Profile restored.", flush=True)


@contextlib.contextmanager
def trial(image, models, backends, case):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "trial.yaml"
        path.write_text(json.dumps(config(case)))
        path.chmod(0o644)
        # Bind only the trial config and read-only assets. No profile data volume.
        name = "mtp-trial-" + uuid.uuid4().hex
        cid = None
        try:
            cid = docker("create", "--name", name, "--label", name, "--pull=never", "--network=none", "--gpus=all",
                         "--user=10001:10001", "--entrypoint=/local-ai",
                         "-v", f"{path}:/models/trial.yaml:ro",
                         "-v", f"{models}/llama-cpp:/models/llama-cpp:ro",
                         "-v", f"{backends}:/backends:ro",
                         "-e", "LOCALAI_LOG_LEVEL=debug", "-e", "LOCALAI_CONFIG_DIR=/tmp/mtp-config",
                         "-e", "LOCALAI_ADDRESS=127.0.0.1:8080", "-e", "LOCALAI_MODELS_PATH=/models",
                         "-e", "LOCALAI_BACKENDS_PATH=/backends", "-e", "LOCALAI_DATA_PATH=/data",
                         image, "run").splitlines()[-1]
            if not re.fullmatch("[a-f0-9]{64}", cid):
                raise RuntimeError("missing trial container ID")
            checkpoint()
            docker("start", cid)
            for _ in range(90):
                checkpoint()
                try:
                    api(cid, "/v1/models", timeout=3)
                    break
                except (RuntimeError, ValueError):
                    if docker("inspect", "-f", "{{.State.Running}}", cid) != "true":
                        raise RuntimeError("trial server exited")
                    time.sleep(1)
            else:
                raise RuntimeError("trial server did not start")
            yield cid
        except Exception:
            if not cid or not re.fullmatch("[a-f0-9]{64}", cid):
                raise
            lines = docker("logs", "--tail", "100", cid).splitlines()
            for line in lines:
                if re.search(r"failed to load|error loading model|out of memory|spec_mode:|permission denied|unknown flag", line, re.I):
                    print(line[:250])
            raise
        finally:
            if cid and re.fullmatch("[a-f0-9]{64}", cid):
                docker("rm", "-f", "-v", cid)
            else:
                # A failed client can lose the create response after the daemon succeeded.
                for owned in docker("ps", "-aq", "--no-trunc", "--filter", "label=" + name).splitlines():
                    if re.fullmatch("[a-f0-9]{64}", owned):
                        docker("rm", "-f", "-v", owned)


def counters(cid):
    return ACCEPT.findall(docker("logs", cid))


def fingerprint(value):
    if not value.strip():
        return None
    return hashlib.sha256(value.encode()).hexdigest()[:16]


def output_stats(choice):
    msg = choice["message"]
    content = msg.get("content") or ""
    reasoning = msg.get("reasoning")
    if reasoning is None:
        reasoning = msg.get("reasoning_content") or ""
    if not isinstance(content, str) or not isinstance(reasoning, str):
        raise ValueError("expected text-only completion")
    return dict(content_chars=len(content), reasoning_chars=len(reasoning),
                content_digest=fingerprint(content), reasoning_digest=fingerprint(reasoning),
                finish=choice.get("finish_reason"))


def measure(cid, case, task, repeat, no_thinking=False):
    before = len(counters(cid))
    response = chat(cid, f"Trial {repeat}. {TASKS[task]}", 256, no_thinking)
    usage = response["usage"]
    tokens = int(usage["completion_tokens"])
    ms = float(usage["timing_token_generation"])
    if tokens <= 0 or ms <= 0:
        raise RuntimeError("missing decode timings")
    time.sleep(0.25)
    matches = counters(cid)[before:]
    accepted, drafted = map(int, matches[0]) if len(matches) == 1 else (None, None)
    return dict(case=case, task=task, repeat=repeat, no_thinking_requested=no_thinking,
                tokens=tokens, decode_ms=ms, tps=round(tokens*1000/ms, 3),
                accepted=accepted, drafted=drafted, **output_stats(response["choices"][0]))


def summary(rows):
    baseline = {(r["task"], r["repeat"]): r["content_digest"] for r in rows
                if r["case"] == "off" and r["content_digest"]}
    print("case      code     text     chat   median_tps   acceptance   full_runs   visible   matches_off")
    for case in dict.fromkeys(r["case"] for r in rows):
        all_rows = [r for r in rows if r["case"] == case]
        visible = [r for r in all_rows if r["content_digest"]]
        pairs = [(r["content_digest"], baseline[r["task"], r["repeat"]]) for r in visible
                 if (r["task"], r["repeat"]) in baseline and case != "off"]
        matches = f"{sum(x == y for x, y in pairs)}/{len(pairs)}" if pairs else "n/a"
        valid = [r for r in all_rows if r["tokens"] == 256 and
                 (r["content_digest"] or (r["reasoning_digest"] and not r["no_thinking_requested"]))]
        def median(items):
            return f"{statistics.median(items):.2f}" if items else "n/a"
        cells = [median([r["tps"] for r in valid if r["task"] == task]) for task in TASKS]
        cells.append(median([r["tps"] for r in valid]))
        total = sum(r["drafted"] or 0 for r in valid)
        ratio = (f"{100*sum(r['accepted'] for r in valid)/total:.1f}%"
                 if total and all(r["drafted"] is not None for r in valid) else "n/a")
        print(f"{case:7}" + "".join(f"{cell:>9}" for cell in cells) +
              f"{ratio:>14}   {len(valid)}/{len(all_rows)}        {len(visible)}/{len(all_rows)}       {matches}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cases", nargs="+", choices=CASES, default=list(CASES))
    parser.add_argument("--rounds", type=int, default=3, choices=range(1, 11))
    parser.add_argument("--run", action="store_true", help="release and restore the idle profile model")
    parser.add_argument("--no-thinking", action="store_true", help="request enable_thinking=false")
    args = parser.parse_args()
    info = json.loads(docker("inspect", PROFILE))[0]
    mounts = {m["Destination"]: m for m in info["Mounts"]}
    if any(mounts[p]["RW"] for p in ("/models", "/backends")):
        raise RuntimeError("expected read-only profiling mounts")
    models, backends = (mounts[p]["Source"] for p in ("/models", "/backends"))
    for rel in (WEIGHTS, HEAD):
        if not (Path(models)/rel).is_file():
            raise FileNotFoundError(rel)
    verify(resident(PROFILE), "off")
    image = info["Image"]
    print("Image", image[:19], "cases", *args.cases, "rounds", args.rounds, flush=True)
    if not args.run:
        print("Preflight OK. Add --run to start.")
        return
    rows = []
    output = Path(f"mtp-{time.time_ns()}.csv")
    print("Results", output, flush=True)
    with output.open("x", newline="") as file, release_profile():
        for case in args.cases:
            checkpoint()
            print("Loading", case, flush=True)
            with trial(image, models, backends, case) as cid:
                chat(cid, "Explain CUDA scheduling in detail.", 64, args.no_thinking)
                print("Effective", verify(resident(cid), case), flush=True)
                for repeat in range(args.rounds):
                    tasks = list(TASKS)
                    shift = repeat % len(tasks)
                    for task in tasks[shift:] + tasks[:shift]:
                        checkpoint()
                        row = measure(cid, case, task, repeat, args.no_thinking)
                        if not rows:
                            writer = csv.DictWriter(file, fieldnames=row)
                            writer.writeheader()
                        writer.writerow(row)
                        file.flush()
                        rows.append(row)
                        print(row, flush=True)
                        if not row["content_digest"] and not row["reasoning_digest"]:
                            raise RuntimeError("empty message, see token count and finish reason in CSV")
                        if args.no_thinking and row["reasoning_digest"]:
                            raise RuntimeError("reasoning returned despite --no-thinking, check template support")
            summary(rows)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)
    main()
