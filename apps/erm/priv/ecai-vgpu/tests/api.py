# SPDX-License-Identifier: Apache-2.0
"""Exercise PTX translation through the guest's CUDA Driver ABI, in a private test session."""
import ctypes as C
import os
import secrets
import struct
from pathlib import Path

if not __debug__:
    raise RuntimeError("Run tests without Python assertion suppression")
if not os.environ.get('ECAI_PORT'):
    raise SystemExit('Use make test to run against the isolated virtual device')

P, U, Q, F, S = C.c_void_p, C.c_uint32, C.c_uint64, C.c_float, C.c_size_t
p = C.byref
driver = C.CDLL(str(Path('build/guest/libcuda.so.1').resolve()))
types = {
    'cuInit': [U], 'cuDeviceGetCount': [P], 'cuDeviceGet': [P, U],
    'cuDeviceGetName': [P, C.c_int, C.c_int],
    'cuDeviceTotalMem_v2': [P, C.c_int], 'cuMemGetInfo_v2': [P, P],
    'cuCtxCreate_v2': [P, U, U], 'cuCtxDestroy_v2': [P],
    'cuCtxGetCurrent': [P], 'cuCtxGetDevice': [P], 'cuStreamSynchronize': [P],
    'cuCtxSynchronize': [], 'cuModuleLoadData': [P, P],
    'cuModuleLoad': [P, P], 'cuModuleLoadDataEx': [P, P, U, P, P],
    'cuModuleGetFunction': [P, P, P], 'cuModuleUnload': [P],
    'cuMemAlloc_v2': [P, S], 'cuMemFree_v2': [Q],
    'cuMemcpyHtoD_v2': [Q, P, S], 'cuMemcpyDtoH_v2': [P, Q, S],
    'cuMemcpyDtoD_v2': [Q, Q, S], 'cuMemsetD8_v2': [Q, C.c_uint8, S],
    'cuMemsetD16_v2': [Q, C.c_uint16, S], 'cuMemsetD32_v2': [Q, U, S],
    'cuGetErrorName': [C.c_int, P], 'cuGetErrorString': [C.c_int, P],
    'cuLaunchKernel': [P] + [U] * 7 + [P] * 3,
}
for symbol, signature in types.items():
    f = getattr(driver, symbol)
    f.argtypes = signature
    f.restype = C.c_int


def call(name, *args, expect=(0,)):
    code = getattr(driver, name)(*args)
    if code not in expect:
        raise AssertionError(f'{name} returned {code}, expected one of {expect}')


def load(source):
    module = P()
    call('cuModuleLoadData', p(module), source)
    return module


def resolve(module, name):
    fn = P()
    call('cuModuleGetFunction', p(fn), module, name)
    return fn


def allocate(n):
    buf = Q()
    call('cuMemAlloc_v2', p(buf), n)
    return buf


def upload(addr, values, scalar=U):
    data = (scalar * len(values))(*values)
    call('cuMemcpyHtoD_v2', addr, data, C.sizeof(data))


def download(addr, n, scalar=U):
    data = (scalar * n)()
    call('cuMemcpyDtoH_v2', data, addr, C.sizeof(data))
    return list(data)


def launch(fn, *params, grid=(1, 1, 1), block=(1, 1, 1), status=0, shared=0):
    args = (P * len(params))(*(C.addressof(v) for v in params))
    call('cuLaunchKernel', fn, *grid, *block, shared, None, args, None, expect=(status,))
    if not status:
        call('cuCtxSynchronize')


def exercise_lighting(out, src):
    # Both a different name and a different instruction. A name-based fallback
    # or the previous byte-matched host path would fail this test.
    name = b'colour_' + secrets.token_hex(6).encode()
    text = Path('lighting.ptx').read_bytes()
    changed = text.replace(b'rift_light', name).replace(b'%r20, 126;', b'%r20, 125;')
    original, mod = P(), P()
    call('cuModuleLoad', p(original), b'lighting.ptx')
    call('cuModuleLoadDataEx', p(mod), changed, 0, None, None)
    call('cuModuleGetFunction', p(P()), mod, b'rift_light', expect=(500,))
    fn = resolve(mod, name)
    upload(src, [0, 0, 1, 0])
    baseline = resolve(original, b'rift_light')
    launch(baseline, out, src, U(1), U(3), U(2), block=(9, 1, 1))
    assert download(out, 6) == [126 << 8, 0, 0, 0, 0, 0]
    call('cuModuleUnload', original)
    launch(baseline, out, src, U(1), U(3), U(2), status=400)
    launch(fn, out, src, U(1), U(3), U(2), block=(9, 1, 1))
    assert download(out, 6) == [125 << 8, 0, 0, 0, 0, 0]
    launch(fn, out, src, U(0), U(3), U(2), block=(9, 1, 1))
    assert download(out, 6) == [0] * 6
    call('cuModuleUnload', mod)
    print('Renamed and edited lighting kernel changed the output as predicted')


def exercise_module(out, src):
    # Rename every entry independently each run to avoid a finite dispatch list.
    names = (b'scaled_accumulate', b'voxel_id', b'mirror', b'ticket')
    mapped = {n: b'test_' + secrets.token_hex(8).encode() for n in names}
    text = Path('tests/generic.ptx').read_bytes()
    for old, new in mapped.items():
        text = text.replace(old + b'(', new + b'(')
    mod = load(text)
    saxpy, voxels, mirror, ticket = [resolve(mod, mapped[n]) for n in names]

    # Check one single-rounding FMA cancellation case as well as exact quarter
    # values. A multiply rounded to f32 followed by an add would produce zero.
    x = [1.0 - 2 ** -23] + [float(i - 31) * .25 for i in range(72)]
    y = [-1.0] + [float(70 - i) * .5 for i in range(72)]
    scale = F(1.0 + 2 ** -23)
    expected = [F(scale.value * a + b).value for a, b in zip(x, y)]
    assert expected[0] == -(2 ** -46)
    upload(src, x, F)
    upload(out, y + [-404.0] * 23, F)
    launch(saxpy, out, src, scale, U(len(x)), grid=(3, 1, 1), block=(32, 1, 1))
    assert download(out, 96, F) == expected + [-404.0] * 23

    for depth, bz in [(1, 1), (3, 2)]:
        w, h, gz = 11, 5, (depth + bz - 1) // bz
        n, mask = w * h * depth, 0xcde78781
        guard = 0xdeadbeef
        upload(out, [guard] * (n + 2))
        if bz == 1:
            launch(voxels, U(w), Q(out.value + 4), U(h), U(depth), U(mask),
                   grid=(3, 2, gz), block=(4, 3, bz))
        else:
            # Packed launch extra, with 4 bytes' padding before the u64.
            payload = struct.pack('<I4xQIII', w, out.value + 4, h, depth, mask)
            data = C.create_string_buffer(payload)
            size = S(len(payload) - 1)
            extra = (P * 5)(1, C.addressof(data), 2, C.addressof(size), None)
            args = (voxels, 3, 2, gz, 4, 3, bz, 0, None, None, extra)
            call('cuLaunchKernel', *args, expect=(1,))
            size.value = len(payload)
            call('cuLaunchKernel', *args)
            call('cuStreamSynchronize', None)
        assert download(out, n + 2) == [guard] + [(i ^ mask) + gz for i in range(n)] + [guard]

    launch(mirror, out, grid=(5, 1, 1), block=(32, 1, 1))
    assert download(out, 160) == [(i ^ 31) for i in range(160)]

    count = 19 * 9
    upload(src, [0])
    upload(out, [0xffffffff] * count)
    launch(ticket, out, src, grid=(19, 1, 1), block=(9, 1, 1))
    assert download(src, 1) == [count]
    assert sorted(download(out, count)) == list(range(count))
    call('cuModuleUnload', mod)
    print('Multi-entry PTX passed 1D FMA, 2D/3D tails, static shared exchange and atomic tickets')


def exercise_compiler_output(positions, velocities):
    """Run raw LLVM NVPTX output with two device-resident state arrays."""
    module = P()
    call('cuModuleLoad', p(module), b'tests/particles.ptx')
    advance = resolve(module, b'advance_particles')
    count, lanes = 257, 320
    dt, acceleration = 1 / 64, -9.75
    x = [(i - 128) * .25 for i in range(count)] + [1234.0] * (lanes - count)
    v = [(i % 17 - 8) * .125 for i in range(count)] + [-5678.0] * (lanes - count)
    upload(positions, x, F)
    upload(velocities, v, F)
    for step in range(1, 18):
        launch(advance, positions, velocities, U(count), F(dt), F(acceleration),
               grid=(5, 1, 1), block=(64, 1, 1))
        # These inputs and every intermediate fit exactly in binary32.
        for i in range(count):
            v[i] += acceleration * dt
            x[i] += v[i] * dt
        if step in (1, 17):
            assert download(positions, lanes, F) == x, f'position mismatch at step {step}'
            assert download(velocities, lanes, F) == v, f'velocity mismatch at step {step}'
    call('cuModuleUnload', module)
    print('LLVM NVPTX particle kernel passed 17 steps for 257 particles and 63 guard lanes')


def exercise_vectors(out, src):
    module = load(Path('tests/vector.ptx').read_bytes())
    fn = resolve(module, b'rotate_block')
    values = list(range(512))
    upload(src, values)
    launch(fn, out, src, grid=(8, 1, 1), block=(16, 1, 1), shared=256)
    expected = []
    for group in range(8):
        for lane in range(16):
            i = 64 * group + 4 * ((lane + 1) % 16)
            expected.extend([i + 3, i, i + 1, i + 2])
    assert download(out, 512) == expected
    launch(fn, out, src, block=(8, 1, 1), shared=256, status=1)
    launch(fn, out, src, block=(16, 1, 1), shared=240, status=700)
    call('cuModuleUnload', module)
    print('Vector loads, local and dynamic shared memory and launch bounds passed')


def exercise_rejections(out):
    header = b'.version 7.0\n.target sm_75\n.address_size 64\n'
    call('cuModuleLoadData', p(P()), b'\x7fELF', expect=(200,))
    # A broken branch is malformed. Warp shuffle is valid PTX outside the subset.
    cases = [(b'bra NO_SUCH_LABEL;', 218),
             (b'shfl.sync.idx.b32 %r0, %r0, 0, 0x1f, 0xffffffff;', 801)]
    for op, status in cases:
        invalid = header + b'.visible .entry invalid() { .reg .b32 %r0; mov.u32 %r0, 1; ' + op + b' ret; }'
        call('cuModuleLoadData', p(P()), invalid, expect=(status,))

    # Checked only on the private translator, never on an NVIDIA device.
    watchdog = load(header + b'''
.visible .entry budget(.param .u32 flag)
{
    .reg .b32 %r<1>;
    .reg .pred %p<1>;
    ld.param.u32 %r0, [flag];
    setp.ne.u32 %p0, %r0, 0;
WAIT:
    @%p0 bra WAIT;
    ret;
}
.visible .entry bounds(.param .u64 dst)
{
    .reg .b64 %rd<1>;
    ld.param.u64 %rd0, [dst];
    st.global.u32 [%rd0], 33;
    ret;
}
''')
    budget = resolve(watchdog, b'budget')
    bounds = resolve(watchdog, b'bounds')
    launch(budget, U(0), grid=(0, 1, 1), status=1)
    launch(budget, U(0))
    launch(budget, U(1), status=702)
    launch(bounds, Q(out.value + 4096), status=700)
    launch(bounds, Q(out.value + 4092))
    assert download(out.value + 4092, 1) == [33]
    call('cuModuleUnload', watchdog)
    print('Invalid PTX, unsupported instructions, infinite loop and out-of-bounds store rejected')


def exercise_memory(out, src):
    available, total, advertised = S(), S(), S()
    call('cuMemGetInfo_v2', p(available), p(total))
    call('cuDeviceTotalMem_v2', p(advertised), 0)
    assert total.value == advertised.value == available.value + 8192
    call('cuMemAlloc_v2', p(Q()), 0, expect=(1,))
    call('cuMemAlloc_v2', p(Q()), total.value + 1, expect=(2,))
    call('cuMemsetD32_v2', src, 0xabcdef00, 4)
    call('cuMemsetD16_v2', src.value + 4, 0x1234, 2)
    call('cuMemsetD8_v2', src.value + 11, 0x56, 1)
    call('cuMemcpyDtoD_v2', out.value + 4, src, 16)
    assert download(out.value + 4, 4) == [0xabcdef00, 0x12341234, 0x56cdef00, 0xabcdef00]
    sample = (U * 2)(1, 2)
    call('cuMemcpyHtoD_v2', src.value + 4092, sample, 8, expect=(1,))
    call('cuMemcpyDtoH_v2', sample, out.value + 4092, 8, expect=(1,))
    call('cuMemcpyDtoD_v2', out.value + 4092, src, 8, expect=(1,))
    call('cuMemsetD32_v2', src.value + 1, 0, 1, expect=(1,))


def main():
    n = U()
    call('cuDeviceGetCount', p(n), expect=(3,))
    call('cuInit', 0)
    call('cuDeviceGetCount', p(n))
    assert n.value == 1
    device = U()
    call('cuDeviceGet', p(device), 1, expect=(101,))
    call('cuDeviceGet', p(device), 0)
    name = C.create_string_buffer(128)
    call('cuDeviceGetName', name, len(name), device.value)
    if not name.value.startswith(b'ECAI'):
        raise RuntimeError('Tests require the private ECAI device')
    handle = P()
    call('cuCtxCreate_v2', p(handle), 0, device.value)
    current, ordinal = P(), U(42)
    call('cuCtxCreate_v2', p(P()), 0, device.value, expect=(801,))
    call('cuCtxGetCurrent', p(current))
    call('cuCtxGetDevice', p(ordinal))
    assert current.value == handle.value and ordinal.value == device.value
    error = C.c_char_p()
    call('cuGetErrorName', 700, p(error))
    assert error.value == b'CUDA_ERROR_ILLEGAL_ADDRESS'
    call('cuGetErrorString', 700, p(error))
    assert error.value
    out, src = allocate(4096), allocate(4096)
    exercise_memory(out, src)
    exercise_lighting(out, src)
    exercise_module(out, src)
    exercise_compiler_output(out, src)
    exercise_vectors(out, src)
    exercise_rejections(out)
    call('cuMemFree_v2', out)
    call('cuMemFree_v2', out, expect=(1,))
    call('cuMemFree_v2', src)
    call('cuCtxDestroy_v2', handle)
    call('cuCtxGetCurrent', p(current))
    assert current.value is None
    print('Memory ranges, device discovery and context lifecycle passed')


if __name__ == '__main__':
    main()
