# SPDX-License-Identifier: Apache-2.0
"""Fatbinary parser coverage. Set ECAI_TEST_NVCC=1 for a real local nvcc round trip."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'host'))
from fatbin import MAX_BYTES, MAX_RECORDS, images
from fatbin_fixture import pack, frame, record

PTX = b'.version 7.0\n.target sm_75\n.address_size 64\n.visible .entry noop() { ret; }\n'


def elf(sm):
    # Minimal CUDA ELF64 header stub for container tests only.
    ident = b'\x7fELF\x02\x01\x01' + bytes(9)
    return struct.pack('<16sHHIQQQIHHHHHH', ident, 2, 190, 1, 0, 0, 0, sm,
                       64, 0, 0, 64, 0, 0)


def altered(blob, offset, fmt, value):
    b = bytearray(blob)
    struct.pack_into('<' + fmt, b, offset, value)
    return bytes(b)


class FatbinTests(unittest.TestCase):
    def test_ptx(self):
        ptx = (ROOT / 'tests/particles.ptx').read_bytes()
        self.assertEqual(images(pack(ptx + b'\0')), [('ptx', 75, ptx)])

    def test_mixed(self):
        target = PTX.replace(b'sm_75', b'sm_86')
        blob = frame(record(2, 70, elf(70)), record(1, 75, PTX),
                     record(1, 86, target, extra=bytes(16)), record(2, 89, elf(89)))
        self.assertEqual(images(blob), [('ptx', 86, target), ('ptx', 75, PTX),
                                        ('cubin', 89, elf(89)), ('cubin', 70, elf(70))])

    def test_lz4(self):
        # Copy an overlapping sequence with a 2-byte offset and extended
        # length, then a terminal literal run with a multi-byte length.
        suffix = b' ' * 320 + b'\n' + PTX + b'\0'
        raw = b'//' * 162 + suffix
        block = b'\x2f//\x02\x00\xff' + bytes([322 - 19 - 255, 0xf0, 255, len(suffix)-270]) + suffix
        rec = record(1, 75, block, flags=0x2011, expanded=len(raw))
        self.assertEqual(images(frame(rec)), [('ptx', 75, raw[:-1])])

    def test_zstd(self):
        # Single-segment Zstandard frame containing one raw block.
        packet = (b'\x28\xb5\x2f\xfd\x20' + bytes([len(PTX)])
                  + (len(PTX)*8+1).to_bytes(3, 'little') + PTX)
        try:
            entries = images(frame(record(1, 75, packet, flags=0x8011, expanded=len(PTX))))
        except NotImplementedError as ex:
            if 'libzstd' in str(ex):
                self.skipTest(str(ex))
            raise
        self.assertEqual(entries, [('ptx', 75, PTX)])

    def test_invalid_lengths(self):
        blob = pack(PTX)
        for size in range(len(blob)):
            with self.assertRaises(ValueError):
                images(blob[:size])
        for offset, fmt, value in [(0, 'I', 0x466243b1), (6, 'H', 8), (8, 'Q', 2**64-1),
                                   (20, 'I', 0), (20, 'I', 2**31), (24, 'Q', 0),
                                   (24, 'Q', 2**64-1), (32, 'I', 1024)]:
            with self.assertRaises(ValueError):
                images(altered(blob, offset, fmt, value))
        with self.assertRaises(ValueError):
            images(blob + b'\0')
        with self.assertRaises(ValueError):
            images(frame(record(1, 75, PTX + b'\0suffix')))
        with self.assertRaises(ValueError):
            images(frame(record(2, 75, b'invalid ELF')))
        with self.assertRaises(ValueError):
            images(frame(*([record(1, 75, PTX)] * (MAX_RECORDS+1))))

    def test_compressed_bounds(self):
        for block, size in [(b'\xf0', 16), (b'\x10a\x00\x00', 6), (b'\x10a\x02\x00', 6),
                            (b'\x1fa\x01\x00', 24), (b'\x10a', 4), (b'\x20a', 2),
                            (b'\x1aa\x01\x00', 4), (b'\x10a', MAX_BYTES+1)]:
            with self.assertRaises(ValueError):
                images(frame(record(1, 75, block, flags=0x2011, expanded=size)))

    def test_fallback(self):
        for rec in [record(4, 50, b'old'), record(1, 75, PTX, flags=0x1011),
                    altered(record(1, 75, PTX), 2, 'H', 0x301)]:
            with self.assertRaises(NotImplementedError):
                images(frame(rec))
            self.assertEqual(images(frame(rec, record(1, 75, PTX))), [('ptx', 75, PTX)])

    def test_translator_fallback(self):
        from lower import Reject, translate
        from module_image import lower_image
        src = (ROOT / 'tests/particles.ptx').read_bytes()
        bad = src.replace(b'sm_75', b'sm_86').replace(b'fma.rn.f32', b'unknown.f32')
        blob = frame(record(1, 75, src), record(1, 86, bad))
        self.assertEqual(lower_image(blob, translate, Reject), translate(src.decode('ascii')))

    @unittest.skipUnless(os.getenv('ECAI_TEST_NVCC') == '1', 'optional nvcc integration')
    def test_nvcc(self):
        with tempfile.TemporaryDirectory() as folder:
            src = Path(folder) / 'check.cu'
            out = Path(folder) / 'check.fatbin'
            src.write_text('extern "C" __global__ void add_one(unsigned *v) { ++v[threadIdx.x]; }\n')
            for opts in (['--no-compress'], []):
                subprocess.run(['nvcc', '--fatbin', *opts, '--generate-code=arch=compute_86,code=[compute_86,sm_86]',
                                str(src), '-o', str(out)], check=True)
                entries = images(out.read_bytes())
                self.assertIn(('ptx', 86), [e[:2] for e in entries])
                self.assertIn(('cubin', 86), [e[:2] for e in entries])
                self.assertIn(b'add_one', next(e[2] for e in entries if e[0] == 'ptx'))


if __name__ == '__main__':
    unittest.main(verbosity=2)
