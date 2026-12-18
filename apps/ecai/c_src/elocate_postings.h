// SPDX-License-Identifier: Apache-2.0
// ELP1. Local, rebuildable, native-endian block index. Offsets are relative
// to payload, never pointers. A block never spans two registered roots.
#ifndef ELOCATE_POSTINGS_H
#define ELOCATE_POSTINGS_H
#include <zstd.h>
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

// Check accidental damage, including bad directory offsets and posting bytes.
// This is a checksum for a private cache, not an authentication primitive.
static uint64_t ep_sum(uint64_t h, const void *data, size_t size) {
    const unsigned char *p = data;
    while (size >= 8) {
        uint64_t x;
        memcpy(&x,p,8);
        h = (h^x)*0x9e3779b185ebca87ULL;
        p += 8; size -= 8;
    }
    while (size--) h = (h^*p++)*1099511628211ULL;
    return h;
}
static uint64_t ep_headsum(struct ep_header h) {
    h.check = 0;
    return ep_sum(0x19e413728aULL, &h, sizeof h);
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
    ZSTD_CCtx *ctx;
};

static void ep_free(struct ep_builder *b) {
    for (size_t i=0; i<b->slots; ++i) free(b->map[i].gaps.p);
    free(b->map); free(b->roots.p); free(b->blocks.p);
    free(b->payload.p); free(b->raw.p); ZSTD_freeCCtx(b->ctx);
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

static unsigned char ep_lower(unsigned char c) {
    return c >= 'A' && c <= 'Z' ? c+32 : c;
}
// Longer patterns can constrain a trigram by the preceding character
// class. This separates repeated digit sequences from word boundaries.
static uint32_t ep_class(unsigned char c) {
    return c>='0' && c<='9' ? 3 : c>='a' && c<='z' ? 4 : 5;
}
static inline uint32_t ep_key(const unsigned char *s, unsigned n) {
    uint32_t k=((uint32_t)ep_lower(s[0])<<8)|ep_lower(s[1]);
    if (n==2) return 0x1000000u|k;
    if (n==3) return 0x2000000u|(k<<8)|ep_lower(s[2]);
    return (ep_class(ep_lower(s[0]))<<24)|((k&255)<<16)|(ep_lower(s[2])<<8)|ep_lower(s[3]);
}

static bool ep_flush(struct ep_builder *b) {
    if (!b->fill) return true;
    if (!b->ctx && !(b->ctx=ZSTD_createCCtx())) return false;
    size_t cap=ZSTD_compressBound(b->raw.n);
    void *buf=malloc(cap);
    if (!buf) return false;
    size_t n=ZSTD_compressCCtx(b->ctx,buf,cap,b->raw.p,b->raw.n,3);
    struct ep_block block={(uint32_t)b->payload.n,(uint32_t)n,(uint32_t)b->raw.n,b->current};
    bool ok=!ZSTD_isError(n) && ep_push(&b->payload,buf,n) &&
            ep_push(&b->blocks,&block,sizeof block);
    free(buf);
    b->fill=0; b->raw.n=0; ++b->h.nb;
    return ok;
}

static bool ep_root_add(struct ep_builder *b, const char *path, uint64_t dev,
                        uint64_t ino, bool hash) {
    size_t n=strlen(path);
    if (!n || n>=PATH_MAX || *path!='/' || b->h.nr>=65536) return false;
    struct ep_root r={dev,ino,(uint32_t)b->payload.n,(uint32_t)n,0,hash};
    ++b->h.nr;
    return ep_push(&b->roots,&r,sizeof r) && ep_push(&b->payload,path,n+1);
}

static bool ep_add(void *v,const char *path,unsigned kind,uint32_t rid) {
    struct ep_builder *b=v;
    if (rid>=b->h.nr || b->h.total==UINT32_MAX) return false;
    if (b->fill && (b->fill==EP_SPAN || b->current!=rid) && !ep_flush(b)) return false;
    b->current=rid;
    struct ep_root *r=((struct ep_root*)b->roots.p)+rid;
    size_t n=strlen(path), prefix=0;
    if (n>=PATH_MAX || n<=r->len || (kind!=1 && kind!=2)) return false;
    if (b->fill) {
        while (path[prefix] && path[prefix]==b->prev[prefix]) ++prefix;
    }
    // The first path in each block indexes every byte. Shared prefixes in
    // subsequent paths already contributed their grams to the same block.
    const unsigned char *s=(const unsigned char*)path;
    for (size_t end=prefix; end<n; ++end) {
        if (s[end]>=128) b->h.flags |= 1;
        if (end>=1 && !ep_post(b,ep_key(s+end-1,2))) return false;
        if (end>=2 && !ep_post(b,ep_key(s+end-2,3))) return false;
        if (end>=3 && !ep_post(b,ep_key(s+end-3,4))) return false;
    }
    memcpy(b->prev,path,n+1);
    unsigned char type=kind;
    if (!ep_push(&b->raw,&type,1) || !ep_push(&b->raw,path+r->len,n-r->len+1)) return false;
    ++b->fill; ++b->h.total; ++r->count;
    return true;
}

static int ep_term_cmp(const void *left,const void *right) {
    const struct ep_term *a=left,*b=right;
    return (a->key>b->key)-(a->key<b->key);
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

static bool ep_dictionary(struct ep_builder *b,struct ep_bytes *terms) {
    size_t width=(b->h.nb+7u)/8u;
    unsigned char *bits=malloc(width+1);
    if (!bits) return false;
    bool ok=false;
    for (size_t i=0;i<b->slots;++i) {
        struct ep_list *e=&b->map[i];
        if (!e->key) continue;
        struct ep_term t={e->key,b->payload.n,0,e->count};
        if (e->count!=b->h.nb) {
            if (e->gaps.n<width) {
                t.bytes=e->gaps.n;
                if (!ep_push(&b->payload,e->gaps.p,t.bytes)) goto done;
            } else {
                memset(bits,0,width);
                if (!ep_unroll(e->gaps.p,e->gaps.n,b->h.nb,bits)) goto done;
                t.bytes=width;
                if (!ep_push(&b->payload,bits,width)) goto done;
            }
        }
        if (!ep_push(terms,&t,sizeof t)) goto done;
        ++b->h.nt;
    }
    if (b->h.nt) qsort(terms->p,b->h.nt,sizeof(struct ep_term),ep_term_cmp);
    ok=true;
done:
    free(bits);
    return ok;
}

static bool ep_write(struct ep_builder *b,const char *state) {
    struct ep_bytes terms={0};
    bool ok=false;
    if (!ep_flush(b) || !ep_dictionary(b,&terms)) goto done;
    struct ep_bytes parts[]={b->roots,b->blocks,terms,b->payload};
    uint64_t len=sizeof b->h;
    for (size_t i=0;i<4;++i) len+=parts[i].n;
    if (len>UINT32_MAX) goto done;
    b->h.magic=EP_MAGIC; b->h.length=len; b->h.when=time(NULL);
    b->h.check=ep_headsum(b->h);
    for (size_t i=0;i<4;++i) b->h.check=ep_sum(b->h.check,parts[i].p,parts[i].n);
    char temp[PATH_MAX],final[PATH_MAX];
    if (snprintf(temp,sizeof temp,"%s/.elp-XXXXXX",state)>=(int)sizeof temp ||
        snprintf(final,sizeof final,"%s/paths.elp",state)>=(int)sizeof final) goto done;
    int fd=mkstemp(temp);
    if (fd<0) goto done;
    FILE *f=fdopen(fd,"wb");
    if (f) {
        ok=fwrite(&b->h,1,sizeof b->h,f)==sizeof b->h;
        for (size_t i=0;ok && i<4;++i)
            if (parts[i].n) ok=fwrite(parts[i].p,1,parts[i].n,f)==parts[i].n;
        if (ok) ok=!fflush(f) && !fsync(fd);
        if (fclose(f)) ok=false;
    } else close(fd);
    if (ok) ok=!rename(temp,final);
    if (!ok) unlink(temp);
done:
    free(terms.p);
    return ok;
}

struct ep_view {
    size_t length, size;
    const struct ep_header *h;
    const struct ep_root *r;
    const struct ep_block *b;
    const struct ep_term *t;
    const unsigned char *data;
};

static void ep_close(struct ep_view *v) {
    if (v->h) munmap((void*)v->h,v->length);
    *v=(struct ep_view){0};
}

static const char *ep_path(const struct ep_view *v,uint32_t i) {
    if (i>=v->h->nr) return NULL;
    const struct ep_root *r=v->r+i;
    if (r->offset>=v->size || !r->len || r->len>=PATH_MAX ||
        r->len>=v->size-r->offset) return NULL;
    const char *s=(const char*)v->data+r->offset;
    return *s=='/' && strnlen(s,r->len+1)==r->len ? s : NULL;
}

static bool ep_read(const char *state,struct ep_view *v) {
    char name[PATH_MAX];
    if (snprintf(name,sizeof name,"%s/paths.elp",state)>=(int)sizeof name) return false;
    int fd=open(name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK);
    if (fd<0) return false;
    struct stat st;
    if (fstat(fd,&st) || !S_ISREG(st.st_mode) || !private_path(&st) || st.st_nlink!=1 ||
        st.st_size<(off_t)sizeof(struct ep_header) || st.st_size>UINT32_MAX) {
        close(fd);return false;
    }
    const struct ep_header *h=mmap(NULL,st.st_size,PROT_READ,MAP_PRIVATE,fd,0);
    close(fd);
    if (h==MAP_FAILED) return false;
    v->length=st.st_size; v->h=h;
    uint64_t rn=(uint64_t)h->nr*sizeof(*v->r), bn=(uint64_t)h->nb*sizeof(*v->b),
             tn=(uint64_t)h->nt*sizeof(*v->t);
    if (h->magic!=EP_MAGIC || h->length!=v->length || h->nr>65536 ||
        h->nb>h->total || sizeof *h+rn+bn+tn>v->length) goto bad;
    v->r=(const struct ep_root*)(h+1);
    v->b=(const struct ep_block*)(v->r+h->nr);
    v->t=(const struct ep_term*)(v->b+h->nb);
    v->data=(const unsigned char*)(v->t+h->nt);
    v->size=v->length-sizeof *h-rn-bn-tn;
    uint64_t sum=ep_headsum(*h);
    sum=ep_sum(sum,v->r,rn);
    sum=ep_sum(sum,v->b,bn);
    sum=ep_sum(sum,v->t,tn);
    if (ep_sum(sum,v->data,v->size)!=h->check) goto bad;
    for (uint32_t i=0;i<h->nr;++i) if (!ep_path(v,i)) goto bad;
    return true;
bad:
    ep_close(v);return false;
}

static const struct ep_term *ep_find(const struct ep_view *v,uint32_t key) {
    uint32_t lo=0,hi=v->h->nt;
    while (lo<hi) {
        uint32_t m=lo+(hi-lo)/2;
        if (v->t[m].key<key) lo=m+1;
        else hi=m;
    }
    return lo<v->h->nt && v->t[lo].key==key ? v->t+lo : NULL;
}

// Intersect compressed posting lists. Missing grams prove absence. The final
// whole-path test removes all false positives including cross-name collisions.
static bool ep_candidates(const struct ep_view *v,const struct query *q,unsigned char *out) {
    const unsigned char *s=(const unsigned char*)q->term;
    size_t n=strlen(q->term),width=((size_t)v->h->nb+7)/8;
    memset(out,0xff,width);
    if (n<2 || (q->folded && ((v->h->flags&1)||!ascii_only(q->term,false)))) return true;
    unsigned span=n>=4 ? 4 : (unsigned)n;
    unsigned char *tmp=malloc(width+1);
    if (!tmp) return false;
    bool ok=true;
    // Limit planning work on long inputs. Checking fewer grams is safe.
    for (size_t i=0;i+span<=n && i<128;++i) {
        const struct ep_term *t=ep_find(v,ep_key(s+i,span));
        if (!t) { memset(out,0,width); break; }
        if (!t->bytes && t->count==v->h->nb) continue;
        if (t->offset>v->size || t->bytes>v->size-t->offset || t->bytes>width) {
            ok=false; break;
        }
        const unsigned char *bits=v->data+t->offset;
        if (t->bytes!=width) {
            memset(tmp,0,width);
            if (!ep_unroll(bits,t->bytes,v->h->nb,tmp)) { ok=false; break; }
            bits=tmp;
        }
        for (size_t j=0;j<width;++j) out[j]&=bits[j];
    }
    free(tmp);
    return ok;
}

typedef int (*ep_hit)(void *,const char *,unsigned,uint32_t);

#ifdef __SSE2__
#include <emmintrin.h>
#endif

// Find a literal within a decompressed block. Compare the first and last
// byte of 16 possible starts together, then verify every surviving match.
// No read may extend into a padding byte or into the next block.
static const char *ep_literal(const char *p,const char *end,const char *term,size_t n) {
#ifdef __SSE2__
    const __m128i first=_mm_set1_epi8(term[0]),last=_mm_set1_epi8(term[n-1]);
    while ((size_t)(end-p)>=n+15) {
        __m128i a=_mm_loadu_si128((const __m128i *)p);
        __m128i b=_mm_loadu_si128((const __m128i *)(p+n-1));
        unsigned mask=_mm_movemask_epi8(_mm_and_si128(_mm_cmpeq_epi8(a,first),_mm_cmpeq_epi8(b,last)));
        while (mask) {
            const char *hit=p+__builtin_ctz(mask);
            if (!memcmp(hit,term,n)) return hit;
            mask&=mask-1;
        }
        p+=16;
    }
#endif
    return memmem(p,end-p,term,n);
}

static int ep_range(const struct ep_view *v,const struct query *q,ep_hit visit,void *ctx,
                    const unsigned char *bits,uint32_t start,uint32_t stop) {
    char *raw=malloc(EP_MAX_RAW);
    ZSTD_DCtx *dc=ZSTD_createDCtx();
    int rc=2;
    if (!raw || !dc) goto done;
    size_t n=strlen(q->term);
    bool literal=!q->folded && n>=2 && n<=128 && !strchr(q->term,'/') &&
                 (unsigned char)q->term[0]>2;
    for (uint32_t i=start;i<stop;++i) {
        if (!(bits[i>>3] & (1u<<(i&7)))) continue;
        const struct ep_block *b=&v->b[i];
        const char *root=ep_path(v,b->root);
        if (!root || !b->raw || b->raw>EP_MAX_RAW ||
            b->offset>v->size || b->bytes>v->size-b->offset ||
            ZSTD_decompressDCtx(dc,raw,b->raw,v->data+b->offset,b->bytes)!=b->raw) goto done;
        char path[PATH_MAX];
        size_t len=v->r[b->root].len;
        memcpy(path,root,len);
        const char *p=raw,*end=raw+b->raw;
        // A slash-free literal cannot straddle the root/suffix boundary.
        // Each record is NUL terminated, so it cannot span records either.
        bool all=literal && strstr(root,q->term);
        unsigned hits=0;
        while (p<end) {
            bool skip=literal && !all && hits<8;
            if (skip) {
                const char *hit=ep_literal(p,end,q->term,n);
                if (!hit) break;
                const char *before=memrchr(p,0,hit-p);
                if (before) p=before+1;
            }
            unsigned kind=(unsigned char)*p++;
            const char *z=memchr(p,0,end-p);
            if (!z || p==z || (kind!=1 && kind!=2) || (size_t)(z-p)>=sizeof path-len ||
                (len>1 && *p!='/')) goto done;
            if (literal && !skip && !all && !strstr(p,q->term)) { p=z+1; continue; }
            memcpy(path+len,p,(size_t)(z-p)+1);
            if (literal || text_match(path,q->term,q->folded)) {
                ++hits;
                int ret=visit(ctx,path,kind,b->root);
                if (ret) { rc=ret==1 ? 0 : 2; goto done; }
            }
            p=z+1;
        }
    }
    rc=0;
done:
    ZSTD_freeDCtx(dc); free(raw);
    return rc;
}
#endif
