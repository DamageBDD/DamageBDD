#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check a standalone module against this translator. No kernel is launched."""
import argparse
import ctypes as C
from pathlib import Path
import sys
sys.path.insert(0,str(Path(__file__).resolve().parent/"host"))
from lower import translate, Reject
from module_image import lower_image
from local import run


def jit(paths):
    lib = C.CDLL('libcuda.so.1')
    def call(fn, *args):
        status = fn(*args)
        if status:
            raise RuntimeError(f'{fn.__name__} returned {status}')
    ctx = C.c_void_p()
    call(lib.cuInit, 0)
    call(lib.cuCtxCreate_v2, C.byref(ctx), 0, 0)
    try:
        for path in paths:
            mod = C.c_void_p()
            call(lib.cuModuleLoad, C.byref(mod), bytes(path))
            call(lib.cuModuleUnload, mod)
            print(f'JIT OK  {path}')
    finally:
        call(lib.cuCtxDestroy_v2, ctx)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--jit',action='store_true',help='also compile with the private driver')
    p.add_argument('paths',nargs='+',type=Path)
    args = p.parse_args()
    ok = True
    for path in args.paths:
        try:
            if path.stat().st_size>32*1024**2:
                raise Reject('over 32 MiB')
            entries,_ = lower_image(path.read_bytes(), translate, Reject)
            for name,widths in entries.items():
                print(f'{path}  {name}  parameter bytes {widths}',flush=True)
        except (OSError, Reject, ValueError, OverflowError) as exc:
            print(f'{path} rejected  {exc}',file=sys.stderr)
            ok = False
    if not ok:
        return 1
    if args.jit:
        return run([sys.executable, '-c', 'from check_ptx import jit, Path, sys; jit(map(Path, sys.argv[1:]))',
                    *(p.resolve() for p in args.paths)]).returncode
    return 0


if __name__=='__main__':
    sys.exit(main())
