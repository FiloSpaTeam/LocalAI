#include "localai-mxfp4-layout.h"
#include <cassert>
#include <vector>

int main(int argc, char **) {
    using namespace localai_mx;
    assert(requested() == (argc == 2));
    assert(eligible(1210, 1, 768, 4096, 512, 1));
    assert(eligible(1210, 1, 4096, 768, 512, 1));
    assert(!eligible(1200, 1, 768, 4096, 512, 1));
    assert(!eligible(1210, 2, 768, 4096, 512, 1));
    assert(!eligible(1210, 1, 768, 4096, 511, 1));
    assert(!eligible(1210, 1, 768, 4096, 512, 2));
    assert(!eligible(1210, 1, 768, 4095, 512, 1));

    // Independent reader checks the permutation, including a partial write spanning experts.
    std::vector<unsigned char> data(2*bytes);
    for (size_t i = 0; i < data.size(); ++i) {
        data.at(offset(i)) = i % 251;
    }
    for (int i = bytes - 7; i < bytes + 9; ++i) {
        data.at(offset(i)) = 255;
    }
    for (int i = 0; i < 2*bytes; ++i) {
        const int base = i / bytes * bytes;
        const int b = (i - base) / 17;
        const int at = i % 17 ? 16*b + i%17 - 1 : 16*blocks + b;
        assert(data.at(base + at) == (i >= bytes - 7 && i < bytes + 9 ? 255 : i%251));
    }
    assert(offset(511ULL*bytes + 17*(blocks-1)) == 512ULL*bytes - 1);
}
