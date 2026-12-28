# SPDX-License-Identifier: Apache-2.0
"""Extract bounded PTX and CUDA ELF images from one raw CUDA fatbinary."""
import struct

MAGIC = 0xba55ed50
MAX_BYTES = 32 * 1024 * 1024
MAX_RECORDS = 256
_FRAME = struct.Struct('<IHHQ')
# Entry offsets 0, 2, 4, 8, 16, 28, 40 and 56. The other metadata and
# optional fields after the fixed prefix are never used as pointers.
_RECORD = struct.Struct('<HHIQI8xI8xQ8xQ')


def _lz4(data: bytes, size: int) -> bytes:
    """Decode a single raw block with overlap copies and bounded expansion."""
    pos = 0
    out = bytearray()

    def extended(n):
        nonlocal pos
        if n == 15:
            while True:
                if pos >= len(data):
                    raise ValueError('truncated LZ4 length')
                v = data[pos]
                pos += 1
                n += v
                if v != 255:
                    break
        return n

    while pos < len(data):
        token = data[pos]
        pos += 1
        n = extended(token >> 4)
        if n > len(data) - pos or n > size - len(out):
            raise ValueError('invalid LZ4 literal length')
        out.extend(data[pos:pos+n])
        pos += n
        if pos == len(data):
            break
        if len(data) - pos < 2:
            raise ValueError('truncated LZ4 offset')
        back = data[pos] | (data[pos+1] << 8)
        pos += 2
        n = 4 + extended(token & 15)
        if not 0 < back <= len(out) or n > size - len(out):
            raise ValueError('invalid LZ4 back-reference')
        start = len(out) - back
        # Slice only the requested portion when n < back. A match may
        # extend into its own output, repeating the source periodically.
        chunk = out[start:start+n]
        if n > back:
            chunk = (chunk * ((n + back - 1) // back))[:n]
        out.extend(chunk)
    if len(out) != size:
        raise ValueError('incorrect LZ4 output length')
    return bytes(out)


def _zstd(data: bytes, size: int) -> bytes:
    """Use the optional system decoder with a fixed-size destination."""
    if not data.startswith(b'\x28\xb5\x2f\xfd'):
        raise NotImplementedError('unknown fatbinary compression frame')
    import ctypes as C
    try:
        decode = C.CDLL('libzstd.so.1').ZSTD_decompress
    except (OSError, AttributeError) as exc:
        raise NotImplementedError('Zstandard entry needs libzstd.so.1') from exc
    decode.argtypes = (C.c_void_p, C.c_size_t, C.c_char_p, C.c_size_t)
    decode.restype = C.c_size_t
    result = C.create_string_buffer(size)
    if decode(result, size, data, len(data)) != size:
        raise ValueError('invalid Zstandard data or length')
    return result.raw


def images(data: bytes) -> list[tuple[str, int, bytes]]:
    """Return PTX first then cubins, newest numeric target first within each.

    Structural errors fail the frame. An unsupported kind, codec or version
    may coexist with a usable alternative. No wrapper pointers are read here.
    """
    if not _FRAME.size <= len(data) <= MAX_BYTES:
        raise ValueError('invalid fatbinary length')
    magic, version, pos, body = _FRAME.unpack_from(data)
    if magic != MAGIC:
        raise ValueError('expected raw CUDA fatbinary')
    if version != 1:
        raise NotImplementedError('unsupported fatbinary frame version')
    if pos < _FRAME.size or pos % 8 or not body or body % 8 or pos + body != len(data):
        raise ValueError('invalid fatbinary frame extent')

    result = []
    total = count = 0
    unsupported = 'no supported CUDA image'
    while pos < len(data):
        count += 1
        if count > MAX_RECORDS or len(data) - pos < _RECORD.size:
            raise ValueError('too many or incomplete fatbinary records')
        kind, ver, header, padded, used, sm, flags, decoded = _RECORD.unpack_from(data, pos)
        start = pos + header
        pos = start + padded
        if (header < _RECORD.size or header % 8 or not padded or padded % 8
                or used > padded or pos > len(data)):
            raise ValueError('invalid fatbinary image extent')
        if kind not in (1, 2) or ver >> 8 != 1:
            continue
        codec = flags & 0xf000
        if codec not in (0, 0x2000, 0x8000):
            unsupported = 'unsupported fatbinary compression'
            continue
        if codec and (not used or not decoded):
            raise ValueError('missing compressed or decoded image length')
        if not codec and decoded:
            unsupported = 'unrecognized compressed image'
            continue
        stored = used or padded
        if padded - stored >= 8 or any(data[start+stored:pos]):
            raise ValueError('incorrect fatbinary image padding')
        total += decoded or stored
        if total > MAX_BYTES:
            raise ValueError('fatbinary output limit')
        payload = data[start:start+stored]
        try:
            if codec == 0x2000:
                payload = _lz4(payload, decoded)
            elif codec == 0x8000:
                payload = _zstd(payload, decoded)
        except NotImplementedError as exc:
            unsupported = str(exc)
            continue

        if kind == 1:
            payload = payload.rstrip(b'\0')
            if not payload or b'\0' in payload:
                raise ValueError('invalid PTX text extent')
            result.append(('ptx', sm, payload))
        else:
            if len(payload) < 20 or payload[:4] != b'\x7fELF':
                raise ValueError('invalid cubin ELF prefix')
            if payload[5] != 1 or payload[18:20] != b'\xbe\x00':
                unsupported = 'expected little-endian CUDA ELF'
                continue
            result.append(('cubin', sm, payload))
    if not result:
        raise NotImplementedError(unsupported)
    return sorted(result, key=lambda item: (item[0] != 'ptx', -item[1]))
