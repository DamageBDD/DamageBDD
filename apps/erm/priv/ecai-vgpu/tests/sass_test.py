# SPDX-License-Identifier: Apache-2.0
"""Execute virtual-device SASS modules through the client ABI."""
import ctypes as C
import secrets
import sys
import tempfile
from pathlib import Path
from api import P,U,F,p,call,load,driver,launch,resolve,allocate,upload,download
from sass_fixture import vector
from fatbin_fixture import frame, record
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from host.sass import to_ptx


def run():
    call('cuInit',0)
    ctx=P()
    call('cuCtxCreate_v2',p(ctx),0,0)
    driver.cuModuleLoadFatBinary.argtypes=[P,P]
    class Wrapper(C.Structure):
        _fields_=[('magic',U),('version',U),('image',P),('reserved',P)]
    n=93
    a,b,out=[allocate(512) for _ in range(3)]
    x=[i*.25-3 for i in range(128)]
    y=[.5*i+5 for i in range(128)]
    upload(a,x,F)
    upload(b,y,F)
    name=('k_'+secrets.token_hex(5)).encode()
    def verify(mod,mul):
        upload(out,[-1.0]*128,F)
        launch(resolve(mod,name),out,a,b,U(n),grid=(4,1,1),block=(32,1,1))
        expected=[x[i]*y[i] if mul else x[i]+y[i] for i in range(n)]
        assert download(out,128,F)==expected+[-1.0]*(128-n)
        call('cuModuleUnload',mod)
    for sm,mul in [(75,False),(80,False),(86,True)]:
        raw=vector(name,sm,mul)
        ptx,actual=to_ptx(raw)
        assert name.decode() in ptx and sm==actual
        verify(load(raw),mul)
        fat=frame(record(2,sm,raw))
        buf=C.create_string_buffer(fat)
        wrapper=Wrapper(0x466243b1,1,C.addressof(buf),None)
        mod=P()
        call('cuModuleLoadFatBinary',p(mod),p(wrapper))
        verify(mod,mul)
        with tempfile.TemporaryDirectory() as td:
            f=Path(td)/'program.cubin'
            f.write_bytes(raw)
            call('cuModuleLoad',p(mod),bytes(f))
            verify(mod,mul)
        print(f'Synthetic sm_{sm} SASS, raw, wrapped fatbinary and file passed')
    # A second encoding of the same symbol must yield a different result.
    verify(load(vector(name,75,True)),True)
    bad=bytearray(vector(name))
    bad[128:130]=b'\xff\x7f'
    call('cuModuleLoadData',p(P()),bytes(bad),expect=(801,))
    broken=bytearray(vector(name))
    broken[48]=90
    call('cuModuleLoadData',p(P()),bytes(broken),expect=(801,))
    with tempfile.TemporaryDirectory() as td:
        for size in (4,10,71,127,len(broken)-1):
            f=Path(td)/'short.cubin'
            f.write_bytes(vector(name)[:size])
            call('cuModuleLoad',p(P()),bytes(f),expect=(200,))
    for ptr in (a,b,out):call('cuMemFree_v2',ptr)
    call('cuCtxDestroy_v2',ctx)
    print('SASS opcode change, unsupported instructions, architecture and truncated images passed')


if __name__=='__main__':
    run()
