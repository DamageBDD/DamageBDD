# SPDX-License-Identifier: Apache-2.0
"""Synthetic CUDA fatbinary fixture builder for ECAI integration tests."""
import re
import struct
from pathlib import Path


def record(kind: int, sm: int, data: bytes, *, flags=0x15, expanded=0,
           version=(7, 0), extra=b'') -> bytes:
    """Build one record. Pass pre-compressed data when expanded is nonzero."""
    padded = data + bytes(-len(data) % 8)
    header = struct.pack('<HHIQIIHHIIIQQQ', kind, 0x101, 64 + len(extra), len(padded),
                         len(data) if expanded else 0, 0, version[1], version[0], sm,
                         0, 0, flags, 0, expanded)
    return header + extra + padded


def frame(*records: bytes) -> bytes:
    body = b''.join(records)
    return struct.pack('<IHHQ', 0xba55ed50, 1, 16, len(body)) + body


def pack(ptx: bytes) -> bytes:
    """Wrap one PTX image, for cuModuleLoadData or __cudaRegisterFatBinary."""
    target = re.search(rb'\.target\s+sm_(\d+)', ptx)
    version = re.search(rb'\.version\s+(\d+)\.(\d+)', ptx)
    if not target or not version:
        raise ValueError('expected a PTX .version and .target sm_N declaration')
    text = ptx.rstrip(b'\0') + b'\0'
    return frame(record(1, int(target[1]), text, version=tuple(map(int, version.groups()))))


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    args.output.write_bytes(pack(args.source.read_bytes()))
