# SPDX-License-Identifier: Apache-2.0
"""Lift a bounded set of 128-bit Turing/Ampere encodings to our PTX subset.

No external disassembler, lookup by kernel name or guessed entry signature.
Control flags outside bits 0..104 are scheduling metadata. Unsupported forms
including branches, register modifiers and relocation records fail the module.
"""
import re
import struct

EH = struct.Struct('<16sHHIQQQIHHHHHH')
SH = struct.Struct('<IIQQQQIIQQ')


def require(test, reason):
    if not test:
        raise ValueError(reason)


def supported(test, reason):
    if not test:
        raise NotImplementedError(reason)


def sections(blob):
    require(EH.size <= len(blob) <= 32<<20, 'cubin length')
    ident,typ,machine,_,_,_,table,flags,eh,_,_,size,n,strings = EH.unpack_from(blob)
    require(ident[:6] == b'\x7fELF\x02\x01' and machine == 190 and eh == EH.size, 'expected CUDA ELF64')
    supported(typ == 2, 'only fully linked EXEC cubins')
    sm = flags & 255
    supported(sm in (75,80,86), f'SM {sm} encoding')
    require(size==SH.size and 0<strings<n<=4096 and table+n*size<=len(blob), 'bad section table')
    headers = [SH.unpack_from(blob,table+size*i) for i in range(n)]
    def content(h):
        off,num=h[4:6]
        require(off+num<=len(blob),'truncated ELF section')
        return memoryview(blob)[off:off+num]
    require(headers[strings][1]==3, 'missing section names')
    labels = bytes(content(headers[strings]))
    index = {}
    total=0
    for h in headers[1:]:
        start=h[0]
        stop=labels.find(b'\0',start,start+1025)
        require(stop>=start,'invalid section name')
        name=labels[start:stop].decode('ascii')
        supported(not(h[1] in (4,9) and h[5]), 'unresolved SASS relocation')
        if not name.startswith(('.text.','.nv.info.')):
            continue
        require(name not in index, 'duplicate cubin section')
        total+=h[5]
        require(total<=len(blob),'overlapping code extent')
        index[name]=content(h)
    return sm,index


def signature(info):
    pos=0
    base,declared=None,None
    params={}
    while pos<len(info):
        require(len(info)-pos>=4,'short .nv.info')
        fmt,attr,size=struct.unpack_from('<BBH',info,pos)
        pos+=4
        if fmt in (1,2,3):
            if fmt==3 and attr==0x19:
                require(declared in (None,size),'inconsistent parameter size')
                declared=size
            continue
        require(fmt==4 and pos+size<=len(info),'invalid .nv.info record')
        if attr==0x0a:  # EIATTR_PARAM_CBANK
            require(size==8 and base is None,'bad parameter bank')
            _,base,length=struct.unpack_from('<IHH',info,pos)
            require(declared in (None,length),'inconsistent bank length')
            declared=length
        elif attr==0x17:  # EIATTR_KPARAM_INFO
            require(size==12,'bad parameter description')
            _,idx,off,flags=struct.unpack_from('<IHHI',info,pos)
            width=flags>>18
            supported(width in (4,8) and not (flags & 0x20000),'only scalar CBANK parameters')
            require(idx<256 and idx not in params,'invalid parameter index')
            params[idx]=(off,width)
        pos+=size
    require(base is not None or not params, 'missing CBANK offset')
    result=[]
    end=0
    for i in range(len(params)):
        require(i in params,'missing parameter ordinal')
        off,width=params[i]
        supported(off==(end+width-1)//width*width, 'non-scalar parameter alignment')
        end=off+width
        result.append((base+off,width))
    require((declared or 0)==end,'unaccounted parameter bytes')
    return result


class Kernel:
    def __init__(self,sm,name,signature):
        self.sm,self.name,self.params=sm,name,signature
        self.code=[]
        self.defined=set()
        self.predicates=set()
        self.descriptors=set()
        self.ended=False
        self.maxreg=0

    def get(self,r):
        if r==255:
            return '0'
        supported(r in self.defined,f'undefined R{r}')
        return f'%r{r}'

    def dest(self,r):
        supported(0<=r<255, 'discard or invalid destination')
        self.maxreg=max(self.maxreg,r)
        self.defined.add(r)
        return f'%r{r}'

    def pair(self,r,tmp='%q0'):
        if r==255:
            return '0'
        supported(r%2==0 and r<=252,'expected aligned register pair')
        lo,hi=self.get(r),self.get(r+1)
        self.code.extend([f'cvt.u64.u32 {tmp}, {hi};',f'shl.b64 {tmp}, {tmp}, 32;',
                          f'cvt.u64.u32 %q3, {lo};', f'or.b64 {tmp}, {tmp}, %q3;'])
        return tmp

    def constant(self,value,wide=False):
        supported(value&63==0 and value<1<<22,'unsupported constant bank')
        off=value>>6
        if not wide and off in (0,4,8,12,16,20):
            return ('%ntid.' if off<12 else '%nctaid.')+'xyz'[(off//4)%3]
        for i,(base,w) in enumerate(self.params):
            size=8 if wide else 4
            if base<=off and off+size<=base+w and off%size==0:
                reg='%q0' if wide else '%s0'
                self.code.append(f'ld.param.u{size*8} {reg}, [arg{i}+{off-base}];')
                return reg
        raise NotImplementedError(f'constant offset {off:#x}')

    def emit(self,pc,lo,hi):
        op=lo&0xfff
        guard=(lo>>12)&15
        d,a,b,c=(lo>>16)&255,(lo>>24)&255,lo>>32,hi&255
        hi&=(1<<41)-1
        if self.ended:
            # The assembler pads a kernel with a trap loop and/or NOPs.
            supported((lo,hi) in ((0x7918,0),(0xfffffff000007947,0x383ffff),(0,0)), 'code after EXIT')
            return
        supported(guard==7 or (guard&7) in self.predicates,'undefined predicate')
        prefix='' if guard==7 else '@'+('!' if guard&8 else '')+f'%p{guard&7} '
        if op==0x94d and (lo>>16)==0 and hi==0x3800000:
            self.code.append(prefix+'exit;')
            self.ended=guard==7
            return
        supported(guard==7,'unsupported predication')
        if op==0x918 and (lo>>16)==0 and hi==0:
            return
        if op==0x919 and a==b==0:
            ids={0:'%laneid', **{33+i:'%tid.'+x for i,x in enumerate('xyz')},
                 **{37+i:'%ctaid.'+x for i,x in enumerate('xyz')}}
            supported(hi>>8 in ids and c==0,'special register')
            self.code.append(f'mov.u32 {self.dest(d)}, {ids[hi>>8]};')
            return
        if op==0xab9 and b==0x4600 and hi==0xa00 and a==0 and self.sm in (80,86):
            self.descriptors.add(d)  # ULDC.64 uniform global memory descriptor
            return
        if (lo,hi) in ((0xa0000017a02,0xf00),(0xa00ff017624,0x78e00ff)):
            # Ignore stack setup only when R1 is dead until overwritten.
            self.defined.discard(1)
            return
        if op in (0x202,0x802,0xa02) and hi==0xf00 and not a:
            v=self.get(b) if op==0x202 else self.constant(b) if op==0xa02 else str(b)
            self.code.append(f'mov.b32 {self.dest(d)}, {v};')
            return
        if op in (0x20c,0x80c,0xa0c) and d==0:
            pd=(hi>>17)&7
            cmp={1:'lt',2:'eq',3:'le',4:'gt',5:'ne',6:'ge'}.get((hi>>12)&7)
            supported(pd!=7 and cmp and hi&~0xe7200==0x3f00070,'ISETP modifiers')
            typ='s32' if hi&512 else 'u32'
            lhs=self.get(a)
            rhs=self.constant(b) if op==0xa0c else self.get(b) if op==0x20c else str(b)
            self.code.append(f'setp.{cmp}.{typ} %p{pd}, {lhs}, {rhs};')
            self.predicates.add(pd)
            return
        if op in (0x224,0x624,0x824,0xa24,0x225,0x625,0x825,0xa25):
            supported(hi&~0x2ff==0x78e0000,'IMAD modifiers')
            wide=bool(op&1)
            left=self.get(a)
            form=op>>8
            if form==6:
                right,add=self.get(c),self.constant(b,wide)
            else:
                right=self.get(b) if form==2 else self.constant(b) if form==10 else str(b)
                add=self.pair(c) if wide else self.get(c)
            if wide:
                supported(d%2==0 and d<=252,'unaligned wide destination')
                t='s32' if hi&512 else 'u32'
                self.code.extend([f'mad.wide.{t} %q1, {left}, {right}, {add};',
                                  f'cvt.u32.u64 {self.dest(d)}, %q1;',
                                  'shr.u64 %q1, %q1, 32;',
                                  f'cvt.u32.u64 {self.dest(d+1)}, %q1;'])
            else:
                self.code.append(f'mad.lo.u32 {self.dest(d)}, {left}, {right}, {add};')
            return
        if op in (0x221,0x220,0x223) and (hi==0 if op!=0x223 else hi==c):
            left,right=self.get(a),self.get(b)
            expr={0x221:'add',0x220:'mul',0x223:'fma'}[op]
            third=', '+self.get(c) if op==0x223 else ''
            self.code.append(f'{expr}.rn.f32 {self.dest(d)}, {left}, {right}{third};')
            return
        if op in (0x381,0x386,0x981,0x986):
            store=(op&15)==6
            ampere=op>=0x900
            supported(ampere==(self.sm in (80,86)), 'global memory encoding')
            if ampere:
                supported((c if store else b&255) in self.descriptors, 'global descriptor')
                mode=(0xc101900 if store else 0xc1e1900)
            else:
                supported((c if store else b&255)==0,'memory extension')
                mode=(0x10e900 if store else 0x1ee900)
            supported((not store or d==0) and (store or c==0),'memory operands')
            count={0:1,512:2,1024:4}.get((hi&~255)-mode)
            supported(count,'global load/store width or scope')
            r=b&255 if store else d
            supported(r%count==0 and r+count<=255,'memory register alignment')
            ptr=self.pair(a)
            offset=(b>>8) - (1<<24 if b>>31 else 0)
            addr=f'[{ptr}{offset:+d}]'
            regs=[(self.get if store else self.dest)(r+i) for i in range(count)]
            values=regs[0] if count==1 else '{'+','.join(regs)+'}'
            typ='u32' if count==1 else f'v{count}.u32'
            self.code.append(f'st.global.{typ} {addr}, {values};' if store else f'ld.global.{typ} {values}, {addr};')
            return
        raise NotImplementedError(f'opcode {op:#x} or unsupported modifiers')

    def translate(self,text):
        require(0<len(text)<=16*8192 and len(text)%16==0,'invalid SASS text size')
        for i,(lo,hi) in enumerate(struct.iter_unpack('<QQ',text)):
            try:
                self.emit(i*16,lo,hi)
            except NotImplementedError as exc:
                raise NotImplementedError(f'{self.name}+{16*i:#x}: {exc}') from exc
        supported(self.ended,'missing terminal EXIT')
        args=', '.join(f'.param .u{width*8} arg{i}' for i,(_,width) in enumerate(self.params))
        return (f'.visible .entry {self.name}({args}) {{\n'
                f'.reg .b32 %r<{self.maxreg+1}>; .reg .b32 %s<1>; .reg .b64 %q<4>; .reg .pred %p<7>;\n'
                +'\n'.join(self.code)+'\n}\n')


def to_ptx(data):
    sm,index=sections(data)
    parts=[f'.version 7.0\n.target sm_{sm}\n.address_size 64\n']
    length=0
    for section,text in index.items():
        if not section.startswith('.text.'):
            continue
        name=section[6:]
        supported(re.fullmatch(r'[a-zA-Z_$][a-zA-Z0-9_$]{0,511}',name),'kernel symbol')
        info=index.get('.nv.info.'+name)
        supported(info is not None, 'kernel metadata required')
        out=Kernel(sm,name,signature(info)).translate(text)
        length+=len(out)
        require(length<=2<<20 and len(parts)<=256, 'module too large')
        parts.append(out)
    require(len(parts)>1,'no .text kernels')
    return ''.join(parts),sm
