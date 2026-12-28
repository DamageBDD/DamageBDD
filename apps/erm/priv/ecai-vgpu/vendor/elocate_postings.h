// SPDX-License-Identifier: Apache-2.0
// Modified for Rift Foundry. Excerpt from apps/ecai/c_src/elocate_postings.h.
// Retains posting construction and decompression. Omits checksums, file
// scanning, serialization and Zstd storage. ep_free omits the unused codec.
// ELP1. Local, rebuildable, native-endian block index. Offsets are relative
// to payload, never pointers. A block never spans two registered roots.
#ifndef ELOCATE_POSTINGS_H
#define ELOCATE_POSTINGS_H

#include <sys/mman.h>
#include <sys/random.h>
#include <time.h>

#define EP_SPAN 128
#define EP_MAX_RAW (EP_SPAN * (PATH_MAX + 2))
#define EP_MAGIC 0x31504c45u
struct ep_header {
    uint32_t magic, length, nr, nb, nt, total, flags, reserved;
    uint64_t when, check;
    unsigned char token[16];  // zero only for a standalone paths-only index
};
struct ep_root { uint64_t dev, ino; uint32_t offset, len, count, hash; };
struct ep_block { uint32_t offset, bytes, raw, root; };
struct ep_term { uint32_t key, offset, bytes, count; };
struct ep_bytes { unsigned char *p; size_t n, cap; };

static bool ep_push(struct ep_bytes *v, const void *p, size_t n) {
    if (n > UINT32_MAX - v->n) return false;
    if (v->n+n > v->cap) {
        size_t cap = (v->n+n) * 2 + 64;
        void *m = realloc(v->p, cap);
        if (!m) return false;
        v->p = m;
        v->cap = cap;
    }
    if (n) memcpy(v->p+v->n,p,n);
    v->n += n;
    return true;
}

struct ep_list {
    uint32_t key, count, last;
    struct ep_bytes gaps;
};
struct ep_builder {
    struct ep_header h;
    struct ep_bytes roots, blocks, payload, raw;
    struct ep_list *map;
    size_t slots, used;
    uint32_t current, fill;
    char prev[PATH_MAX];

};

static void ep_free(struct ep_builder *b) {
    for (size_t i=0; i<b->slots; ++i) free(b->map[i].gaps.p);
    free(b->map); free(b->roots.p); free(b->blocks.p);
    free(b->payload.p); free(b->raw.p);
}

static struct ep_list *ep_slot(struct ep_list *map, size_t slots, uint32_t key) {
    size_t i = ((key ^ (key >> 12))*0x9e3779b1u) & (slots-1);
    while (map[i].key && map[i].key != key) i = (i+1)&(slots-1);
    return map+i;
}
static bool ep_post(struct ep_builder *b, uint32_t key) {
    if (b->used*10 >= b->slots*7) {
        size_t n = b->slots ? 2*b->slots : 2048;
        struct ep_list *newmap = calloc(n,sizeof *newmap);
        if (!newmap) return false;
        for (size_t i=0; i<b->slots; ++i) {
            struct ep_list *e=b->map+i;
            if (e->key) *ep_slot(newmap,n,e->key)=*e;
        }
        free(b->map);
        b->slots=n; b->map=newmap;
    }
    struct ep_list *e = ep_slot(b->map,b->slots,key);
    uint32_t id = b->h.nb+1;
    if (e->last == id) return true;
    if (!e->key) { e->key=key; ++b->used; }
    uint32_t gap = id-e->last;
    unsigned char enc[5];
    size_t i=0;
    do {
        enc[i++] = (gap & 127) | (gap >= 128 ? 128 : 0);
        gap >>= 7;
    } while (gap);
    e->last=id; ++e->count;
    return ep_push(&e->gaps,enc,i);
}

static bool ep_varint(const unsigned char **at,const unsigned char *end,uint32_t *out) {
    uint32_t n=0;
    for (unsigned shift=0;shift<=28 && *at<end;shift+=7) {
        unsigned x=*(*at)++;
        if (shift==28 && x>15) return false;
        n|=(x&127)<<shift;
        if (!(x&128)) { *out=n; return n!=0; }
    }
    return false;
}
static bool ep_unroll(const unsigned char *p,size_t len,uint32_t nb,unsigned char *bits) {
    const unsigned char *end=p+len;
    uint32_t id=0;
    while (p<end) {
        uint32_t gap;
        if (!ep_varint(&p,end,&gap) || gap>nb-id) return false;
        id+=gap;
        bits[(id-1)>>3]|=(1u<<((id-1)&7));
    }
    return true;
}


#endif
