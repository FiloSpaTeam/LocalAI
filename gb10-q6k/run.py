# SPDX-License-Identifier: MIT
"""Stream the Q6_K attention tensors of NemoChonk I-Quality to the local CUDA benchmark."""
import argparse
import collections
import math
from pathlib import Path
import re
import struct
import subprocess

MODEL = "NemoChonk-Nano-95B-A7B-Uncensored-APEX-I-Quality"
DEFAULT = Path("/var/lib/localai/models/llama-cpp/models") / MODEL / (MODEL + ".gguf")
EXPECTED = {(3072, 9216): 32, (3072, 4608): 32, (3072, 3072): 32,
            (3072, 1536): 32, (1536, 3072): 32, (3072, 4096): 8,
            (4096, 3072): 8, (3072, 256): 16}


def directory(f):
    def number(fmt):
        return struct.unpack("<" + fmt, f.read(struct.calcsize("<" + fmt)))[0]

    def skip(t, count=1):
        widths = (1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8)
        if t == 8:
            for _ in range(count):
                f.seek(number("Q"), 1)
        elif t < len(widths) and widths[t]:
            f.seek(widths[t] * count, 1)
        else:
            raise ValueError(f"unsupported metadata type {t}")

    def name():
        size = number("Q")
        if size > 4096:
            raise ValueError("invalid name length")
        return f.read(size).decode()

    if f.read(4) != b"GGUF" or number("I") not in (2, 3):
        raise ValueError("expected little-endian GGUF v2/v3")
    nt, nk = number("Q"), number("Q")
    alignment = 32
    for _ in range(nk):
        key, t = name(), number("I")
        if key == "general.alignment":
            if t != 4:
                raise ValueError("invalid alignment type")
            alignment = number("I")
            if not alignment or alignment & (alignment - 1):
                raise ValueError("invalid alignment")
        elif t == 9:
            skip(number("I"), number("Q"))
        else:
            skip(t)

    groups = collections.defaultdict(list)
    for _ in range(nt):
        key, rank = name(), number("I")
        if not 1 <= rank <= 4:
            raise ValueError("invalid tensor rank")
        dims = tuple(number("Q") for _ in range(rank))
        t, offset = number("I"), number("Q")
        if t == 14 and re.fullmatch(r"blk\.\d+\.attn_(q|k|v|output|gate)\.weight", key):
            if math.prod(dims[2:]) != 1 or offset % alignment:
                raise ValueError(key)
            groups[dims[:2]].append(offset)

    actual = {shape: len(items) for shape, items in groups.items()}
    if actual != EXPECTED:
        raise ValueError(f"unexpected Q6_K inventory {actual}")
    start = (f.tell() + alignment - 1) // alignment * alignment
    size = f.seek(0, 2)
    for (k, m), offsets in groups.items():
        if start + max(offsets) + k * m // 256 * 210 > size:
            raise ValueError("truncated tensor data")
    return start, groups


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path, nargs="?", default=DEFAULT)
    parser.add_argument("--check", action="store_true", help="inspect the directory only")
    args = parser.parse_args()
    with args.model.open("rb") as f:
        start, groups = directory(f)
        print(f"Q6_K tensors={sum(map(len, groups.values()))} data_offset={start}", flush=True)
        for k, m in EXPECTED:
            offsets = groups[k, m]
            size = k * m // 256 * 210
            print(f"K={k} M={m} tensors={len(offsets)} bytes={size * len(offsets)}", flush=True)
            if args.check:
                continue
            exe = Path(__file__).resolve().with_name("q6k-bench")
            with subprocess.Popen([str(exe), str(k), str(m), str(len(offsets))],
                                  stdin=subprocess.PIPE) as proc:
                with proc.stdin as stream:
                    for offset in offsets:
                        f.seek(start + offset)
                        data = f.read(size)
                        if len(data) != size:
                            raise ValueError("short read")
                        stream.write(data)
                if proc.wait():
                    raise SystemExit(f"benchmark failed for {k} x {m}")


if __name__ == "__main__":
    main()
