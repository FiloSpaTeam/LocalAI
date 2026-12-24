"""Generate test-only variants from patched llama.cpp sources supplied locally."""
import hashlib
from pathlib import Path
import sys

ROOT = Path(sys.argv[1]) / "ggml/src/ggml-cuda"


def source(name, expected):
    data = (ROOT / name).read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise SystemExit(f"Unexpected {name}. Check the pin and applied patches.")
    return data.decode()


def once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"Expected one occurrence of {old}")
    return text.replace(old, new)


mm = source("mmvq.cu", "45b68303a7de861ff3ad9ac19399ec880c603ca5081058bb2ae349a79826ef9a")
vec = source("vecdotq.cuh", "e8f8d6311e5dea128e75aeaaf3067b0614be89b3554f0fb45d2ee4c81a101a70")
custom = source("localai-mxfp4-gb10.cuh", "63effb5dc24367f4051097bed79321fca28d37dfa9424fbd731a0ea3cab01735")
base = mm[:mm.index("// Dedicated MoE multi-token kernel.")]
# The standalone benchmark directly selects the kernels, bypassing host policy.
start = base.index("bool ggml_cuda_should_use_mmvq(")
base = base[:start] + base[base.index("\n}", start) + 2:]
generic = base[base.index("// The type of dst is a runtime value:"):]
dot = vec[vec.index("static __device__ __forceinline__ float vec_dot_mxfp4_q8_1("):]
dot = dot[:dot.index("\n}") + 2]

# Both projections have exactly 98304 MXFP4 blocks per expert.
dot = once(dot, "vec_dot_mxfp4_q8_1(", "split_dot(")
dot = once(dot, "const block_mxfp4 * bq4 = (const block_mxfp4 *) vbq + kbx;",
           "SplitBlock w(vbq, kbx);")
dot = once(dot, "get_int_b1(bq4->qs, iqs + l)", "w.q[iqs + l]")
dot = once(dot, "bq4->e", "w.e")
generic = once(generic, "void mul_mat_vec_q(", "void split_generic(")
generic = once(generic, "get_vec_dot_q_cuda(type);", "split_dot;")
special = custom[custom.index("template<int K,"):]
special = once(special, "void localai_mxfp4_gb10(", "void split_special(")
special = once(special, "const block_mxfp4 * w = weights + (id*M + row)*blocks;",
               "const int first = (id*M + row)*blocks;")
special = once(special, "const int2 v = get_int_from_table_16(get_int_b1(w[b].qs, i),",
               "SplitBlock w(weights, first + b);\n        const int2 v = get_int_from_table_16(w.q[i],")
special = once(special, "w[b].e", "w.e")
print(base)
print('#include "localai-mxfp4-gb10.cuh"')
print("""
struct SplitBlock {
    const unsigned * q;
    unsigned char e;
    __device__ __forceinline__ SplitBlock(const void * data, int index) {
        constexpr int count = 98304;
        const int expert = index / count;
        const int block = index % count;
        const auto * base = (const unsigned char *) data + expert * (17 * count);
        q = (const unsigned *) base + 4 * block;
        e = base[16 * count + block];
    }
};
""")
print(dot, generic, special, sep="\n")
