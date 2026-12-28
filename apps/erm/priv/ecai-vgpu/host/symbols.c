// SPDX-License-Identifier: Apache-2.0
// Dense entry IDs are indexed with the real ECAI Locate postings codec.
// Exact name comparisons are still required after retrieving candidates.
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <limits.h>
#include <string.h>
#include "vendor/elocate_postings.h"
static uint32_t symbol_key(const char *p) {
    uint32_t k=2166136261u;
    while(*p)k=(k^(unsigned char)*p++)*16777619u;
    return k?k:1;
}
void *entry_new(void){return calloc(1,sizeof(struct ep_builder));}
void entry_free(void *idx){if(idx){ep_free(idx);free(idx);}}
int entry_add(void *idx,const char *name,uint32_t id){
    struct ep_builder *b=idx;
    b->h.nb=id;
    return ep_post(b,symbol_key(name));
}
int entry_find(void *idx,const char *name,uint32_t count,unsigned char *set){
    struct ep_builder *b=idx;
    if(!b->slots)return 0;
    struct ep_list *e=ep_slot(b->map,b->slots,symbol_key(name));
    return e->count&&ep_unroll(e->gaps.p,e->gaps.n,count,set);
}
