// Run against the patched ggml libraries on a single GB10.
#include "ggml.h"
#include "ggml-backend.h"
#include "ggml-alloc.h"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <random>
#include <vector>

using selector = ggml_backend_buffer_type_t (*)(ggml_backend_buffer_type_t, const ggml_tensor *);

static void compare(ggml_backend_t gpu, selector select, int k, int rows) {
    auto * standard = ggml_backend_get_default_buffer_type(gpu);
    const ggml_init_params params{4*1024*1024, nullptr, true};
    auto * wc = ggml_init(params);
    auto * a = ggml_new_tensor_3d(wc, GGML_TYPE_MXFP4, k, rows, 512);
    auto * b = ggml_dup_tensor(wc, a);
    auto * split = select(standard, b);
    GGML_ASSERT(split != standard);
    auto * wa = ggml_backend_buft_alloc_buffer(standard, ggml_backend_buft_get_alloc_size(standard, a));
    auto * wb = ggml_backend_buft_alloc_buffer(split, ggml_backend_buft_get_alloc_size(split, b));
    GGML_ASSERT(wa && wb);
    for (auto * buf : {wa, wb}) {
        ggml_backend_buffer_set_usage(buf, GGML_BACKEND_BUFFER_USAGE_WEIGHTS);
        GGML_ASSERT(ggml_backend_tensor_alloc(buf, buf == wa ? a : b, ggml_backend_buffer_get_base(buf)) == GGML_STATUS_SUCCESS);
    }
    std::mt19937 rng(43);
    std::vector<unsigned char> data(ggml_nbytes(a)/512);
    for (int id = 0; id < 512; ++id) {
        for (size_t i = 0; i < data.size(); ++i) {
            data[i] = i%17 ? rng() & 255 : 118 + rng()%8;
        }
        for (auto * w : {a, b}) {
            ggml_backend_tensor_set(w, data.data(), id*data.size(), data.size());
        }
    }
    unsigned char patch[23] = {1, 2, 3, 4, 5, 6, 124};
    unsigned char check[sizeof(patch)];
    for (auto * w : {a, b}) {
        ggml_backend_tensor_set(w, patch, data.size()-6, sizeof(patch));
        ggml_backend_tensor_get(w, check, data.size()-6, sizeof(check));
        GGML_ASSERT(!std::memcmp(check, patch, sizeof(check)));
    }
    for (int n : {1, 2, 8, 24, 128}) {
        auto * ctx = ggml_init(params);
        auto * x = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, k, k == 768 ? 1 : 10, n);
        auto * ids = ggml_new_tensor_2d(ctx, GGML_TYPE_I32, 10, n);
        auto * ref = ggml_mul_mat_id(ctx, a, x, ids);
        auto * out = ggml_mul_mat_id(ctx, b, x, ids);
        auto * graph = ggml_new_graph(ctx);
        ggml_build_forward_expand(graph, ref);
        ggml_build_forward_expand(graph, out);
        auto * buf = ggml_backend_alloc_ctx_tensors(ctx, gpu);
        GGML_ASSERT(buf);
        std::vector<float> input(ggml_nelements(x)), left(ggml_nelements(ref)), right(left.size());
        std::vector<int32_t> route(10*n);
        for (int iter = 0; iter < 4; ++iter) {
            for (float & v : input) {
                v = float(int(rng()%2049)-1024)/1024;
            }
            for (int i = 0; i < 10*n; ++i) {
                route[i] = (511 + i*53 + iter) % 512;
            }
            ggml_backend_tensor_set(x, input.data(), 0, ggml_nbytes(x));
            ggml_backend_tensor_set(ids, route.data(), 0, ggml_nbytes(ids));
            GGML_ASSERT(ggml_backend_graph_compute(gpu, graph) == GGML_STATUS_SUCCESS);
            ggml_backend_tensor_get(ref, left.data(), 0, ggml_nbytes(ref));
            ggml_backend_tensor_get(out, right.data(), 0, ggml_nbytes(out));
            GGML_ASSERT(std::all_of(left.begin(), left.end(), [](float v) { return std::isfinite(v); }));
            GGML_ASSERT(std::any_of(left.begin(), left.end(), [](float v) { return v != 0; }));
            GGML_ASSERT(!std::memcmp(left.data(), right.data(), ggml_nbytes(ref)));
        }
        std::printf("K=%d tokens=%d bitwise OK\n", k, n);
        ggml_backend_buffer_free(buf);
        ggml_free(ctx);
    }
    ggml_backend_buffer_free(wb);
    ggml_backend_buffer_free(wa);
    ggml_free(wc);
}

int main(int argc, char ** argv) {
    GGML_ASSERT(argc == 2);
    ggml_backend_load_all_from_path(argv[1]);
    auto * gpu = ggml_backend_init_by_name("CUDA0", nullptr);
    GGML_ASSERT(gpu);
    auto * reg = ggml_backend_dev_backend_reg(ggml_backend_get_device(gpu));
    auto select = (selector) ggml_backend_reg_get_proc_address(reg, "localai_mxfp4_repack_buft");
    GGML_ASSERT(select);
    compare(gpu, select, 768, 4096);
    compare(gpu, select, 4096, 768);
    ggml_backend_free(gpu);
}
