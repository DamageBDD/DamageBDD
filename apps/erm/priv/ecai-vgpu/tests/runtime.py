#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build a standalone, dynamically linked Runtime API test with embedded PTX."""
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root))
from local import run
from fatbin_fixture import pack

with tempfile.TemporaryDirectory(prefix='ecai-cudart-') as tmp:
    wd = Path(tmp)
    image = pack((root / 'tests/generic.ptx').read_bytes())
    (wd / 'runtime_image.inc').write_text(','.join(map(str, image)) + '\n')
    client = wd / 'runtime-client'
    for soname, abi in [('10.2',10020), ('11.0',11000), ('12',12000)]:
        print('Testing dynamic runtime ABI',soname,flush=True)
        subprocess.run([*shlex.split(os.environ.get('CC', 'cc')), '-std=gnu11', '-O2',
                        '-Wall', '-Wextra', '-I', str(wd), str(root / 'tests/runtime.c'),
                        '-DEXPECTED_ABI='+str(abi),
                        '-L', str(root / 'build/guest'), '-l:libcudart.so.'+soname,
                        '-o', str(client)], check=True)
        run([str(client)], timeout=180).check_returncode()
