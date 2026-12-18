// SPDX-License-Identifier: Apache-2.0
// An ordered parallel scan for large literal result sets. Each worker owns
// its decoder, directory descriptors and bounded buffer. Only the main
// thread touches SQLite or stdout. Candidate bits and the mmap are immutable.
#ifndef ELOCATE_PARALLEL_H
#define ELOCATE_PARALLEL_H
#include <pthread.h>

enum { EP_THREADS=4, EP_BATCH_BYTES=2*1024*1024 };

struct ep_job {
    const struct ep_view *v;
    const struct query *q;
    const unsigned char *bits;
    uint32_t start,stop;
    int rc,count;
    struct ep_bytes names;
};

static void *ep_worker(void *arg) {
    struct ep_job *j=arg;
    struct results r={.v=j->v,.q=j->q,.batch=&j->names,.root=UINT32_MAX,.rootfd=-1,.parentfd=-1};
    j->rc=ep_range(j->v,j->q,index_hit,&r,j->bits,j->start,j->stop);
    j->count=r.count;
    reset_parent(&r);
    if (r.rootfd>=0) close(r.rootfd);
    return NULL;
}

static bool ep_output(struct results *r,struct ep_job *j) {
    int remaining=r->q->limit-r->count;
    if (!remaining || !j->count) return true;
    const char *p=(const char *)j->names.p;
    if (r->q->nul && j->count<=remaining) {
        r->count+=j->count;
        return fwrite_unlocked(p,1,j->names.n,stdout)==j->names.n;
    }
    for (int i=0;i<j->count && i<remaining;i++) {
        size_t n=strlen(p)+1;
        if (r->q->nul) {
            if (fwrite_unlocked(p,1,n,stdout)!=n) return false;
        } else {
            if (ascii_only(p,true)) fputs_unlocked(p,stdout);
            else ct_display(stdout,p);
            putchar_unlocked('\n');
        }
        ++r->count;
        p+=n;
    }
    return !ferror(stdout);
}

static int ep_parallel(struct results *r,const unsigned char *bits,unsigned candidates) {
    const struct ep_view *v=r->v;
    uint32_t at=0;
    while (at<v->h->nb && candidates && r->count<r->q->limit) {
        unsigned target=(candidates+EP_THREADS-1)/EP_THREADS;
        struct ep_job jobs[EP_THREADS];
        pthread_t threads[EP_THREADS];
        bool spawned[EP_THREADS];
        unsigned n=0;
        while (n<EP_THREADS && candidates && at<v->h->nb) {
            struct ep_job *j=&jobs[n];
            *j=(struct ep_job){.v=v,.q=r->q,.bits=bits,.start=at};
            uint64_t bytes=0;
            unsigned picked=0;
            while (at<v->h->nb && picked<target && bytes<EP_BATCH_BYTES) {
                uint32_t i=at++;
                if (!(bits[i>>3] & (1u<<(i&7)))) continue;
                const struct ep_block *b=&v->b[i];
                if (b->root>=v->h->nr || b->raw>EP_MAX_RAW) return 2;
                bytes+=b->raw+(uint64_t)EP_SPAN*v->r[b->root].len;
                ++picked;
            }
            candidates-=picked;
            j->stop=at;
            ++n;
        }
        // If a thread cannot be started, run its slice synchronously.
        for (unsigned i=0;i<n;i++) {
            spawned[i]=n>1 && !pthread_create(&threads[i],NULL,ep_worker,&jobs[i]);
            if (!spawned[i]) ep_worker(&jobs[i]);
        }
        int rc=0;
        for (unsigned i=0;i<n;i++) {
            if (spawned[i]) pthread_join(threads[i],NULL);
            if (!rc && (jobs[i].rc || !ep_output(r,&jobs[i]))) rc=2;
            free(jobs[i].names.p);
        }
        if (rc) return rc;
    }
    return 0;
}

static int ep_visit(struct results *r) {
    const struct query *q=r->q;
    const struct ep_view *v=r->v;
    size_t width=((size_t)v->h->nb+7)/8;
    unsigned char *bits=malloc(width+1);
    int rc=2;
    if (bits && ep_candidates(v,q,bits)) {
        unsigned candidates=0;
        if (!q->json && !q->include_offline && !q->folded && q->limit>EP_SPAN && v->h->nb>=192) {
            if (v->h->nb%8) bits[width-1]&=(1u<<(v->h->nb%8))-1;
            for (size_t i=0;i<width;i++) candidates+=__builtin_popcount(bits[i]);
        }
        if (candidates>=192 && sysconf(_SC_NPROCESSORS_ONLN)>1)
            rc=ep_parallel(r,bits,candidates);
        else
            rc=ep_range(v,q,index_hit,r,bits,0,v->h->nb);
    }
    free(bits);
    return rc;
}
#endif
