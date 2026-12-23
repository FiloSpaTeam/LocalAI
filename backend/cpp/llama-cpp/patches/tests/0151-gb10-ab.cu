// Standalone comparison. Extract the generic kernel from the pinned mm-small-k.cu
// and the candidate header from the patch as described in PATCHES.md.
#include <cuda_runtime.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>
#include "localai-gb10-read.cuh"

#define MM_SMALL_K_MAX_K 8
template<typename T> __device__ inline T ggml_cuda_cast(float v) { return v; }
#include "generic.cuh"

#define CHECK(call) do { cudaError_t e = (call); if (e != cudaSuccess) { \
    fprintf(stderr, "%s: %s\n", #call, cudaGetErrorString(e)); exit(1); } } while (0)

constexpr int reads = 101, width = 3072, count = reads * width;

int main() {
    std::vector<float> w(8*reads), x(3*count), a(count), b(count);
    for (int i = 0; i < reads; ++i) {
        if (fread(w.data()+8*i, sizeof(float), 3, stdin) != 3) return 1;
    }
    if (fgetc(stdin) != EOF || ferror(stdin)) return 1;
    cudaDeviceProp prop{};
    CHECK(cudaGetDeviceProperties(&prop, 0));
    printf("GPU=%s reads=%d synthetic activations\n", prop.name, reads);
    float *dw, *dx, *dy;
    CHECK(cudaMalloc(&dw, w.size()*sizeof(float)));
    CHECK(cudaMalloc(&dx, x.size()*sizeof(float)));
    CHECK(cudaMalloc(&dy, count*sizeof(float)));
    CHECK(cudaMemcpy(dw, w.data(), w.size()*sizeof(float), cudaMemcpyHostToDevice));
    cudaStream_t stream;
    CHECK(cudaStreamCreateWithFlags(&stream, cudaStreamNonBlocking));
    cudaGraphExec_t exec[2];
    for (int mode = 0; mode < 2; ++mode) {
        cudaGraph_t graph;
        CHECK(cudaStreamBeginCapture(stream, cudaStreamCaptureModeThreadLocal));
        for (int i = 0; i < reads; ++i) {
            const float *weight = dw + 8*i, *input = dx + 3*width*i;
            float *out = dy + width*i;
            if (mode == 0) {
                mul_mat_small_k<float><<<width/256,256,0,stream>>>(weight,input,out,3,1,width,3,3,1);
            } else {
                localai_gb10_hc_read<<<width/64,64,0,stream>>>(weight,input,out);
            }
        }
        CHECK(cudaGetLastError());
        CHECK(cudaStreamEndCapture(stream, &graph));
        CHECK(cudaGraphInstantiate(&exec[mode], graph, 0));
        CHECK(cudaGraphDestroy(graph));
    }
    for (int seed = 41; seed <= 48; ++seed) {
        std::mt19937 rng(seed);
        std::uniform_real_distribution<float> dist(-1,1);
        for (size_t i = 0; i < w.size(); ++i) dist(rng);
        for (float &v : x) v = dist(rng);
        CHECK(cudaMemcpyAsync(dx, x.data(), x.size()*sizeof(float), cudaMemcpyHostToDevice, stream));
        for (int mode = 0; mode < 2; ++mode) {
            CHECK(cudaMemsetAsync(dy, 0xff, count*sizeof(float), stream));
            CHECK(cudaGraphLaunch(exec[mode], stream));
            CHECK(cudaMemcpyAsync(mode ? b.data() : a.data(), dy, count*sizeof(float), cudaMemcpyDeviceToHost, stream));
        }
        CHECK(cudaStreamSynchronize(stream));
        int different = 0;
        for (int i = 0; i < count; ++i) {
            if (!std::isfinite(a[i]) || !std::isfinite(b[i])) return 2;
            different += std::memcmp(&a[i], &b[i], sizeof(float)) != 0;
        }
        printf("seed=%d different_outputs=%d/%d\n", seed, different, count);
        if (different) return 2;
    }
    cudaEvent_t begin, end;
    CHECK(cudaEventCreate(&begin));
    CHECK(cudaEventCreate(&end));
    std::vector<float> samples[2], savings;
    constexpr int reps = 50;
    for (int round = 0; round < 44; ++round) {
        for (int i = 0; i < 2; ++i) {
            int mode = (round+i)%2;
            CHECK(cudaEventRecord(begin, stream));
            for (int r = 0; r < reps; ++r) CHECK(cudaGraphLaunch(exec[mode], stream));
            CHECK(cudaEventRecord(end, stream));
            CHECK(cudaEventSynchronize(end));
            float ms;
            CHECK(cudaEventElapsedTime(&ms, begin, end));
            if (round >= 4) samples[mode].push_back(ms*1000/reps);
        }
        if (round >= 4) savings.push_back(samples[0].back()-samples[1].back());
    }
    auto report = [](const char *name, std::vector<float> &v) {
        std::sort(v.begin(), v.end());
        printf("%s median=%.3f us IQR=[%.3f,%.3f]\n", name, (v[19]+v[20])/2, v[10], v[30]);
    };
    report("master", samples[0]);
    report("gb10", samples[1]);
    report("paired_saving", savings);
    for (auto graph : exec) CHECK(cudaGraphExecDestroy(graph));
    CHECK(cudaEventDestroy(begin));
    CHECK(cudaEventDestroy(end));
    CHECK(cudaStreamDestroy(stream));
    CHECK(cudaFree(dw));
    CHECK(cudaFree(dx));
    CHECK(cudaFree(dy));
}
