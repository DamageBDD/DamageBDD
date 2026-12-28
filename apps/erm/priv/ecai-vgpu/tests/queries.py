# SPDX-License-Identifier: Apache-2.0
"""Query the virtual device and build a packed PTX launch from its signature."""
import ctypes as C
import sys
from pathlib import Path

sys.dont_write_bytecode = True
from api import P, S, U, allocate, call, download, driver, load, p, resolve

for symbol, types in {
    'cuDeviceGetAttribute': [P, C.c_int, C.c_int],
    'cuCtxGetFlags': [P],
    'cuFuncGetParamCount': [P, P],
    'cuFuncGetParamInfo': [P, S, P, P],
}.items():
    fn = getattr(driver, symbol)
    fn.argtypes, fn.restype = types, C.c_int


def main():
    value, flags = C.c_int(-1), U(123)
    call('cuDeviceGetAttribute', p(value), 1, 0, expect=(3,))
    call('cuInit', 0)
    limits = {1: 1024, 2: 1024, 3: 1024, 4: 64, 5: 1 << 27, 6: 65535,
              7: 65535, 8: 49152, 9: 0, 10: 32, 15: 0, 17: 1, 19: 0,
              31: 0, 40: 0, 41: 0, 83: 0}
    for attr, expected in limits.items():
        value.value = -1
        call('cuDeviceGetAttribute', p(value), attr, 0)
        assert value.value == expected, (attr, value.value, expected)
    for attr in (75, 76, 9999):  # No claimed NVIDIA compute capability
        call('cuDeviceGetAttribute', p(value), attr, 0, expect=(801,))
    call('cuDeviceGetAttribute', p(value), 1, 1, expect=(101,))
    call('cuDeviceGetAttribute', None, 1, 0, expect=(1,))
    call('cuCtxGetFlags', p(flags), expect=(201,))
    ctx = P()
    call('cuCtxCreate_v2', p(ctx), 0, 0)
    call('cuCtxGetFlags', p(flags))
    assert flags.value == 0

    module = load(Path('tests/generic.ptx').read_bytes())
    fn = resolve(module, b'voxel_id')
    count, off, size = S(), S(), S()
    call('cuFuncGetParamCount', fn, p(count))
    assert count.value == 5
    layout = []
    for i in range(count.value):
        call('cuFuncGetParamInfo', fn, i, p(off), p(size))
        layout.append((off.value, size.value))
    assert layout == [(0, 4), (8, 8), (16, 4), (20, 4), (24, 4)]
    call('cuFuncGetParamInfo', fn, 1, p(off), None)
    assert off.value == 8
    call('cuFuncGetParamInfo', fn, count.value, p(off), p(size), expect=(1,))
    call('cuFuncGetParamCount', fn, None, expect=(1,))

    out = allocate(16)
    length = S(sum(layout[-1]))
    packed = C.create_string_buffer(length.value)
    for (offset, width), arg in zip(layout, (4, out.value, 1, 1, 7)):
        packed[offset:offset + width] = arg.to_bytes(width, 'little')
    extra = (P * 5)(1, C.addressof(packed), 2, C.addressof(length), None)
    call('cuLaunchKernel', fn, 1, 1, 1, 4, 1, 1, 0, None, None, extra)
    assert download(out, 4) == [8, 7, 6, 5]
    call('cuMemFree_v2', out)
    call('cuModuleUnload', module)
    call('cuFuncGetParamInfo', fn, 0, p(off), p(size), expect=(400,))
    call('cuFuncGetParamCount', fn, p(count), expect=(400,))
    call('cuCtxDestroy_v2', ctx)
    print('17 device attributes, context flags and signature-driven packed launch passed')


if __name__ == '__main__':
    main()
