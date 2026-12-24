"""Build the standalone SM 12.1 test from a fresh local llama.cpp extraction."""
from pathlib import Path
import subprocess
import sys

root = Path("llama")
patches = sorted(Path("backend/cpp/llama-cpp/patches").glob("*.patch"))
if not root.is_dir() or len(patches) != 82:
    raise SystemExit("Expected llama/ and 82 LocalAI patches.")
marker = root / "ggml/src/ggml-cuda/localai-mxfp4-gb10.cuh"
if not marker.exists():
    for patch in patches:
        with patch.open("rb") as f:
            subprocess.run(["patch", "--batch", "--forward", "-s", "-d", str(root), "-p1"],
                           stdin=f, check=True)
with open("kernels.cuh", "w") as out:
    subprocess.run([sys.executable, "generate.py", str(root)], stdout=out, check=True)
subprocess.run(["nvcc", "-O3", "-std=c++17", "-arch=sm_121a", "-use_fast_math",
                "-extended-lambda", "-lineinfo", "-Xptxas=-v", "-I.",
                "-Illama/ggml/include", "-Illama/ggml/src", "-Illama/ggml/src/ggml-cuda",
                "bench.cu", "-o", "v9"], check=True)
