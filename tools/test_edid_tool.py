#!/usr/bin/env python3
"""Unit tests for edid_tool.replace_dv (VSVDB_MODE=replace). Run: python3 tools/test_edid_tool.py"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import edid_tool as et  # noqa: E402

CAPTURE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "captures", "edid_nodv.bin")
OLD = bytes.fromhex("eb0146d0004903485798a953")
NEW = bytes.fromhex("eb0146d000490380a15855a2")


def base_edid():
    if os.path.exists(CAPTURE):
        with open(CAPTURE, "rb") as f:
            return f.read()
    # synthetic fallback: base block + one CTA block with a short audio block
    b = bytearray(128)
    b[0:8] = bytes.fromhex("00ffffffffffff00")
    b[0x7E] = 1
    et.checksum_fix(b)
    c = bytearray(128)
    c[0], c[1], c[2], c[3] = 2, 3, 8, 0x70
    c[4:8] = bytes([0x23, 0x09, 0x07, 0x07])
    et.checksum_fix(c)
    return bytes(b + c)


class ReplaceDv(unittest.TestCase):
    def setUp(self):
        self.src = et.add_dv(base_edid(), OLD)

    def test_replaces_in_place(self):
        out = et.replace_dv(self.src, NEW)
        self.assertEqual(len(out), len(self.src))
        self.assertIn(NEW, out)
        self.assertNotIn(OLD, out)
        self.assertEqual(out[:-128], self.src[:-128])  # every earlier block untouched
        self.assertEqual(sum(out[-128:]) & 0xFF, 0)
        self.assertEqual(out[-128:-128 + 4], self.src[-128:-128 + 4])

    def test_same_vsvdb_is_identity(self):
        self.assertEqual(et.replace_dv(self.src, OLD), self.src)

    def test_no_dv_block(self):
        with self.assertRaises(SystemExit):
            et.replace_dv(base_edid(), NEW)

    def test_two_dv_blocks_refused(self):
        with self.assertRaises(SystemExit):
            et.replace_dv(et.add_dv(self.src, OLD), NEW)

    def test_non_12_byte_block_refused(self):
        src = et.add_dv(base_edid(), OLD + b"\x00")
        src = bytearray(src)
        src[-128 + 4] = 0xEC  # header: tag 7, length 12
        blk = bytearray(src[-128:])
        et.checksum_fix(blk)
        src[-128:] = blk
        with self.assertRaises(SystemExit):
            et.replace_dv(bytes(src), NEW)

    def test_bad_checksum_refused(self):
        src = bytearray(self.src)
        src[-1] ^= 0xFF
        with self.assertRaises(SystemExit):
            et.replace_dv(bytes(src), NEW)

    def test_bad_new_vsvdb_refused(self):
        for bad in (NEW[:11], NEW + b"\x00", bytes.fromhex("eb0100000000000000000000")):
            with self.assertRaises(SystemExit):
                et.replace_dv(self.src, bad)

    def test_append_path_unchanged(self):
        out = et.add_dv(base_edid(), OLD)
        self.assertEqual(len(out), len(base_edid()) + 128)


if __name__ == "__main__":
    unittest.main()
