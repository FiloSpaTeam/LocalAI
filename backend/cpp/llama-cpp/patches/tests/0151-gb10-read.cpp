#include "localai-gb10-read.cuh"
#include <cassert>

int main(int argc, char ** argv) {
    assert(argc == 2 && localai_gb10_read_enabled() == (argv[1][0] == '1'));
    const auto match = localai_gb10_read_matches;
    const char * key = "blk.39.hc_attn_read.weight";
    assert(!match(false, true, false, key, 3, 1, 3072, 3, 1));
    assert(!match(true, false, false, key, 3, 1, 3072, 3, 1));
    assert(!match(true, true, true, key, 3, 1, 3072, 3, 1));
    assert(match(true, true, false, key, 3, 1, 3072, 3, 1));
    assert(match(true, true, false, "blk.0.hc_ffn_read.weight", 3, 1, 3072, 3, 1));
    assert(match(true, true, false, "blk.3.hc_moe_read.weight", 3, 1, 3072, 3, 1));
    assert(match(true, true, false, "hc_head_read.weight", 3, 1, 3072, 3, 1));
    assert(!match(true, true, false, "blk.0.hc_attn_write.weight", 3, 1, 3072, 3, 1));
    assert(!match(true, true, false, "blk..hc_attn_read.weight", 3, 1, 3072, 3, 1));
    assert(!match(true, true, false, key, 4, 1, 3072, 3, 1));
    assert(!match(true, true, false, key, 3, 3, 3072, 3, 1));
    assert(!match(true, true, false, key, 3, 1, 6144, 3, 1));
    assert(!match(true, true, false, key, 3, 1, 3072, 4, 1));
    assert(!match(true, true, false, key, 3, 1, 3072, 3, 2));
}
