// SPDX-License-Identifier: MIT
// Standalone geometry comparison. Reported GB/s counts weight bytes only.
#include <cuda_runtime.h>
#include <cuda_fp16.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>

#define CHECK(expr) do { cudaError_t e = (expr); if (e != cudaSuccess) { \
    fprintf(stderr, "line %d %s: %s\n", __LINE__, #expr, cudaGetErrorString(e)); exit(1); } } while (0)

struct Q6 {
    unsigned char lo[128], hi[64];
    signed char scale[16];
    half d;
};
struct alignas(4) Q8 {
    half d, sum;
    signed char q[32];
};
static_assert(sizeof(Q6) == 210 && sizeof(Q8) == 36);

__host__ __device__ int dot4(unsigned a, unsigned b, int s) {
#ifdef __CUDA_ARCH__
    return __dp4a(int(a), int(b), s);
#else
    for (int j = 0; j < 32; j += 8)
        s += int((signed char)(a >> j)) * int((signed char)(b >> j));
    return s;
#endif
}

__host__ __device__ unsigned word(const void *p) {
    unsigned v;
    memcpy(&v, p, 4);
    return v;
}

// Sixteen lanes split a 256-element block. Each lane handles eight low
// nibbles and the eight high nibbles stored alongside them.
__host__ __device__ float partial(const Q6 &w, const Q8 *x, int lane) {
    const int h = lane / 8, group = (lane / 4) % 2, pos = (lane % 4) * 8;
    float sum = 0;
    #pragma unroll
    for (int p = 0; p < 2; ++p) {
        const int col = 4*h + group + 2*p;
        int s = 0;
        #pragma unroll
        for (int j = 0; j < 8; j += 4) {
            unsigned l = word(w.lo + 8*lane + j) >> (4*p);
            unsigned u = word(w.hi + 32*h + pos + j) >> (2*group + 4*p);
            unsigned v = (l & 0x0f0f0f0fu) | ((u & 0x03030303u) << 4);
            unsigned a = word(x[col].q + pos + j);
            s = dot4(v, a, s);
            s = dot4(0xe0e0e0e0u, a, s);
        }
        sum += float(x[col].d) * (s * w.scale[2*col + pos/16]);
    }
    return float(w.d) * sum;
}

// Independent scalar unpacking in logical column order.
double reference(const Q6 *w, const Q8 *x, int k, double &magnitude) {
    double sum = 0;
    magnitude = 0;
    for (int i = 0; i < k; ++i) {
        const Q6 &b = w[i/256];
        int j = i % 128, h = (i/128) % 2;
        int lo = (b.lo[h*64 + j%64] >> (4*(j/64))) & 15;
        int hi = (b.hi[h*32 + j%32] >> (2*(j/32))) & 3;
        double v = double(float(b.d)) * b.scale[(i/16)%16] * (lo + 16*hi - 32)
                 * float(x[i/32].d) * x[i/32].q[i%32];
        sum += v;
        magnitude += std::abs(v);
    }
    return sum;
}

template<int K, int W>
__global__ void mv(const Q6 *__restrict__ w, const Q8 *__restrict__ x, float *out) {
    const int t = threadIdx.x, row = blockIdx.x;
    float sum = 0;
    #pragma unroll
    for (int b = t/16; b < K/256; b += 2*W)
        sum += partial(w[row*(K/256)+b], x+8*b, t%16);
    __shared__ float buf[W-1][32];
    if (t >= 32) buf[t/32-1][t%32] = sum;
    __syncthreads();
    if (t >= 32) return;
    #pragma unroll
    for (int i = 0; i < W-1; ++i) sum += buf[i][t];
    #pragma unroll
    for (int d = 16; d; d /= 2) sum += __shfl_down_sync(0xffffffffu, sum, d);
    if (!t) out[row] = sum;
}

template<int K, int W>
void launch(const Q6 *w, const Q8 *x, float *y, int m, cudaStream_t stream) {
    mv<K,W><<<m, 32*W, 0, stream>>>(w, x, y);
}

template<int K>
int run(int m, int n) {
    const size_t blocks = size_t(m)*(K/256);
    std::vector<Q6> weights(blocks*n);
    if (fread(weights.data(), sizeof(Q6), weights.size(), stdin) != weights.size() || fgetc(stdin) != EOF)
        return 2;
    std::mt19937 rng(42);
    std::vector<Q8> x(n*K/32);
    for (auto &a : x) {
        a.d = float(1+rng()%127)/4096;
        int sum = 0;
        for (auto &q : a.q) { q = int(rng()%255)-127; sum += q; }
        a.sum = sum * float(a.d);
    }
    struct Sample { int row; double value, scale; };
    std::vector<Sample> samples;
    for (int i = 0; i < n; ++i) for (int j = 0; j < 32; ++j) {
        int row = i*m + j*(m-1)/31;
        double mag;
        double v = reference(weights.data()+row*(K/256), x.data()+i*(K/32), K, mag);
        samples.push_back({row, v, mag});
    }
    Q6 *dw;
    Q8 *dx;
    float *dy;
    cudaStream_t stream;
    CHECK(cudaStreamCreateWithFlags(&stream, cudaStreamNonBlocking));
    CHECK(cudaMalloc(&dw, weights.size()*sizeof(Q6)));
    CHECK(cudaMalloc(&dx, x.size()*sizeof(Q8)));
    CHECK(cudaMalloc(&dy, n*m*sizeof(float)));
    CHECK(cudaMemcpyAsync(dw, weights.data(), weights.size()*sizeof(Q6), cudaMemcpyHostToDevice, stream));
    CHECK(cudaMemcpyAsync(dx, x.data(), x.size()*sizeof(Q8), cudaMemcpyHostToDevice, stream));
    CHECK(cudaStreamSynchronize(stream));

    struct Case {
        int warps;
        decltype(&launch<K,2>) kernel;
        cudaGraphExec_t exec{};
        std::vector<float> times{};
        double error = 0;
    };
    Case cases[] = {{2,launch<K,2>}, {3,launch<K,3>}, {4,launch<K,4>},
                    {6,launch<K,6>}, {8,launch<K,8>}};
    for (auto &c : cases) {
        cudaGraph_t graph;
        CHECK(cudaStreamBeginCapture(stream, cudaStreamCaptureModeThreadLocal));
        for (int i = 0; i < n; ++i)
            c.kernel(dw+i*blocks, dx+i*(K/32), dy+i*m, m, stream);
        CHECK(cudaStreamEndCapture(stream, &graph));
        CHECK(cudaGraphInstantiate(&c.exec, graph, 0));
        CHECK(cudaGraphDestroy(graph));
        CHECK(cudaMemsetAsync(dy, 0xff, n*m*sizeof(float), stream));
        CHECK(cudaGraphLaunch(c.exec, stream));
        std::vector<float> y(n*m);
        CHECK(cudaMemcpyAsync(y.data(), dy, n*m*sizeof(float), cudaMemcpyDeviceToHost, stream));
        CHECK(cudaStreamSynchronize(stream));
        for (float v : y) if (!std::isfinite(v)) return 3;
        for (auto s : samples) {
            double err = std::abs(y[s.row]-s.value);
            if (!std::isfinite(s.value) || err > 1e-6 + 2e-6*s.scale) {
                fprintf(stderr,"FAIL W=%d row=%d got=%g expected=%g\n",c.warps,s.row,y[s.row],s.value);
                return 4;
            }
            c.error = std::max(c.error, err);
        }
    }
    cudaEvent_t start, stop;
    CHECK(cudaEventCreate(&start));
    CHECK(cudaEventCreate(&stop));
    int reps = std::max(2, int(1500000000ULL/(blocks*n*sizeof(Q6))));
    for (int round = -2; round < 15; ++round) {
        for (int j = 0; j < 5; ++j) {
            auto &c = cases[(round+5+j)%5];
            CHECK(cudaEventRecord(start, stream));
            for (int r = 0; r < reps; ++r) CHECK(cudaGraphLaunch(c.exec, stream));
            CHECK(cudaEventRecord(stop, stream));
            CHECK(cudaEventSynchronize(stop));
            float ms;
            CHECK(cudaEventElapsedTime(&ms, start, stop));
            if (round >= 0) c.times.push_back(ms*1000/(n*reps));
        }
    }
    for (auto &c : cases) {
        auto &v = c.times;
        std::sort(v.begin(), v.end());
        printf("W=%d median=%8.3f us IQR=[%.3f,%.3f] weight_GB/s=%.2f max_abs=%.3g\n",
               c.warps, v[7], v[3], v[11], blocks*sizeof(Q6)/(v[7]*1000), c.error);
        CHECK(cudaGraphExecDestroy(c.exec));
    }
    CHECK(cudaEventDestroy(start));
    CHECK(cudaEventDestroy(stop));
    CHECK(cudaStreamDestroy(stream));
    CHECK(cudaFree(dw));
    CHECK(cudaFree(dx));
    CHECK(cudaFree(dy));
    return 0;
}

// Exercise both nibble planes and signed scales without a CUDA device.
int self_test() {
    std::mt19937 rng(1701);
    for (int r = 0; r < 256; ++r) {
        Q6 w{};
        for (auto &q : w.lo) q = rng();
        for (auto &q : w.hi) q = rng();
        for (auto &q : w.scale) q = int(rng()%256)-128;
        w.d = 1.0f/256;
        Q8 x[8]{};
        for (auto &a : x) {
            a.d = float(1+rng()%127)/4096;
            for (auto &q : a.q) q = int(rng()%255)-127;
        }
        double mag, ref = reference(&w,x,256,mag), sum = 0;
        for (int lane = 0; lane < 16; ++lane) sum += partial(w,x,lane);
        if (!std::isfinite(sum) || std::abs(sum-ref) > 1e-6 + 2e-6*mag) return 4;
    }
    puts("Q6_K x Q8_1 host check OK");
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--self-test")) return self_test();
    if (argc != 4) return 2;
    int k = atoi(argv[1]), m = atoi(argv[2]), n = atoi(argv[3]);
    if (m < 32 || m > 9216 || n < 1 || n > 32) return 2;
    cudaDeviceProp p{};
    CHECK(cudaGetDeviceProperties(&p, 0));
    printf("GPU=%s SM=%d.%d L2=%d KiB\n", p.name, p.major, p.minor, p.l2CacheSize/1024);
    if (size_t(m)*n*(k/256)*sizeof(Q6) <= size_t(p.l2CacheSize))
        puts("Weight set fits in L2. Treat GB/s as cache-sensitive.");
    if (k == 1536) return run<1536>(m,n);
    if (k == 3072) return run<3072>(m,n);
    if (k == 4096) return run<4096>(m,n);
    return 2;
}
