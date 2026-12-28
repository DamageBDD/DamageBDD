#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Lower a deliberately strict scalar PTX subset to checked native CPU code.

PTX names are symbol-table keys only. Generated C++ identifiers, calls,
operators and literals come from translator tables and normalized numbers.
"""
import math
from pathlib import Path
import re
import struct
import sys
import resource
import subprocess

class Reject(Exception):
    def __init__(self, msg, code=218):
        super().__init__(msg)
        self.code=code
def check(ok,msg="invalid operand"):
    if not ok: raise Reject(msg)
def unsupported(msg):
    raise Reject(msg,801)

IDENT=re.compile(r'[a-zA-Z_$%][a-zA-Z0-9_$]*')
TYPES={k+str(w):w for k in "usb" for w in [8,16,32,64]}
TYPES.update(f32=32,f64=64,pred=1)
def ctype(k):
    if k=='f32':return 'float'
    if k=='f64':return 'double'
    if k=='pred':return 'bool'
    return ('int' if k[0]=='s' else 'uint')+str(TYPES[k])+'_t'
def rawtype(k):
    return 'bool' if k=='pred' else f'uint{TYPES[k]}_t'
def read(raw,k):
    t=ctype(k)
    return f'real<{t}>({raw})' if k.startswith('f') else f'{t}({raw})'
def pack(value,k):
    return f'bits<{ctype(k)}>({value})' if k.startswith('f') else f'{rawtype(k)}({value})'
def num(s):
    check(len(s)<=32,'long immediate')
    if not re.fullmatch(r'[-+]?(?:0[xX][0-9a-fA-F]+|0[bB][01]+|0[0-7]*|[1-9][0-9]*)[Uu]?',s):
        raise Reject('invalid integer '+s[:40])
    t=s.rstrip('Uu')
    n=int(t,8 if re.fullmatch(r'[-+]?0[0-7]+',t) else 0)
    check(-(1<<63)<=n<(1<<64),'integer outside 64 bits')
    return n
def literal(v,k):
    if re.fullmatch(r'0[fF][a-fA-F0-9]{8}|0[dD][a-fA-F0-9]{16}',v):
        return int(v[2:],16)
    if k.startswith('f') and re.fullmatch(r'[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?[fF]?',v):
        return int.from_bytes(struct.pack('<f' if k=='f32' else '<d',float(v.rstrip('fF'))),'little')
    return num(v)&((1<<64)-1)
def align(n,a):
    return (n+a-1)//a*a
def arguments(s):
    if not s.strip():return []
    a=[];start=depth=0
    for i,c in enumerate(s):
        if c in '[{':depth+=1
        if c in ']}':depth-=1
        if c==',' and not depth:
            a.append(s[start:i].strip());start=i+1
        check(depth in (0,1),'invalid brackets')
    check(depth==0,'missing bracket')
    return a+[s[start:].strip()]
SPECIAL={'%'+r+'.'+i:src+i for r,src in [('ctaid','t.c'),('tid','t.t'),('ntid','t.g.b'),('nctaid','t.g.g')] for i in 'xyz'}
SPECIAL.update({'%laneid':'(t.linear%32)','%warpsize':'32','WARP_SZ':'32'})

class Entry:
    def __init__(self,params,external):
        self.params={};self.reg={};self.symbols={}
        self.shared=0;self.local=0;self.dynamic=1
        self.labels={};self.targets=set();self.bars=0;self.lines=[]
        self.maxshape=[1024,1024,64];self.required=[0,0,0]
        for name,al in external.items():
            self.dynamic=max(2,al,self.dynamic)
            self.symbols[name]=(1,'DYNAMIC')
        for p in arguments(params):
            m=re.fullmatch(r'\.param\s+\.(\w+)\s+(?:\.ptr\s+(?:\.global\s+)?(?:\.align\s+\d+\s+)?)?([%\w$]+)',p)
            if not m:unsupported('only scalar parameters are supported')
            k,name=m.groups()
            check(IDENT.fullmatch(name) and name not in self.params,'bad parameter')
            if k not in TYPES or k=='pred':unsupported('parameter .'+k)
            self.params[name]=(len(self.params),TYPES[k]//8)
        check(len(self.params)<=256,'too many parameters')
    def decl(self,line):
        if line.startswith('.reg '):
            m=re.fullmatch(r'\.reg\s+\.(\w+)\s+(.+)',line)
            check(m,'register declaration')
            k,names=m.groups()
            if k not in TYPES:unsupported('register .'+k)
            for name in arguments(names):
                m=re.fullmatch(r'([%\w$]+)(?:<(\d+)>)?',name)
                check(m and IDENT.fullmatch(m[1]),'invalid register')
                count=int(m[2]) if m[2] else 1
                check(1<=count<=1024-len(self.reg),'register limit')
                for i in range(count):
                    r=m[1]+(str(i) if m[2] else '')
                    check(r not in self.reg and r not in SPECIAL,'duplicate register')
                    self.reg[r]=(len(self.reg),k)
        elif line.startswith(('.shared ','.local ','.extern ')):
            m=re.fullmatch(r'(\.extern )?\.(shared|local) (?:\.align (\d+) )?\.(\w+) ([%\w$]+)(?:\[(\d*)\])?',line)
            if not m:unsupported('storage declaration')
            external,space,a,k,name,n=m.groups()
            check(name not in self.symbols and k in TYPES and k!='pred')
            size=TYPES[k]//8
            a=int(a or size)
            check(a in (1,2,4,8,16) and a>=size)
            if external:
                check(n=='' and space=='shared')
                self.dynamic=max(2,self.dynamic,a)
                self.symbols[name]=(1,'DYNAMIC')
            else:
                count=int(n) if n is not None else 1
                offset=align(getattr(self,space),a)
                check(count>0 and offset+count*size<=(49152 if space=='shared' else 4096),'storage limit')
                self.symbols[name]=(1 if space=='shared' else 2,str(offset))
                setattr(self,space,offset+count*size)
        elif re.fullmatch(r'\.pragma "(?:nounroll|unroll)"',line):pass
        else:unsupported('directive '+line.split()[0])
    def regcode(self,r,k=None,dest=False):
        if r not in self.reg: raise Reject('unknown register '+r[:64])
        i,kind=self.reg[r]
        if k:
            check(TYPES[k]<=TYPES[kind] and (k=='pred')==(kind=='pred'),'register type mismatch')
        return f'r[{i}]'
    def raw(self,v,k):
        if v in self.reg:return self.regcode(v,k)
        if v in SPECIAL:return SPECIAL[v]
        if v in self.symbols:return self.symbols[v][1]
        return f'{literal(v,k)}ULL'
    def value(self,v,k):
        return read(self.raw(v,k),k)
    def assign(self,d,k,v):
        dst=self.regcode(d,k,True)
        if k.startswith('s') and TYPES[self.reg[d][1]]>TYPES[k]:
            v=f'U({ctype(k)}({v}))'
        else:v=pack(v,k)
        return f'{dst}={v};'
    def addr(self,v,space):
        check(v.startswith('[') and v.endswith(']'),'expected address')
        m=re.fullmatch(r'([%\w$]+)(?:\s*([+-])\s*([\w]+))?',v[1:-1].strip())
        check(m,'address expression')
        b,sign,n=m.groups()
        off=(num(n) if n else 0)*(-1 if sign=='-' else 1)
        check(-(1<<31)<=off<1<<31,'address offset')
        if space==3:
            check(b in self.params,'undeclared parameter')
            return b,off
        if b in self.symbols:
            check(self.symbols[b][0]==space,'address space mismatch')
            base=self.symbols[b][1]
        else:
            check(b in self.reg and TYPES[self.reg[b][1]] in ((64,) if not space else (32,64)),'address register')
            base=self.regcode(b)
        return f'(U({base})+{off&((1<<64)-1)}ULL)'
    def memory(self,op,tokens,a):
        sp={'global':0,'shared':1,'local':2,'param':3}
        atomic=op in ('atom','red')
        if not tokens:unsupported(op)
        k=tokens.pop()
        if k not in TYPES or k=='pred':unsupported('memory type '+k)
        size=TYPES[k]//8
        flags=[x for x in tokens if x not in ('ca','cg','cs','lu','cv','wb','wt','volatile')]
        space=sp[flags.pop(0)] if flags and flags[0] in sp else 0
        n=1
        if flags and flags[0] in ('v2','v4'):n=int(flags.pop(0)[1])
        dst=op in ('ld','atom')
        if atomic:
            ops=['add','exch','and','or','xor','cas']
            if len(flags)!=1 or flags[0] not in ops or space not in (0,1) or n!=1 or size not in (4,8) or k.startswith('f'):
                unsupported('atomic form')
            code=ops.index(flags[0])
            check(len(a)==int(dst)+2+int(code==5),'atomic arguments')
            addr=self.addr(a[int(dst)],space)
            values=[self.value(x,k) for x in a[int(dst)+1:]]
            value=f't.atom<{rawtype(k)}>({addr},{space},{values[0]},{code},{values[1] if code==5 else 0})'
            res=self.assign(a[0],k,value) if dst else value+';'
            return res+' if(t.error)return -t.error;'
        if flags:unsupported('memory modifiers '+' '.join(flags))
        check(len(a)==2 and n*size<=16)
        operands=a[0 if dst else 1]
        if n>1:
            check(operands.startswith('{') and operands.endswith('}'))
            names=arguments(operands[1:-1])
        else:names=[operands]
        check(len(names)==n)
        address=self.addr(a[1 if dst else 0],space)
        if space==3:
            if not dst or n!=1:unsupported('parameter storage')
            p,off=address
            i,width=self.params[p]
            check(off>=0 and off+size<=width and off%size==0,'parameter offset')
            v=f'(t.g.args[{i}]>>{off*8})'
            return self.assign(names[0],k,read(v,k))
        res='{const U addr='+address+';'
        if n>1:res+=f'if(addr%{n*size})return -700;'
        for j,name in enumerate(names):
            arg=f'addr+{j*size},{space}'
            if dst:
                val=f't.load<{rawtype(k)}>({arg})'
                res+=self.assign(name,k,read(val,k))
            else:res+=f't.store<{rawtype(k)}>({arg},{self.raw(name,k)});'
            res+='if(t.error)return -t.error;'
        return res+'}'
    def instruction(self,line,pc):
        match=re.fullmatch(r'(?:@(!?)([%\w$]+) )?([\w.]+)(?: (.*))?',line)
        check(match,'invalid instruction')
        neg,pred,opcode,args=match.groups()
        a=arguments(args or '')
        op,*mods=opcode.split('.')
        prefix=('if('+neg+self.regcode(pred,'pred')+')') if pred else ''
        suffix=''
        if op in ('ret','exit') and mods in ([],['uni']) and not a:expr='return 0;'
        elif op=='bra' and mods in ([],['uni']):
            check(len(a)==1 and IDENT.fullmatch(a[0]),'branch target')
            if a[0] not in self.labels:raise Reject('unknown label '+a[0][:32])
            target=self.labels[a[0]]
            self.targets.add(target)
            expr=''
            if target<=pc:
                expr+='if(++s.fuel>1048576 || ((s.fuel&4095)==0 && now()>t.g.deadline))return -702;'
            expr+=f'goto L{target};'
        elif op=='bar' and mods==['sync'] and a==['0'] and not pred:
            self.bars+=1
            expr=f's.pc={self.bars};return {self.bars};'
            suffix=f'B{self.bars}:;'
        elif op in ['ld','st','atom','red']:expr=self.memory(op,mods,a)
        elif op=='nop' and not mods and not a:expr=';'
        elif op=='membar' and mods in (['cta'],['gl']) and not a:expr='__atomic_thread_fence(__ATOMIC_SEQ_CST);'
        else:expr=self.arith(op,mods,a)
        return (prefix+'{'+expr+'}' if prefix else expr)+suffix
    def arith(self,op,mods,a):
        if not mods or mods[-1] not in TYPES:unsupported('opcode '+op+'.'+'.'.join(mods))
        k=mods.pop();w=TYPES[k];fp=k[0]=='f'
        if not a:raise Reject('missing operand')
        dest=a[0]
        def vals(count):
            check(len(a)==count+1,op+' argument count')
            return [self.value(x,k) for x in a[1:]]
        def need(*forms):
            if '.'.join(mods) not in forms:unsupported(op+' modifiers '+'.'.join(mods))
        def put(x,t=k):
            return self.assign(dest,t,x)
        if op=='mov':
            need('');check(len(a)==2)
            if a[1].startswith('{') or dest.startswith('{'):unsupported('packed mov')
            return put(self.value(a[1],k))
        if op=='cvta':
            need('global','to.global')
            return put(vals(1)[0])
        if op=='cvt':
            check(len(a)==2 and mods and mods[-1] in TYPES,'cvt type')
            d=mods.pop()
            if 'pred' in (k,d):unsupported('pred conversion')
            x=vals(1)[0]
            if fp and d[0]!='f':
                need('rzi','rni','rmi','rpi')
                mode=['rzi','rni','rmi','rpi'].index(mods[0])
                return put(f'toint<{ctype(d)}>({x},{mode},t)',d)+' if(t.error)return -t.error;'
            if d[0]=='f':need('','rn')
            else:need('')
            return put(f'{ctype(d)}({x})',d)
        if op=='setp':
            if len(mods) not in (1,2):unsupported('setp form')
            cmp=mods[0]
            if '|' in dest:unsupported('dual predicate outputs')
            check(len(a)==2+len(mods))
            x,y=[self.value(v,k) for v in a[1:3]]
            ops={'eq':'==','ne':'!=','lt':'<','le':'<=','gt':'>','ge':'>=','lo':'<','ls':'<=','hi':'>','hs':'>='}
            unordered=fp and cmp.endswith('u')
            if unordered:cmp=cmp[:-1]
            if cmp in ops:
                value=f'({x}{ops[cmp]}{y})'
                if fp:
                    isnan=f'(std::isnan({x})||std::isnan({y}))'
                    value=f'({isnan}||{value})' if unordered else f'(!{isnan}&&{value})'
            elif fp and cmp in ('nan','num'):
                value=('!' if cmp=='num' else '')+f'(std::isnan({x})||std::isnan({y}))'
            else:unsupported('comparison '+cmp)
            if len(mods)>1:
                logic={'and':'&&','or':'||','xor':'!='}.get(mods[1])
                if not logic:unsupported('setp logic')
                rhs=('!' if a[3].startswith('!') else '')+self.value(a[3].lstrip('!'),'pred')
                value=f'(({value}){logic}({rhs}))'
            return put(value,'pred')
        if op=='selp':
            need('');check(len(a)==4)
            return put(f'({self.value(a[3],"pred")}?{self.value(a[1],k)}:{self.value(a[2],k)})')
        if fp:
            if op in ('fma','mad'):
                need('rn','')
                x,y,z=vals(3)
                return put(f'std::fma({x},{y},{z})')
            if op in ('add','sub','mul','div'):
                need('','rn')
                sign={'add':'+','sub':'-','mul':'*','div':'/'}[op]
                x,y=vals(2);return put(f'({x}{sign}{y})')
            if op in ('min','max'):
                need('')
                x,y=vals(2);return put(f'std::f{op}({x},{y})')
            if op in ('abs','neg','sqrt','rcp'):
                need('','rn')
                x=vals(1)[0]
                return put({'abs':f'std::fabs({x})','neg':f'-({x})','sqrt':f'std::sqrt({x})','rcp':f'{ctype(k)}(1)/{x}'}[op])
            unsupported('floating operation '+op)
        if k=='pred' and op not in ('and','or','xor','not'):unsupported('predicate '+op)
        if op in ('add','sub','and','or','xor'):
            need('')
            x,y=vals(2)
            symbol={'add':'+','sub':'-','and':'&','or':'|','xor':'^'}[op]
            return put(f'(U({x}){symbol}U({y}))')
        if op in ('neg','abs','not','cnot'):
            need('')
            x=vals(1)[0]
            return put({'neg':f'(0ULL-U({x}))','abs':f'({x}<0?0ULL-U({x}):U({x}))',
                        'not':('!' if k=='pred' else '~')+f'({x})','cnot':f'!({x})'}[op])
        if op in ('shl','shr'):
            need('');check(len(a)==3)
            x=self.value(a[1],k);y=self.value(a[2],'u32')
            if op=='shr' and k.startswith('s'):
                return put(f'({x}>>std::min<uint32_t>({y},{w-1}u))')
            sign='<<' if op=='shl' else '>>'
            return put(f'({y}>={w}?0ULL:(U({x}){sign}{y}))')
        if op in ('min','max'):
            need('');x,y=vals(2);return put(f'std::{op}({x},{y})')
        if op in ('mul','mad'):
            need('lo','hi','wide','')
            check(len(a)==(3 if op=='mul' else 4))
            x,y=[self.value(v,k) for v in a[1:3]]
            out=k
            if mods==['wide']:
                if w not in (16,32):unsupported('wide type')
                out=k[0]+str(w*2)
            if mods==['hi']:
                wide='__int128' if k[0]=='s' else 'unsigned __int128'
                value=f'U((static_cast<{wide}>({x})*static_cast<{wide}>({y}))>>{w})'
            else:value=f'(U({x})*U({y}))'
            if op=='mad':value+=f'+U({self.value(a[3],out)})'
            return put(value,out)
        if op in ('div','rem'):
            need('');x,y=vals(2)
            return put(f'quotient({x},{y},{int(op=="rem")},t)')+' if(t.error)return -t.error;'
        if op in ('popc','clz','brev') and w in (32,64):
            need('');x=vals(1)[0]
            if op=='brev':
                return put(f'reverse32({x})' if w==32 else f'((U(reverse32({x}))<<32)|reverse32({x}>>32))')
            builtin='popcount' if op=='popc' else 'clz'
            return put(f'({x}?__builtin_{builtin}{"ll" if w==64 else ""}({x}):{0 if op=="popc" else w})','u32')
        unsupported('operation '+op)
    def emit(self,index,attributes,body):
        for m in re.finditer(r'\.(maxntid|reqntid|minnctapersm|maxnreg)\s+([0-9 ,\t]+)',attributes):
            dims=[int(x.strip()) for x in m[2].split(',')]
            check(1<=len(dims)<=3 and all(0<x<=65535 for x in dims))
            if m[1]=='reqntid':self.required=dims+[1]*(3-len(dims))
            if m[1]=='maxntid':self.maxshape=dims+[1]*(3-len(dims))
        if re.sub(r'\.(maxntid|reqntid|minnctapersm|maxnreg)\s+[0-9 ,\t]+','',attributes).strip():unsupported('entry attributes')
        body=re.sub(r'(?m)^\s*\.loc\s+\d+\s+\d+\s+\d+[^\n]*','',body)
        statements=body.split(';')
        check(not statements[-1].strip(),'missing semicolon')
        for piece in statements[:-1]:
            line=' '.join(piece.split())
            while ':' in line:
                name,_,line=line.partition(':')
                name=name.strip();line=line.strip()
                check(IDENT.fullmatch(name) and name not in self.labels,'invalid label')
                self.labels[name]=len(self.lines)
            if not line:continue
            if line.startswith('.'):self.decl(line)
            else:self.lines.append(line)
        check(1<=len(self.lines)<=8192,'instruction limit')
        expr=[]
        for pc,line in enumerate(self.lines):
            try:expr.append(self.instruction(line,pc))
            except Reject as e:raise Reject(f'{e} near instruction {pc} ({line[:80]})',e.code)
        check(self.lines[-1] in ('ret','exit','ret.uni'),'entry must end with ret or exit')
        check(not self.targets or max(self.targets)<len(self.lines))
        cond=' || '.join(f'g->b{axis}>{limit}u'+(f'||g->b{axis}!={req}u' if req else '')
                        for axis,limit,req in zip('xyz',self.maxshape,self.required))
        n=len(self.reg);d=self.dynamic
        out=[f'extern "C" int run_{index}(const Grid *g,U bid){{',
             f'if({cond})return 1;',
             f'return block<{n},{self.local},{self.shared},{d},{int(bool(self.bars))}>(*g,bid,[](Thread &t,Lane<{n},{self.local}>&s)->int{{',
             f'auto &r=s.r; constexpr U DYNAMIC={align(self.shared,d)};']
        if self.bars:
            out.append('switch(s.pc){case 0:break;')
            out.extend(f'case {i}:goto B{i};' for i in range(1,self.bars+1))
            out.append('default:return -719;}')
        for i,stmt in enumerate(expr):
            if i in self.targets:out.append(f'L{i}:;')
            out.append(stmt)
        out.append('});}')
        return '\n'.join(out)

def translate(text):
    check(len(text)<=2*1024*1024)
    text=re.sub(r'//[^\n]*|/\*[\s\S]*?\*/',' ',text)
    text=re.sub(r'(?m)^\s*\.file\s+\d+\s+"[^"\n]*"[^\n]*','',text)
    head=re.match(r'\s*\.version\s+(\d+)\.(\d+)\s+\.target\s+sm_([0-9]+[a-z]?)\s+\.address_size\s+(\d+)\b',text)
    if not head:raise Reject('expected .version .target sm_N .address_size header')
    if head[4]!='64' or not 3<=int(head[1])<=9:unsupported('PTX version or address size')
    pos=head.end()
    ext={};entries={};out=['#include "runtime.hpp"','using namespace vm;']
    while pos<len(text):
        pos=re.compile(r'\s*').match(text,pos).end()
        if pos>=len(text):break
        external=re.compile(r'\.extern\s+\.shared\s+(?:\.align\s+(\d+)\s+)?\.b8\s+([%\w$]+)\[\]\s*;').match(text,pos)
        if external:
            size=int(external[1] or 1)
            check(size in (1,2,4,8,16))
            ext[external[2]]=size;pos=external.end();continue
        match=re.compile(r'(?:(?:\.visible|\.weak)\s+)?\.entry\s+([a-zA-Z_$][a-zA-Z0-9_$]*)\s*\(([^()]*)\)\s*([^{}]*)\{').match(text,pos)
        if not match:unsupported('expected .entry at '+text[pos:pos+60])
        name=match[1]
        check(name not in entries and len(entries)<256 and len(name)<=512,'duplicate or oversized entry')
        start=match.end();end=start;depth=1
        while end<len(text) and depth:
            c=text[end]
            depth+=int(c=='{')-int(c=='}')
            end+=1
        check(depth==0,'unterminated entry')
        entry=Entry(match[2],ext)
        out.append(entry.emit(len(entries),match[3],text[start:end-1]))
        entries[name]=[size for i,size in entry.params.values()]
        pos=end
    check(entries,'empty module')
    return entries,'\n'.join(out)+'\n'

def main():
    # This process has an isolated interpreter and a private working directory.
    resource.setrlimit(resource.RLIMIT_CPU,(40,45))
    resource.setrlimit(resource.RLIMIT_AS,(1536<<20,1536<<20))
    resource.setrlimit(resource.RLIMIT_FSIZE,(64<<20,64<<20))
    # -I omits the program directory. Only import sibling modules from
    # our installed source tree, never from the private JIT directory.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from module_image import lower_image
    entries,code=lower_image(Path('input.ptx').read_bytes(),translate,Reject)
    check(len(code)<=16<<20,'generated module too large')
    Path('module.cpp').write_text(code)
    inc=Path(__file__).resolve().parent
    run=subprocess.run(['/usr/bin/g++','-std=gnu++17','-O3','-fPIC','-shared','-fno-strict-aliasing',
                        '-march=native','-ffp-contract=off','-I',str(inc),'module.cpp','-o','module.so'],
                       env={'PATH':'/usr/bin:/bin','LC_ALL':'C','TMPDIR':str(Path.cwd())},
                       timeout=55,stderr=subprocess.PIPE)
    if run.returncode:
        print(run.stderr.decode(errors='replace')[:1800],file=sys.stderr)
        raise Reject('native compilation failed',218)
    with Path('entries').open('w') as f:
        for name,widths in entries.items():print(name,len(widths),*widths,file=f)
if __name__=='__main__':
    try:main()
    except Reject as e:
        print('ECAI PTX:',e,file=sys.stderr);sys.exit(e.code if e.code<256 else 81)
    except (ValueError,OverflowError,UnicodeError,struct.error) as e:
        print('ECAI PTX: invalid numeric or text encoding',str(e)[:120],file=sys.stderr);sys.exit(218)
