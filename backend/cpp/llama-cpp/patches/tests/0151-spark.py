"""Build only ggml in a separate directory from the patched v9 source."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

def run(*args, **kwargs):
    print("+", *args, flush=True)
    subprocess.run(args, check=True, **kwargs)

parser = argparse.ArgumentParser()
parser.add_argument("--source", type=Path, default=Path("v9/llama"))
parser.add_argument("--run", action="store_true", help="Build ggml and run the paired GPU test")
parser.add_argument("--jobs", type=int, default=4)
args = parser.parse_args()
here = Path(__file__).resolve().parent
src = args.source.resolve()
patch = here.parent/"0151-cuda-mxfp4-gb10-repack.patch"
if not (src/"ggml/src/ggml-cuda/localai-mxfp4-gb10.cuh").is_file():
    raise SystemExit("Expected the patched v9 llama/ tree (through 0150).")
if args.jobs < 1:
    raise SystemExit("--jobs must be positive")
run("patch","--batch","--forward","--dry-run","-p1","-i",patch,cwd=src)
work = Path(tempfile.mkdtemp(prefix="gb10-0151-", dir=Path.cwd()))
print("Working directory",work,flush=True)
tree = work/"llama"
shutil.copytree(src/"ggml",tree/"ggml")
(tree/"src").mkdir()
shutil.copy2(src/"src/llama-model-loader.cpp",tree/"src")
run("patch","--batch","--forward","-p1","-i",patch,cwd=tree)
cuda = tree/"ggml/src/ggml-cuda"
families = sorted(cuda.glob("localai-pf-fam-*.cu"))
(cuda/"localai-pf-families.inc").write_text("".join(
    f"LOCALAI_PF_FAMILY({p.stem.removeprefix('localai-pf-fam-')})\n" for p in families))
env = dict(os.environ, LLAMA_LOCALAI_MXFP4_GB10="0", LLAMA_LOCALAI_MXFP4_GB10_REPACK="1")
run("g++","-std=c++17","-I",cuda,here/"0151-mxfp4-layout.cpp","-o",work/"layout")
run(work/"layout","on",env=env)
inc = tree/"ggml/include"
test = here/"0151-mxfp4-device.cpp"
run("g++","-std=c++17","-I",inc,"-fsyntax-only",test)
if not args.run:
    print("Host checks OK. Add --run for the CUDA build and tests.")
    raise SystemExit()
build = work/"build"
lib = build/"bin"
run("cmake","-S",tree/"ggml","-B",build,"-DCMAKE_BUILD_TYPE=Release",
    "-DCMAKE_CUDA_ARCHITECTURES=121a-real","-DGGML_CUDA=ON","-DGGML_CUDA_GRAPHS=ON",
    "-DGGML_CPU=OFF","-DGGML_BACKEND_DL=ON","-DBUILD_SHARED_LIBS=ON",
    "-DGGML_BUILD_TESTS=OFF","-DGGML_BUILD_EXAMPLES=OFF",f"-DCMAKE_LIBRARY_OUTPUT_DIRECTORY={lib}")
run("cmake","--build",build,"--target","ggml","--parallel",str(args.jobs))
run("g++","-std=c++17","-O2","-I",inc,test,"-L",lib,"-lggml","-lggml-base","-o",work/"compare")
env["LD_LIBRARY_PATH"] = str(lib) + (":" + env["LD_LIBRARY_PATH"] if env.get("LD_LIBRARY_PATH") else "")
for precision in ("q4","q8"):
    print("GGML_CUDA_MMQ_PREC",precision,flush=True)
    run(work/"compare",lib,env=dict(env,GGML_CUDA_MMQ_PREC=precision))
