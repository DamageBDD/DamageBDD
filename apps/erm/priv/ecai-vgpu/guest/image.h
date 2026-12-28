// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <elf.h>
// In-memory CUDA entry points take the beginning of a complete image, with
// no byte count. As with other driver pointer arguments the caller must own
// and supply valid, readable storage for its entire declared extent.
static uint32_t magic32(const void *p) {
    uint32_t v; memcpy(&v,p,sizeof v); return v;
}
#define FAT_MAGIC UINT32_C(0xba55ed50)
#define WRAPPER_MAGIC UINT32_C(0x466243b1)
#define ELF_MAGIC UINT32_C(0x464c457f)
static int image_size(const unsigned char *s,size_t *out) {
    if(magic32(s)==FAT_MAGIC){
        uint16_t version,head; uint64_t n;
        memcpy(&version,s+4,2);memcpy(&head,s+6,2);memcpy(&n,s+8,8);
        if(version!=1||head<16||!n||n>(uint64_t)MAX_TEXT-head)return BAD_MODULE;
        *out=head+n;return OK;
    }
    if(magic32(s)==ELF_MAGIC){
        if(s[EI_CLASS]!=ELFCLASS64||s[EI_DATA]!=ELFDATA2LSB)return BAD_MODULE;
        Elf64_Ehdr e;memcpy(&e,s,sizeof e);
        size_t bytes=(size_t)e.e_shnum*sizeof(Elf64_Shdr);
        if(e.e_machine!=EM_CUDA||e.e_ehsize!=sizeof e||!e.e_shnum||
           e.e_shentsize!=sizeof(Elf64_Shdr)||e.e_shoff<sizeof e||
           e.e_shnum>4096||e.e_shoff>MAX_TEXT-bytes)return BAD_MODULE;
        size_t end=e.e_shoff+bytes;
        for(unsigned i=0;i<e.e_shnum;i++){
            Elf64_Shdr h;
            memcpy(&h,s+e.e_shoff+i*sizeof h,sizeof h);
            if(h.sh_type==SHT_NOBITS||!h.sh_size)continue;
            if(h.sh_offset>MAX_TEXT||h.sh_size>MAX_TEXT-h.sh_offset)return BAD_MODULE;
            if(end<h.sh_offset+h.sh_size)end=h.sh_offset+h.sh_size;
        }
        if(e.e_phnum){
            size_t n=(size_t)e.e_phnum*sizeof(Elf64_Phdr);
            if(e.e_phentsize!=sizeof(Elf64_Phdr)||e.e_phoff>MAX_TEXT-n)return BAD_MODULE;
            if(end<e.e_phoff+n)end=e.e_phoff+n;
        }
        *out=end;return OK;
    }
    return BAD_MODULE;
}
