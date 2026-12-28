# SPDX-License-Identifier: Apache-2.0
"""Generate small test ELF containers with independent encoded SASS fixtures.
These fixtures only exercise the CPU lifter. They are not hardware programs.
"""
import struct
from pathlib import Path

def elf(name,sm,text,widths):
    labels=b'\0.shstrtab\0'
    label1=len(labels)
    labels+=b'.text.'+name+b'\0'
    label2=len(labels)
    labels+=b'.nv.info.'+name+b'\0'
    off=0
    params=b''
    for i,w in enumerate(widths):
        off=(off+w-1)//w*w
        params=struct.pack('<BBHIHHI',4,23,12,0,i,off,(w<<18)|0x1f000)+params
        off+=w
    info=struct.pack('<BBHIHHBBH',4,10,8,0,0x160,off,3,25,off)+params
    data=bytearray(64)
    sh=bytearray(64)
    for code,kind,align,flags,content in [(1,3,1,0,labels),(label1,1,128,6,text),(label2,0x70000000,4,0,info)]:
        data+=bytes(-len(data)%align)
        sh+=struct.pack('<IIQQQQIIQQ',code,kind,flags,0,len(data),len(content),0,0,align,0)
        data+=content
    data+=bytes(-len(data)%8)
    struct.pack_into('<16sHHIQQQIHHHHHH',data,0,b'\x7fELF\x02\x01\x01\x33\x07',2,190,1,
                     0,0,len(data),sm|(sm<<16),64,0,0,64,4,1)
    return bytes(data+sh)


def vector(name=b'apply',sm=75,multiply=False):
    # Each instruction is constructed from opcode, register and operand fields.
    # The three pointers are deliberately out of order relative to the operands.
    text=bytearray()
    def ins(op,d=0,a=0,b=0,h=0,pred=7):
        lo=op|(pred<<12)|(d<<16)|(a<<24)|(b<<32)
        text.extend(struct.pack('<QQ',lo, h|0x000fc00000000000))
    ins(0x919,4,h=33<<8)                   # tid.x
    ins(0x919,5,h=37<<8)                   # ctaid.x
    ins(0xa24,6,5,0,0x78e0204)             # index
    ins(0xa0c,0,6,0x178<<6,0x3f06270)     # compare to length
    ins(0x94d,h=0x3800000,pred=0)
    ins(0x802,7,b=4,h=0xf00)
    if sm!=75:
        ins(0xab9,4,b=0x118<<6,h=0xa00)
    for r,offset in [(8,0x168),(10,0x170),(12,0x160)]:
        ins(0x625,r,6,offset<<6,0x78e0207)
    for d,r in [(16,8),(18,10)]:
        if sm==75: ins(0x381,d,r,0,0x1ee900)
        else: ins(0x981,d,r,4,0xc1e1900)
    ins(0x220 if multiply else 0x221,19,16,18)
    if sm==75: ins(0x386,0,12,19,0x10e900)
    else: ins(0x986,0,12,19,0xc101904)
    ins(0x94d,h=0x3800000)
    ins(0x918)
    return elf(name,sm,text,[8,8,8,4])


if __name__=='__main__':
    import sys
    Path(sys.argv[1]).write_bytes(vector())
