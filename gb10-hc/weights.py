# SPDX-License-Identifier: MIT
"""Pipe NemoChonk HC read weights to ./hc-read --weights."""
import argparse
import math
from pathlib import Path
import re
import struct
import sys

MODEL = "NemoChonk-Nano-95B-A7B-Uncensored-APEX-I-Quality"
DEFAULT = Path("/var/lib/localai/models/llama-cpp/models") / MODEL / (MODEL + ".gguf")


def weights(f):
    def number(fmt):
        return struct.unpack("<" + fmt, f.read(struct.calcsize("<" + fmt)))[0]

    def skip(t, count=1):
        widths = (1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8)
        if t == 8:
            if count > 1000000:
                raise ValueError("oversized string array")
            for _ in range(count):
                f.seek(number("Q"), 1)
        elif t < len(widths) and widths[t]:
            f.seek(widths[t] * count, 1)
        else:
            raise ValueError(f"unsupported metadata type {t}")

    def name():
        size = number("Q")
        if size > 4096:
            raise ValueError("invalid name length")
        return f.read(size).decode()

    if f.read(4) != b"GGUF" or number("I") not in (2, 3):
        raise ValueError("expected little-endian GGUF v2/v3")
    nt, nk = number("Q"), number("Q")
    if nt > 100000 or nk > 100000:
        raise ValueError("unexpected GGUF counts")
    alignment = 32
    for _ in range(nk):
        key, t = name(), number("I")
        if key == "general.alignment":
            if t != 4:
                raise ValueError("invalid alignment type")
            alignment = number("I")
            if not alignment or alignment & (alignment - 1):
                raise ValueError("invalid alignment")
        elif t == 9:
            skip(number("I"), number("Q"))
        else:
            skip(t)

    offsets = {}
    groups = {"attn": set(), "ffn": set(), "moe": set()}
    head = "hc_head_read.weight"
    for _ in range(nt):
        key, rank = name(), number("I")
        if not 1 <= rank <= 4:
            raise ValueError("invalid tensor rank")
        dims = tuple(number("Q") for _ in range(rank))
        t, offset = number("I"), number("Q")
        match = re.fullmatch(r"blk\.([0-9]+)\.hc_(attn|ffn|moe)_read\.weight", key)
        if not match and key != head:
            continue
        if key in offsets or t != 0 or dims != (3,) + (1,) * (rank-1) or offset % alignment:
            raise ValueError(f"invalid HC tensor {key}")
        if match:
            groups[match[2]].add(int(match[1]))
        offsets[key] = offset

    attn, ffn, moe = groups["attn"], groups["ffn"], groups["moe"]
    if (attn != set(range(40)) or len(ffn) != 32 or len(moe) != 28 or
            not moe <= ffn <= attn or head not in offsets or len(offsets) != 101):
        raise ValueError("expected 40 attention, 32 FFN, 28 MoE and one head read")
    start = (f.tell() + alignment - 1) // alignment * alignment
    size = f.seek(0, 2)
    positions = sorted(offsets.values())
    if start + positions[-1] + 12 > size or any(b-a < 12 for a, b in zip(positions, positions[1:])):
        raise ValueError("truncated or overlapping HC weights")
    data = bytearray()
    for key in offsets:
        f.seek(start + offsets[key])
        triple = f.read(12)
        if not all(map(math.isfinite, struct.unpack("<3f", triple))):
            raise ValueError(f"non-finite weight in {key}")
        data.extend(triple)
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path, nargs="?", default=DEFAULT)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    with args.model.open("rb") as f:
        data = weights(f)
    print(f"HC reads=101 attn=40 ffn=32 moe=28 head=1 bytes={len(data)}", file=sys.stderr)
    if not args.check:
        if sys.stdout.isatty():
            parser.error("pipe to ./hc-read --weights or use --check")
        sys.stdout.buffer.write(data)
