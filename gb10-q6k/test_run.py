# SPDX-License-Identifier: MIT
import struct
import tempfile
import unittest

from run import directory, EXPECTED


def name(text):
    return struct.pack("<Q", len(text)) + text.encode()


class DirectoryTest(unittest.TestCase):
    def test_inventory_alignment_and_truncation(self):
        with tempfile.TemporaryFile() as f:
            f.write(struct.pack("<4sIQQ", b"GGUF", 3, sum(EXPECTED.values()), 2))
            f.write(name("general.alignment") + struct.pack("<II", 4, 64))
            f.write(name("tokens") + struct.pack("<IIQ", 9, 8, 1) + name("example"))
            end = 0
            index = 0
            for (k, m), count in EXPECTED.items():
                for _ in range(count):
                    f.write(name(f"blk.{index}.attn_q.weight"))
                    f.write(struct.pack("<IQQQQIQ", 4, k, m, 1, 1, 14, end))
                    end += k*m//256*210
                    index += 1
            base = (f.tell()+63)//64*64
            f.truncate(base+end)
            f.seek(0)
            start, groups = directory(f)
            self.assertEqual(start, base)
            self.assertEqual(len(groups[1536, 3072]), 32)
            f.truncate(base+end-1)
            f.seek(0)
            with self.assertRaisesRegex(ValueError, "truncated"):
                directory(f)

    def test_reject_other_models(self):
        with tempfile.TemporaryFile() as f:
            f.write(struct.pack("<4sIQQ", b"GGUF", 3, 0, 0))
            f.seek(0)
            with self.assertRaisesRegex(ValueError, "inventory"):
                directory(f)


if __name__ == "__main__":
    unittest.main()
