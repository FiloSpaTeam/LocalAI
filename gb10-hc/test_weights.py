# SPDX-License-Identifier: MIT
import io
import struct
import unittest

from weights import weights


def fixture(kind=0, step=64):
    names = [f"blk.{i}.hc_{g}_read.weight"
             for g, n in (("attn", 40), ("ffn", 32), ("moe", 28)) for i in range(n)]
    names.append("hc_head_read.weight")
    buf = bytearray(struct.pack("<4sIQQ", b"GGUF", 3, len(names), 1))
    buf.extend(struct.pack("<Q17sII", 17, b"general.alignment", 4, 64))
    for i, key in enumerate(names):
        buf.extend(struct.pack("<Q", len(key)) + key.encode())
        buf.extend(struct.pack("<I4QIQ", 4, 3, 1, 1, 1, kind, (100-i)*step))
    buf.extend(bytes(-len(buf) % 64))
    for i in range(101):
        buf.extend(struct.pack("<3f52x", i, -i, 0.25))
    return buf


class TestWeights(unittest.TestCase):
    def test_extracts_triples_in_directory_order(self):
        expected = b"".join(struct.pack("<3f", i, -i, 0.25) for i in reversed(range(101)))
        self.assertEqual(weights(io.BytesIO(fixture())), expected)

    def test_invalid_inventory_or_data_is_rejected(self):
        for buf in (fixture(kind=1), fixture(step=0), fixture()[:-53],
                    fixture().replace(b"hc_head_read", b"hc_head_fake")):
            with self.assertRaises(ValueError):
                weights(io.BytesIO(buf))


if __name__ == "__main__":
    unittest.main()
