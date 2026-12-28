# SPDX-License-Identifier: Apache-2.0
"""Verify externally compiled CUDA images through the private driver."""
import sys
from pathlib import Path
from api import P,U,F,p,call,launch,resolve,allocate,upload,download

if not __debug__ or len(sys.argv)<2:
    sys.exit('Use tests/nvcc-sm75.sh')
call('cuInit',0)
ctx=P()
call('cuCtxCreate_v2',p(ctx),0,0)
a,b,out=[allocate(4096) for _ in range(3)]
x=[(i%13)*.5-2 for i in range(1024)]
y=[.25*i+5 for i in range(1024)]
upload(a,x,F)
upload(b,y,F)
for path in sys.argv[1:]:
    upload(out,[-1.0]*1024,F)
    m=P()
    call('cuModuleLoad',p(m),bytes(Path(path)))
    launch(resolve(m,b'combine'),a,b,out,U(997),grid=(8,1,1),block=(128,1,1))
    assert download(out,1024,F)==[u+v for u,v in zip(x[:997],y[:997])]+[-1.0]*27
    call('cuModuleUnload',m)
    print('Vendor image passed 997 sums and 27 guards',Path(path).name)
call('cuCtxDestroy_v2',ctx)
