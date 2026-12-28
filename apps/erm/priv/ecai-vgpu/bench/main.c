#define _GNU_SOURCE
// SPDX-License-Identifier: Apache-2.0
// Linux x86-64 CUDA Driver API client. No backend-specific symbols or paths.
#include <dlfcn.h>
#include <inttypes.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "fixture.h"

_Static_assert(sizeof(float) == 4, "32-bit float required");

typedef int CUdevice;
typedef uint64_t CUdeviceptr;
typedef struct CUctx_st *CUcontext;
typedef struct CUmod_st *CUmodule;
typedef struct CUfunc_st *CUfunction;
typedef struct CUstream_st *CUstream;

#define CUDA_SYMBOLS(X) \
    X(cuInit, unsigned) \
    X(cuDeviceGetCount, int *) \
    X(cuDeviceGet, CUdevice *, int) \
    X(cuDeviceGetName, char *, int, CUdevice) \
    X(cuCtxCreate_v2, CUcontext *, unsigned, CUdevice) \
    X(cuCtxDestroy_v2, CUcontext) \
    X(cuModuleLoadData, CUmodule *, const void *) \
    X(cuModuleGetFunction, CUfunction *, CUmodule, const char *) \
    X(cuMemAlloc_v2, CUdeviceptr *, size_t) \
    X(cuMemcpyHtoD_v2, CUdeviceptr, const void *, size_t) \
    X(cuLaunchKernel, CUfunction, unsigned, unsigned, unsigned, unsigned, \
      unsigned, unsigned, unsigned, CUstream, void **, void **) \
    X(cuCtxSynchronize, void) \
    X(cuMemcpyDtoH_v2, void *, CUdeviceptr, size_t) \
    X(cuMemFree_v2, CUdeviceptr) \
    X(cuModuleUnload, CUmodule)

#define DECLARE(name, ...) static int (*name)(__VA_ARGS__);
CUDA_SYMBOLS(DECLARE)
#undef DECLARE

static int bind_driver(void *driver) {
#define RESOLVE(name, ...) do { \
    name = dlsym(driver, #name); \
    if (!name) {fprintf(stderr, "Missing CUDA entry point %s\n", #name); return 1;} \
} while (0);
    CUDA_SYMBOLS(RESOLVE)
#undef RESOLVE
    return 0;
}

static uint64_t ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC_RAW, &t)) {perror("clock");exit(1);}
    return UINT64_C(1000000000)*(uint64_t)t.tv_sec+(uint64_t)t.tv_nsec;
}
static void check(int rc,const char *where) {
    if(rc){fprintf(stderr,"%s failed, CUDA status %d\n",where,rc);exit(1);}
}
#define CALL(f,...) check(f(__VA_ARGS__),#f)
static void quote(const char *s) {
    putchar('"');
    for(;*s;++s) {
        unsigned c=(unsigned char)*s;
        if(c<32||c>126)printf("\\u%04x",c);
        else {if(c=='"'||c=='\\')putchar('\\');putchar((int)c);}
    }
    putchar('"');
}
static void *checked(size_t n) {
    void *p=malloc(n);
    if(!p){perror("malloc");exit(1);}
    return p;
}
static char *read_ptx(const char *name) {
    size_t limit=1024*1024;
    char *p=checked(limit+1);
    FILE *fp=fopen(name,"rb");
    if(!fp){perror(name);exit(1);}
    size_t n=fread(p,1,limit+1,fp);
    if(!n||n>limit||memchr(p,0,n)||ferror(fp)||fclose(fp)){
        fprintf(stderr,"Invalid PTX file %s\n",name);exit(1);
    }
    p[n]=0;
    return p;
}
static void flush(void) {
    if(fflush(stdout)||ferror(stdout)){perror("writing measurements");exit(1);}
}
static uint64_t fingerprint(uint64_t h,const void *p,size_t len) {
    const unsigned char *bytes=p;
    for(size_t i=0;i<len;++i)h=(h^bytes[i])*UINT64_C(1099511628211);
    return h;
}
#define START_HASH UINT64_C(14695981039346656037)
enum workload { LIGHT, SAXPY, LUMA };
static const struct task {
    enum workload kind;
    const char *name,*path;
    uint32_t width,height,bx,by;
} tasks[]={
    {LIGHT,"rift_light","lighting.ptx",800,800,256,1},
    {SAXPY,"saxpy","bench/saxpy.ptx",262147,1,256,1},
    {LUMA,"luma2d","bench/luma.ptx",641,359,16,16}
};
static uint32_t random_word(uint32_t *x) {
    *x ^= *x << 13;
    *x ^= *x >> 17;
    *x ^= *x << 5;
    return *x;
}
static void run(const struct task *t,int warm,int iterations) {
    // Input generation and all oracle work are outside the timer.
    uint32_t w=t->width,h=t->height,count=COUNT,n=w*h;
    size_t size=4u*n, input_bytes=t->kind==LIGHT?sizeof lights:size;
    size_t extra=t->kind==SAXPY?size:0;
    uint32_t *expect=checked(size),*received=checked(size),*fill=checked(size);
    void *first=checked(input_bytes),*second=extra?checked(extra):NULL;
    float multiplier=1.234567f;
    uint32_t seed=0x184db11u;
    if(t->kind==LIGHT){
        memcpy(first,lights,sizeof lights);
        for(uint32_t i=0;i<n;++i)expect[i]=reference((int)(i%w),(int)(i/w));
    }else if(t->kind==SAXPY){
        float *x=first,*y=second;
        for(uint32_t i=0;i<n;++i) {
            x[i]=(int32_t)(random_word(&seed)%65537u)-32768;
            y[i]=(int32_t)(random_word(&seed)%65537u)-32768;
            x[i]*=0x1p-9f; y[i]*=0x1p-10f;
            float value=fmaf(multiplier,x[i],y[i]);
            memcpy(expect+i,&value,4);
        }
    }else{
        uint32_t *src=first;
        for(uint32_t i=0;i<n;++i) {
            uint32_t p=src[i]=random_word(&seed)&0xffffff;
            expect[i]=(77*(p>>16)+150*((p>>8)&255)+29*(p&255)+128)/256;
        }
    }
    for(uint32_t i=0;i<n;++i)fill[i]=~expect[i];
    uint64_t input_hash=fingerprint(START_HASH,first,input_bytes);
    if(extra) {
        input_hash=fingerprint(input_hash,second,extra);
        input_hash=fingerprint(input_hash,&multiplier,sizeof multiplier);
    }
    uint64_t output_hash=fingerprint(START_HASH,expect,size);

    char *source=read_ptx(t->path);
    CUmodule module; CUfunction fn;
    CUdeviceptr output,x,y=0;
    uint64_t start=ns();
    CALL(cuModuleLoadData,&module,source);
    uint64_t load_time=ns()-start;
    start=ns();
    CALL(cuModuleGetFunction,&fn,module,t->name);
    uint64_t lookup_time=ns()-start;
    free(source);
    CALL(cuMemAlloc_v2,&output,size);
    CALL(cuMemAlloc_v2,&x,input_bytes);
    if(extra)CALL(cuMemAlloc_v2,&y,extra);
    void *light_args[]={&output,&x,&count,&w,&h};
    void *saxpy_args[]={&output,&x,&y,&multiplier,&n};
    void *luma_args[]={&output,&x,&w,&h};
    void **args=t->kind==LIGHT?light_args:t->kind==SAXPY?saxpy_args:luma_args;
    uint32_t gx=t->kind==LUMA?(w+t->bx-1)/t->bx:(n+t->bx-1)/t->bx;
    uint32_t gy=t->kind==LUMA?(h+t->by-1)/t->by:1;
    printf("{\"type\":\"module\",\"kernel\":\"%s\",\"elements\":%u,"
           "\"grid\":[%u,%u,1],\"block\":[%u,%u,1],\"h2d_bytes\":%zu,\"d2h_bytes\":%zu,"
           "\"load_ns\":%" PRIu64 ",\"lookup_ns\":%" PRIu64 ","
           "\"input_fnv64\":\"%016" PRIx64 "\",\"reference_fnv64\":\"%016" PRIx64 "\"}\n",
           t->name,n,gx,gy,t->bx,t->by,input_bytes+extra,size,load_time,lookup_time,input_hash,output_hash);
    flush();
    for(int i=-warm-1;i<iterations;++i){
        // Force every launch to write every result, including all warmups.
        // Poisoning and validation are outside the reported round trip.
        memcpy(received,fill,size);
        CALL(cuMemcpyHtoD_v2,output,fill,size);
        CALL(cuCtxSynchronize);
        uint64_t a=ns();
        CALL(cuMemcpyHtoD_v2,x,first,input_bytes);
        if(extra)CALL(cuMemcpyHtoD_v2,y,second,extra);
        CALL(cuCtxSynchronize);
        uint64_t b=ns();
        CALL(cuLaunchKernel,fn,gx,gy,1,t->bx,t->by,1,0,NULL,args,NULL);
        CALL(cuCtxSynchronize);
        uint64_t c=ns();
        CALL(cuMemcpyDtoH_v2,received,output,size);
        CALL(cuCtxSynchronize);
        uint64_t d=ns();
        if(memcmp(received,expect,size)){
            for(uint32_t j=0;j<n;++j)if(received[j]!=expect[j]){
                fprintf(stderr,"%s trial %d element %u mismatch: %08x, expected %08x\n",
                        t->name,i,j,received[j],expect[j]);
                exit(1);
            }
        }
        const char *phase=i==-warm-1?"first":i<0?"warmup":"sample";
        printf("{\"type\":\"trial\",\"kernel\":\"%s\",\"phase\":\"%s\",\"trial\":%d,"
               "\"h2d_ns\":%" PRIu64 ",\"launch_sync_ns\":%" PRIu64 ","
               "\"d2h_ns\":%" PRIu64 ",\"roundtrip_ns\":%" PRIu64 ","
               "\"checked_words\":%u,\"output_fnv64\":\"%016" PRIx64 "\"}\n",
               t->name,phase,i,b-a,c-b,d-c,d-a,n,fingerprint(START_HASH,received,size));
    }
    flush();
    CALL(cuMemFree_v2,output);
    CALL(cuMemFree_v2,x);
    if(extra)CALL(cuMemFree_v2,y);
    CALL(cuModuleUnload,module);
    free(first);free(second);free(expect);free(received);free(fill);
}
static void describe(void *driver,CUdevice d,const char *name,int native,uint64_t init_ns,uint64_t ctx_ns) {
    Dl_info info={0};
    if(!dladdr((void*)cuInit,&info)||!info.dli_fname){fprintf(stderr,"Cannot identify loaded driver\n");exit(1);}
    int (*version)(int*)=dlsym(driver,"cuDriverGetVersion");
    int v=0;
    if(native && !version){fprintf(stderr,"Missing NVIDIA driver version query\n");exit(1);}
    if(version) CALL(version,&v);
    printf("{\"type\":\"device\",\"name\":");
    quote(name);
    printf(",\"driver_library\":");quote(info.dli_fname);
    printf(",\"driver_api_version\":");
    if(version)printf("%d",v);
    else printf("null");
    printf(",\"init_ns\":%" PRIu64 ",\"context_ns\":%" PRIu64,init_ns,ctx_ns);
    if(native){
        unsigned char uuid[16];
        int (*id)(void*,int)=dlsym(driver,"cuDeviceGetUuid_v2");
        if(!id)id=dlsym(driver,"cuDeviceGetUuid");
        if(!id){fprintf(stderr,"Missing NVIDIA UUID query\n");exit(1);}
        CALL(id,uuid,d);
        printf(",\"uuid\":\"GPU-");
        for(int i=0;i<16;++i){
            if(i==4||i==6||i==8||i==10)putchar('-');
            printf("%02x",uuid[i]);
        }
        putchar('"');
    }
    puts("}");flush();
}
int main(int argc,char **argv){
    if(argc!=4 || (strcmp(argv[1],"native") && strcmp(argv[1],"virtual"))){
        fprintf(stderr,"Usage: ptx-bench {native|virtual} WARMUP ITERATIONS\n");return 2;
    }
    int native=!strcmp(argv[1],"native");
    char *tail;
    long warm=strtol(argv[2],&tail,10);
    if(*tail||tail==argv[2]||warm<0||warm>1000)return 2;
    long iterations=strtol(argv[3],&tail,10);
    if(*tail||tail==argv[3]||iterations<1||iterations>10000)return 2;
    void *driver=dlopen("libcuda.so.1",RTLD_NOW|RTLD_LOCAL);
    if(!driver){fprintf(stderr,"%s\n",dlerror());return 1;}
    if(bind_driver(driver))return 1;
    int count;
    CUdevice d;
    char name[256]={0};
    uint64_t t=ns();
    CALL(cuInit,0);
    uint64_t init=ns()-t;
    CALL(cuDeviceGetCount,&count);
    if(count!=1){fprintf(stderr,"Expected one visible compute device, found %d\n",count);return 1;}
    CALL(cuDeviceGet,&d,0);
    CALL(cuDeviceGetName,name,(int)sizeof(name)-1,d);
    if(native?(strcmp(name,"NVIDIA GeForce RTX 3090") && strcmp(name,"GeForce RTX 3090"))
             :strncmp(name,"ECAI",4)!=0){
        fprintf(stderr,"Unexpected device for %s run: %s\n",argv[1],name);return 1;
    }
    CUcontext ctx;
    t=ns();
    CALL(cuCtxCreate_v2,&ctx,0,d);
    uint64_t creation=ns()-t;
    describe(driver,d,name,native,init,creation);
    for(size_t i=0;i<sizeof tasks/sizeof *tasks;i++)run(tasks+i,(int)warm,(int)iterations);
    CALL(cuCtxDestroy_v2,ctx);
    dlclose(driver);
    return 0;
}
