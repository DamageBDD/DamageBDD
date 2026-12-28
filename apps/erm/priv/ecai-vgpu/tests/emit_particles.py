# SPDX-License-Identifier: Apache-2.0
"""Optional fixture generation via the LLVM 19 NVPTX backend. No CUDA SDK required.

Run python3 tests/emit_particles.py [path/to/libLLVM.so.19.1].
Equivalent llc-19 command (from tests/):
llc-19 -O2 -mcpu=sm_75 -mattr=+ptx70 particles.ll -o particles.ptx
"""
import ctypes as C
import sys
from pathlib import Path

lib = C.CDLL(sys.argv[1] if len(sys.argv) > 1 else 'libLLVM.so.19.1')
P, I, S, B = C.c_void_p, C.c_int, C.c_size_t, C.c_char_p
ref = C.byref


def fn(name, result, *args):
    func = getattr(lib, 'LLVM' + name)
    func.argtypes = args
    func.restype = result
    return func


def check(status):
    if status:
        raise SystemExit(error.value.decode(errors='replace') if error.value else 'LLVM failed')


base = Path(__file__).resolve().parent
source = (base / 'particles.ll').read_bytes()
triple = b'nvptx64-nvidia-cuda'
for component in ('TargetInfo', 'Target', 'TargetMC', 'AsmPrinter'):
    fn('InitializeNVPTX' + component, None)()
ctx = fn('ContextCreate', P)()
buf = fn('CreateMemoryBufferWithMemoryRangeCopy', P, B, S, B)(source, len(source), b'particles.ll')
module, target, error, assembly = P(), P(), B(), P()
check(fn('ParseIRInContext', I, P, P, P, P)(ctx, buf, ref(module), ref(error)))
check(fn('GetTargetFromTriple', I, B, P, P)(triple, ref(target), ref(error)))
create = fn('CreateTargetMachine', P, P, B, B, B, I, I, I)
machine = create(target, triple, b'sm_75', b'+ptx70', 2, 0, 0)
if not machine:
    raise SystemExit('LLVM target initialization failed')
emit = fn('TargetMachineEmitToMemoryBuffer', I, P, P, I, P, P)
check(emit(machine, module, 0, ref(error), ref(assembly)))
data = C.string_at(fn('GetBufferStart', P, P)(assembly), fn('GetBufferSize', S, P)(assembly))
(base / 'particles.ptx').write_bytes(data)
fn('DisposeMemoryBuffer', None, P)(assembly)
fn('DisposeTargetMachine', None, P)(machine)
fn('DisposeModule', None, P)(module)
fn('ContextDispose', None, P)(ctx)
