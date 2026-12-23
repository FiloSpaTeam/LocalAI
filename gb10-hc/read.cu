// SPDX-License-Identifier: MIT
// nvcc -O3 -std=c++17 -arch=sm_121a read.cu -lcublas -o hc-read
// NemoChonk HC reads with synthetic activations. One graph contains 101 independent projections.
#include <cuda_runtime.h>
#include <cublas_v2.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>

#define CUDA(call) do { cudaError_t e = (call); if (e != cudaSuccess) { \
    fprintf(stderr, "%s: %s\n", #call, cudaGetErrorString(e)); exit(1); } } while (0)
#define BLAS(call) do { cublasStatus_t s = (call); if (s != CUBLAS_STATUS_SUCCESS) { \
    fprintf(stderr, "%s: cuBLAS error %d\n", #call, int(s)); exit(1); } } while (0)

constexpr int hidden = 3072, reads = 101, stride = 8, count = reads*hidden;

// Test each possible last term. Keep the product rounding separate from the
// additions so the comparison catches a different reduction order or FMA.
template<int last>
__global__ void hc_read(const float *w, const float *x, float *out) {
    const int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= hidden) return;
    float p[3];
    #pragma unroll
    for (int j = 0; j < 3; ++j) p[j] = __fmul_rn(w[j], x[i*3+j]);
    out[i] = __fadd_rn(__fadd_rn(p[(last+1)%3], p[(last+2)%3]), p[last]);
}

struct Trial {
    int last, threads;
    cudaGraphExec_t exec = nullptr;
    std::vector<float> times;
    int different = 0;
    double max_diff = 0, max_error = 0;
};

void enqueue(const Trial &t, cublasHandle_t handle, cudaStream_t stream,
             const float *w, const float *x, float *y) {
    const float one = 1, zero = 0;
    for (int i = 0; i < reads; ++i) {
        const float *a = w + i*stride;
        const float *b = x + i*hidden*3;
        float *c = y + i*hidden;
        if (t.last < 0) {
            BLAS(cublasSgemm(handle, CUBLAS_OP_T, CUBLAS_OP_N, 1, hidden, 3,
                             &one, a, 3, b, 3, &zero, c, 1));
        } else {
            const int grid = (hidden+t.threads-1)/t.threads;
            switch (t.last) {
                case 0: hc_read<0><<<grid,t.threads,0,stream>>>(a,b,c); break;
                case 1: hc_read<1><<<grid,t.threads,0,stream>>>(a,b,c); break;
                case 2: hc_read<2><<<grid,t.threads,0,stream>>>(a,b,c); break;
            }
        }
    }
    CUDA(cudaGetLastError());
}

bool check(Trial &t, const std::vector<float> &w, const std::vector<float> &x,
           const std::vector<float> &y, const std::vector<float> &baseline) {
    for (int i = 0; i < count; ++i) {
        double ref = 0, mag = 0;
        for (int j = 0; j < 3; ++j) {
            const double term = double(w[(i/hidden)*stride+j])*x[3*i+j];
            ref += term;
            mag += std::abs(term);
        }
        if (!std::isfinite(y[i])) return false;
        t.max_error = std::max(t.max_error, std::abs(y[i]-ref));
        if (t.last >= 0 && std::abs(y[i]-ref) > 5e-7*mag + 1e-10) return false;
        t.different += std::memcmp(&y[i], &baseline[i], sizeof(float)) != 0;
        t.max_diff = std::max(t.max_diff, std::abs(double(y[i])-baseline[i]));
    }
    return true;
}

int main(int argc, char **argv) {
    const bool real = argc == 2 && std::strcmp(argv[1], "--weights") == 0;
    if (argc != 1 && !real) {
        fprintf(stderr, "Usage: hc-read [--weights < weights.bin]\n");
        return 1;
    }
    std::vector<float> w(reads*stride), x(count*3), y(count), ref(count);
    std::mt19937 rng(41);
    std::uniform_real_distribution<float> dist(-1,1);
    // Keep the synthetic activation sequence identical in both modes.
    for (auto &v : w) v = dist(rng);
    for (auto &v : x) v = dist(rng);
    if (real) {
        for (int i = 0; i < reads; ++i) {
            float *a = w.data() + i*stride;
            if (fread(a, sizeof(float), 3, stdin) != 3 ||
                !std::isfinite(a[0]) || !std::isfinite(a[1]) || !std::isfinite(a[2])) {
                fprintf(stderr, "Invalid weight triple at index %d\n", i);
                return 1;
            }
        }
        if (fgetc(stdin) != EOF || ferror(stdin)) {
            fprintf(stderr, "Expected exactly 101 FP32 triples\n");
            return 1;
        }
    }
    printf("weights=%s activations=synthetic seed=41\n", real ? "GGUF" : "synthetic");
    cudaDeviceProp prop{};
    CUDA(cudaGetDeviceProperties(&prop, 0));
    cudaStream_t stream;
    CUDA(cudaStreamCreateWithFlags(&stream, cudaStreamNonBlocking));
    cublasHandle_t handle;
    BLAS(cublasCreate(&handle));
    BLAS(cublasSetStream(handle, stream));
    BLAS(cublasSetMathMode(handle, CUBLAS_TF32_TENSOR_OP_MATH));
    void *workspace;
    constexpr size_t bytes = 32ULL << 20;
    CUDA(cudaMalloc(&workspace, bytes));
    BLAS(cublasSetWorkspace(handle, workspace, bytes));
    int version;
    BLAS(cublasGetVersion(handle, &version));
    printf("GPU=%s cuBLAS=%d reads=%d hidden=%d outputs=%d\n", prop.name, version, reads, hidden, count);

    float *dw, *dx, *dy;
    CUDA(cudaMalloc(&dw,w.size()*sizeof(float)));
    CUDA(cudaMalloc(&dx,x.size()*sizeof(float)));
    CUDA(cudaMalloc(&dy,y.size()*sizeof(float)));
    CUDA(cudaMemcpyAsync(dw,w.data(),w.size()*sizeof(float),cudaMemcpyHostToDevice,stream));
    CUDA(cudaMemcpyAsync(dx,x.data(),x.size()*sizeof(float),cudaMemcpyHostToDevice,stream));

    std::vector<Trial> cases = {{-1,0}};
    for (int last : {2,1,0})
        for (int threads : {32,64,128,256}) cases.push_back({last,threads});
    for (auto &t : cases) {
        enqueue(t,handle,stream,dw,dx,dy);
        CUDA(cudaStreamSynchronize(stream));
        cudaGraph_t graph;
        CUDA(cudaStreamBeginCapture(stream,cudaStreamCaptureModeThreadLocal));
        enqueue(t,handle,stream,dw,dx,dy);
        CUDA(cudaStreamEndCapture(stream,&graph));
        size_t nodes = 0;
        CUDA(cudaGraphGetNodes(graph,nullptr,&nodes));
        if (t.last == -1) printf("cuBLAS graph nodes=%zu\n",nodes);
        CUDA(cudaGraphInstantiate(&t.exec,graph,0));
        CUDA(cudaGraphDestroy(graph));
        CUDA(cudaMemsetAsync(dy,0xff,y.size()*sizeof(float),stream));
        CUDA(cudaGraphLaunch(t.exec,stream));
        CUDA(cudaMemcpyAsync(y.data(),dy,y.size()*sizeof(float),cudaMemcpyDeviceToHost,stream));
        CUDA(cudaStreamSynchronize(stream));
        if (t.last == -1) ref = y;
        if (!check(t,w,x,y,ref)) {
            fprintf(stderr,"Invalid output last=%d threads=%d\n",t.last,t.threads);
            return 2;
        }
    }
    cudaEvent_t begin, end;
    CUDA(cudaEventCreate(&begin));
    CUDA(cudaEventCreate(&end));
    constexpr int reps = 20;
    const int n = int(cases.size());
    for (int round = -3; round < 2*n; ++round) {
        for (int i = 0; i < n; ++i) {
            auto &t = cases[(i+round+n)%n];
            CUDA(cudaEventRecord(begin,stream));
            for (int r = 0; r < reps; ++r) CUDA(cudaGraphLaunch(t.exec,stream));
            CUDA(cudaEventRecord(end,stream));
            CUDA(cudaEventSynchronize(end));
            float ms;
            CUDA(cudaEventElapsedTime(&ms,begin,end));
            if (round >= 0) t.times.push_back(ms*1000/reps);
        }
    }
    puts("last=-1 is cuBLAS. Times in us per graph of 101 reads.");
    for (auto &t : cases) {
        auto &v = t.times;
        std::sort(v.begin(),v.end());
        printf("last=%2d threads=%3d median=%7.2f IQR=[%.2f,%.2f] different_outputs=%d max_diff=%.3g max_err_fp64=%.3g\n",
               t.last,t.threads,(v[n-1]+v[n])/2,v[n/2],v[3*n/2],t.different,t.max_diff,t.max_error);
        CUDA(cudaGraphExecDestroy(t.exec));
    }
    CUDA(cudaEventDestroy(begin));
    CUDA(cudaEventDestroy(end));
    BLAS(cublasDestroy(handle));
    CUDA(cudaStreamDestroy(stream));
    CUDA(cudaFree(workspace));
    CUDA(cudaFree(dw));
    CUDA(cudaFree(dx));
    CUDA(cudaFree(dy));
}
