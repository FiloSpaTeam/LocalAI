#include "kernels.cuh"
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <numeric>
#include <random>
#include <vector>

#define CHECK(call) do { auto rc = (call); if (rc != cudaSuccess) { \
    fprintf(stderr, "%s: %s\n", #call, cudaGetErrorString(rc)); exit(1); } } while (0)

extern "C" void ggml_abort(const char * file, int line, const char * fmt, ...) {
    fprintf(stderr, "%s:%d %s\n", file, line, fmt);
    abort();
}

constexpr int layers = 28, used = 10, pool = 512, blocks = 98304;
constexpr size_t bytes = blocks * sizeof(block_mxfp4);
static_assert(sizeof(block_mxfp4) == 17 && sizeof(block_q8_1) == 36);

template<class T> T * allocate(size_t n) {
    T * p;
    CHECK(cudaMalloc(&p, n*sizeof(T)));
    return p;
}

float median(std::vector<float> v) {
    std::sort(v.begin(), v.end());
    return (v[(v.size()-1)/2] + v[v.size()/2])*0.5f;
}

template<int K> void test(const char * path) {
    constexpr int M = blocks*32/K, nb = K/32, count = used*M;
    auto raw = allocate<block_mxfp4>(pool*blocks);
    auto packed = allocate<block_mxfp4>(pool*blocks);
    std::mt19937 rng(12345);
    std::array<int, pool> slots;
    std::iota(slots.begin(), slots.end(), 0);
    std::shuffle(slots.begin(), slots.end(), rng);
    auto ids = allocate<int>(layers*used);
    CHECK(cudaMemcpy(ids, slots.data(), layers*used*sizeof(int), cudaMemcpyHostToDevice));
    FILE * f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    std::vector<unsigned char> in(bytes), out(bytes);
    for (int i = 0; i < layers*used; ++i) {
        if (fread(in.data(), 1, bytes, f) != bytes) { fprintf(stderr, "Short input\n"); exit(1); }
        for (int j = 0; j < blocks; ++j) {
            memcpy(out.data()+16*j, in.data()+17*j+1, 16);
            out[16*blocks+j] = in[17*j];
        }
        CHECK(cudaMemcpy(raw+slots[i]*blocks, in.data(), bytes, cudaMemcpyHostToDevice));
        CHECK(cudaMemcpy(packed+slots[i]*blocks, out.data(), bytes, cudaMemcpyHostToDevice));
    }
    if (fgetc(f) != EOF || ferror(f)) { fprintf(stderr, "Invalid input\n"); exit(1); }
    fclose(f);
    std::vector<block_q8_1> input(layers*used*nb);
    rng.seed(42);
    for (auto & b : input) {
        int sum = 0;
        for (auto & v : b.qs) { v = int(rng()%255)-127; sum += v; }
        float scale = (1 + rng()%31)/1024.f;
        b.ds = __floats2half2_rn(scale, scale*sum);
    }
    auto x = allocate<block_q8_1>(input.size());
    CHECK(cudaMemcpy(x, input.data(), input.size()*sizeof(*x), cudaMemcpyHostToDevice));
    auto y = allocate<float>(4*layers*count);
    CHECK(cudaMemset(y, 0xff, 4*layers*count*sizeof(float)));
    cudaStream_t stream;
    CHECK(cudaStreamCreateWithFlags(&stream, cudaStreamNonBlocking));
    CHECK(cudaDeviceSynchronize());
    std::array<cudaGraphExec_t,4> graphs;
    const auto one = init_fastdiv_values(1);
    const auto channels = init_fastdiv_values(K==768 ? 1 : used);
    ggml_cuda_mm_fusion_args_device fusion{};
    for (int c = 0; c < 4; ++c) {
        cudaGraph_t g;
        CHECK(cudaStreamBeginCapture(stream, cudaStreamCaptureModeThreadLocal));
        for (int l = 0; l < layers; ++l) {
            auto w = c%2 ? packed : raw;
            auto a = x+l*used*nb;
            auto route = ids+l*used;
            auto dst = y+(c*layers+l)*count;
            if (c < 2) {
                auto kernel = c ? split_generic<GGML_TYPE_MXFP4,1,false,K==768>
                                : mul_mat_vec_q<GGML_TYPE_MXFP4,1,false,K==768>;
                kernel<<<dim3(K==768 ? 1024 : 768, used),dim3(32,4),0,stream>>>(
                    w,a,route,fusion,dst,GGML_TYPE_F32,K,M,channels,nb,nb,M,one,
                    blocks,nb,M,one,pool*blocks,used*nb,count,used);
            } else {
                constexpr int rows = K==768 ? 2 : 1, warps = K==768 ? 3 : 8;
                auto kernel = c==3 ? split_special<K,rows,warps> : localai_mxfp4_gb10<K,rows,warps>;
                kernel<<<dim3(M/rows,used),dim3(32,warps,rows),0,stream>>>(w,a,route,dst,nb);
            }
        }
        CHECK(cudaStreamEndCapture(stream,&g));
        CHECK(cudaGraphInstantiate(&graphs[c],g,0));
        CHECK(cudaGraphDestroy(g));
        CHECK(cudaGraphLaunch(graphs[c],stream));
        CHECK(cudaStreamSynchronize(stream));
    }
    std::vector<float> results(4*layers*count);
    CHECK(cudaMemcpy(results.data(), y, results.size()*sizeof(float), cudaMemcpyDeviceToHost));
    printf("K=%d M=%d\n", K,M);
    for (auto pair : { "AB", "CD", "AC" }) {
        auto a = results.data()+(pair[0]-'A')*layers*count;
        auto b = results.data()+(pair[1]-'A')*layers*count;
        int diff = 0;
        float err = 0;
        for (int i=0; i<layers*count; ++i) {
            if (!std::isfinite(a[i]) || !std::isfinite(b[i])) { fprintf(stderr,"Nonfinite or missing output\n"); exit(2); }
            diff += memcmp(a+i,b+i,sizeof(float)) != 0;
            err = std::max(err,std::abs(a[i]-b[i]));
        }
        printf("%s bitwise_diff=%d/%d max_abs=%.9g\n",pair,diff,layers*count,err);
        if (diff && pair[1]!='C') exit(2);
    }
    cudaEvent_t start,end;
    CHECK(cudaEventCreate(&start));
    CHECK(cudaEventCreate(&end));
    std::vector<float> times[4], saving[2];
    for (int rep=0; rep<36; ++rep) {
        for (int j=0; j<4; ++j) {
            const int c = ((rep/2) + (rep%2 ? 3-j : j))%4;
            CHECK(cudaEventRecord(start,stream));
            CHECK(cudaGraphLaunch(graphs[c],stream));
            CHECK(cudaEventRecord(end,stream));
            CHECK(cudaEventSynchronize(end));
            float ms;
            CHECK(cudaEventElapsedTime(&ms,start,end));
            if (rep>=4) times[c].push_back(ms*1000/layers);
        }
        if (rep>=4) for(int i=0; i<2; ++i)
            saving[i].push_back(times[2*i].back()-times[2*i+1].back());
    }
    for (int c=0; c<4; ++c) {
        auto & v = times[c];
        std::sort(v.begin(),v.end());
        printf("%c median=%.3f us IQR=[%.3f,%.3f]\n",'A'+c,median(v),v[8],v[24]);
        CHECK(cudaGraphExecDestroy(graphs[c]));
    }
    printf("Paired median savings per 28 layers AB=%.3f us CD=%.3f us\n",
           median(saving[0])*layers,median(saving[1])*layers);
    CHECK(cudaEventDestroy(start)); CHECK(cudaEventDestroy(end));
    CHECK(cudaStreamDestroy(stream));
    CHECK(cudaFree(raw)); CHECK(cudaFree(packed)); CHECK(cudaFree(ids));
    CHECK(cudaFree(x)); CHECK(cudaFree(y));
}

int main() {
    cudaDeviceProp p{};
    CHECK(cudaGetDeviceProperties(&p,0));
    if (p.major!=12 || p.minor!=1) { fprintf(stderr,"Expected GB10 SM 12.1\n"); return 1; }
    printf("%s, isolated graphs, synthetic Q8_1, no PDL\n",p.name);
    test<768>("real-up.bin");
    test<4096>("real-down.bin");
}
