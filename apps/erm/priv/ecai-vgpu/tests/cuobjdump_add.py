# SPDX-License-Identifier: Apache-2.0
"""Optional external-input conformance test. See compat/sass.md for provenance."""
import hashlib
import re
import struct
import sys
from pathlib import Path
from sass_fixture import elf
from api import P,U,F,p,call,load,launch,resolve,allocate,upload,download

if len(sys.argv)!=2 or not __debug__:
    sys.exit('Run python3 run.py python3 tests/cuobjdump_add.py /path/to/add.sass')
words=re.findall(r'/\*\s*0x([0-9a-fA-F]{16})\s*\*/',Path(sys.argv[1]).read_text())
if len(words)!=32:
    sys.exit('Expected the 16-instruction add listing from offsets 0000 to 00f0.')
text=b''.join(struct.pack('<Q',int(w,16)) for w in words)
print('SASS bytes SHA-256',hashlib.sha256(text).hexdigest(),flush=True)
raw=elf(b'add',75,text,[8,8,8,4])
call('cuInit',0)
ctx=P()
call('cuCtxCreate_v2',p(ctx),0,0)
n=1007
a,b,out=[allocate(4096) for _ in range(3)]
x=[(i%17)*.25-3 for i in range(1024)]
y=[.5*i+5 for i in range(1024)]
upload(a,x,F)
upload(b,y,F)
upload(out,[-9.0]*1024,F)
m=load(raw)
launch(resolve(m,b'add'),a,b,out,U(n),grid=(4,1,1),block=(256,1,1))
assert download(out,1024,F)==[x[i]+y[i] for i in range(n)]+[-9.0]*(1024-n)
call('cuModuleUnload',m)
call('cuCtxDestroy_v2',ctx)
print('PASS on 16 public cuobjdump SASS instructions in synthetic ELF metadata. 1007 sums, 17 guards')
