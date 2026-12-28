// SPDX-License-Identifier: Apache-2.0
// Linux LP64 dynamic CUDA Runtime ABI subset. The private Driver always
// finishes before returning, so all logical streams share one ordered queue.
#include "runtime.h"
#ifndef ECAI_ABI_VERSION
#define ECAI_ABI_VERSION 12000
#endif
#include "wire.h"
#include <stdlib.h>

extern int cuInit(unsigned);
extern int cuDeviceGetCount(int *);
extern int cuDeviceGetAttribute(int *,int,int);
extern int cuCtxGetCurrent(void **);
extern int cuCtxCreate_v2(void **,unsigned,int);
extern int cuCtxDestroy_v2(void *);
extern int cuCtxGetFlags(unsigned *);
extern int cuCtxGetDevice(int *);
extern int cuCtxSynchronize(void);
extern int cuModuleLoadData(void **,const void *);
extern int cuModuleGetFunction(void **,void *,const char *);
extern int cuModuleUnload(void *);
extern int cuMemAlloc_v2(uint64_t *,size_t);
extern int cuMemFree_v2(uint64_t);
extern int cuMemGetInfo_v2(size_t *,size_t *);
extern int cuMemcpyHtoD_v2(uint64_t,const void *,size_t);
extern int cuMemcpyDtoH_v2(void *,uint64_t,size_t);
extern int cuMemcpyDtoD_v2(uint64_t,uint64_t,size_t);
extern int cuMemsetD8_v2(uint64_t,uint8_t,size_t);
extern int cuLaunchKernel(void *,unsigned,unsigned,unsigned,unsigned,unsigned,unsigned,
                          unsigned,void *,void **,void **);
extern int cuFuncGetParamCount(void *,size_t *);
extern int cuFuncGetParamInfo(void *,size_t,size_t *,size_t *);

typedef struct {unsigned x,y,z;} Dim3;
enum { MAX_STREAMS=128, MAX_EVENTS=256, DEPTH=16, ARG_BYTES=MAX_PARAMS*8,
       NO_CONFIG=8, BAD_CONFIG=9, BAD_COPY=21, BAD_FN=98 };
static _Thread_local int last_error;
static void *current;
static uintptr_t ticket=0x100000;
static struct Stream {void *token;unsigned flags;} streams[MAX_STREAMS];
static struct Event {void *token;unsigned flags;int64_t stamp;} events[MAX_EVENTS];
struct Registration {void *image,*module;int error;};
static struct Registration images[MAX_MODULES];
struct Stub {
    const void *host;
    struct Registration *owner;
    char name[MAX_NAME+1];
    void *function;
    int limit;
};
static struct Stub stubs[MAX_FUNCTIONS];
struct Config {
    Dim3 grid,block;
    size_t shared;
    void *stream;
    unsigned char data[ARG_BYTES],written[ARG_BYTES];
    size_t size;
};
static _Thread_local struct Config stack[DEPTH];
static _Thread_local unsigned depth;

static int report(int rc){
    if(rc)last_error=rc;
    return rc;
}
int ecai_rt_result(int status){
    // Driver and Runtime status numbers coincide for the supported set,
    // except a missing entry point is a Runtime invalid device function.
    return report(status==NOT_FOUND?BAD_FN:status);
}
int cudaGetLastError(void){int rc=last_error;last_error=0;return rc;}
int cudaPeekAtLastError(void){return last_error;}
static const struct {int code;const char *name,*message;} errors[]={
    {0,"cudaSuccess","success"},
    {1,"cudaErrorInvalidValue","invalid argument"},
    {2,"cudaErrorMemoryAllocation","allocation or resource limit exceeded"},
    {3,"cudaErrorInitializationError","initialization failed"},
    {8,"cudaErrorMissingConfiguration","missing launch configuration"},
    {9,"cudaErrorInvalidConfiguration","invalid launch configuration"},
    {21,"cudaErrorInvalidMemcpyDirection","invalid memory copy direction"},
    {98,"cudaErrorInvalidDeviceFunction","unregistered or missing kernel"},
    {100,"cudaErrorNoDevice","no virtual compute endpoint"},
    {101,"cudaErrorInvalidDevice","invalid device ordinal"},
    {200,"cudaErrorInvalidKernelImage","invalid kernel image"},
    {201,"cudaErrorDeviceUninitialized","invalid device context"},
    {205,"cudaErrorMapBufferObjectFailed","buffer mapping failed"},
    {206,"cudaErrorUnmapBufferObjectFailed","buffer unmapping failed"},
    {208,"cudaErrorAlreadyMapped","resource already mapped"},
    {209,"cudaErrorNoKernelImageForDevice","no usable kernel image"},
    {211,"cudaErrorNotMapped","resource is not mapped"},
    {218,"cudaErrorInvalidPtx","invalid PTX"},
    {219,"cudaErrorInvalidGraphicsContext","invalid graphics context"},
    {400,"cudaErrorInvalidResourceHandle","invalid resource handle"},
    {700,"cudaErrorIllegalAddress","invalid device address"},
    {701,"cudaErrorLaunchOutOfResources","launch resources exceeded"},
    {702,"cudaErrorLaunchTimeout","kernel timed out"},
    {716,"cudaErrorMisalignedAddress","misaligned address"},
    {719,"cudaErrorLaunchFailure","kernel execution failed"},
    {801,"cudaErrorNotSupported","unsupported virtual runtime feature"},
    {999,"cudaErrorUnknown","internal or transport failure"}
};
const char *cudaGetErrorName(int code){
    for(size_t i=0;i<sizeof errors/sizeof *errors;i++)if(code==errors[i].code)return errors[i].name;
    return "cudaErrorUnknown";
}
const char *cudaGetErrorString(int code){
    for(size_t i=0;i<sizeof errors/sizeof *errors;i++)if(code==errors[i].code)return errors[i].message;
    return "unknown error";
}
// Registration can precede main. Only the module and function handles are
// context-specific. Keep their source records across cudaDeviceReset.
static void forget_context(void){
    for(unsigned i=0;i<MAX_MODULES;i++)images[i].module=NULL;
    for(unsigned i=0;i<MAX_FUNCTIONS;i++)stubs[i].function=NULL;
    memset(streams,0,sizeof streams);
    memset(events,0,sizeof events);
    depth=0;
    current=NULL;
}
int ecai_rt_init(void){
    void *ctx=NULL;
    int rc=cuInit(0);
    if(!rc)rc=cuCtxGetCurrent(&ctx);
    if(rc)return ecai_rt_result(rc);
    if(current!=ctx)forget_context();
    if(!ctx)rc=cuCtxCreate_v2(&ctx,0,0);
    if(!rc)current=ctx;
    return ecai_rt_result(rc);
}
#define CHECK(expr) do {int status_=(expr);if(status_)return status_;} while(0)
#define INIT() CHECK(ecai_rt_init())
int cudaGetDeviceCount(int *n){
    CHECK(ecai_rt_result(cuInit(0)));
    return ecai_rt_result(cuDeviceGetCount(n));
}
int cudaSetDevice(int d){return d?report(BAD_DEVICE):ecai_rt_init();}
int cudaGetDevice(int *d){INIT();return ecai_rt_result(cuCtxGetDevice(d));}
int cudaDeviceGetAttribute(int *v,int attr,int d){
    CHECK(ecai_rt_result(cuInit(0)));
    return ecai_rt_result(cuDeviceGetAttribute(v,attr,d));
}
int cudaGetDeviceFlags(unsigned *flags){INIT();return ecai_rt_result(cuCtxGetFlags(flags));}
int cudaSetDeviceFlags(unsigned flags){return flags?report(UNSUPPORTED):ecai_rt_init();}
int cudaDeviceSynchronize(void){INIT();return ecai_rt_result(cuCtxSynchronize());}
int cudaDeviceReset(void){
    INIT();
    int rc=cuCtxDestroy_v2(current);
    forget_context();
    return ecai_rt_result(rc);
}
int cudaThreadSynchronize(void){return cudaDeviceSynchronize();}
int cudaThreadExit(void){return cudaDeviceReset();}
// No NVIDIA driver or hardware version is implied by this ABI.
int cudaRuntimeGetVersion(int *v){if(!v)return report(INVALID);*v=ECAI_ABI_VERSION;return 0;}
int cudaDriverGetVersion(int *v){if(!v)return report(INVALID);*v=0;return 0;}
int cudaGetDeviceProperties(void *p,int d){(void)p;return report(d?BAD_DEVICE:UNSUPPORTED);}
int cudaGetDeviceProperties_v2(void *p,int d){return cudaGetDeviceProperties(p,d);}

static struct Stream *find_stream(void *s){
    if(s)for(unsigned i=0;i<MAX_STREAMS;i++)if(streams[i].token==s)return &streams[i];
    return NULL;
}
int ecai_rt_stream(void *s){
    INIT();
    // NULL, legacy and per-thread default streams are equivalent here.
    return (uintptr_t)s<=2||find_stream(s)?0:report(BAD_HANDLE);
}
int cudaStreamCreateWithFlags(void **out,unsigned flags){
    INIT();
    if(!out||flags>1)return report(INVALID);
    for(unsigned i=0;i<MAX_STREAMS;i++)if(!streams[i].token){
        streams[i]=(struct Stream){(void*)++ticket,flags};
        *out=streams[i].token;
        return 0;
    }
    return report(NOMEM);
}
int cudaStreamCreate(void **s){return cudaStreamCreateWithFlags(s,0);}
int cudaStreamDestroy(void *s){
    INIT();
    struct Stream *stream=find_stream(s);
    if(!stream)return report(BAD_HANDLE);
    stream->token=NULL;
    return 0;
}
int cudaStreamGetFlags(void *s,unsigned *flags){
    CHECK(ecai_rt_stream(s));
    if(!flags)return report(INVALID);
    struct Stream *stream=find_stream(s);
    *flags=stream?stream->flags:0;
    return 0;
}
int cudaStreamQuery(void *s){return ecai_rt_stream(s);}
int cudaStreamSynchronize(void *s){CHECK(ecai_rt_stream(s));return ecai_rt_result(cuCtxSynchronize());}

static struct Event *find_event(void *e){
    if(e)for(unsigned i=0;i<MAX_EVENTS;i++)if(events[i].token==e)return &events[i];
    return NULL;
}
int cudaEventCreateWithFlags(void **out,unsigned flags){
    INIT();
    if(!out)return report(INVALID);
    if(flags&~3u)return report(UNSUPPORTED);
    for(unsigned i=0;i<MAX_EVENTS;i++)if(!events[i].token){
        events[i]=(struct Event){(void*)++ticket,flags,-1};
        *out=events[i].token;
        return 0;
    }
    return report(NOMEM);
}
int cudaEventCreate(void **e){return cudaEventCreateWithFlags(e,0);}
int cudaEventDestroy(void *e){
    INIT();
    struct Event *ev=find_event(e);
    if(!ev)return report(BAD_HANDLE);
    ev->token=NULL;
    return 0;
}
int cudaEventRecord(void *e,void *s){
    CHECK(ecai_rt_stream(s));
    struct Event *ev=find_event(e);
    if(!ev)return report(BAD_HANDLE);
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC,&t))return report(INTERNAL);
    ev->stamp=(int64_t)t.tv_sec*1000000000+t.tv_nsec;
    return 0;
}
int cudaEventQuery(void *e){INIT();return find_event(e)?0:report(BAD_HANDLE);}
int cudaEventSynchronize(void *e){return cudaEventQuery(e);}
int cudaStreamWaitEvent(void *s,void *e,unsigned flags){
    CHECK(ecai_rt_stream(s));
    return flags?report(UNSUPPORTED):cudaEventQuery(e);
}
int cudaEventElapsedTime(float *ms,void *start,void *end){
    INIT();
    if(!ms)return report(INVALID);
    struct Event *a=find_event(start),*b=find_event(end);
    if(!a||!b||a->stamp<0||b->stamp<0||((a->flags|b->flags)&2))return report(BAD_HANDLE);
    *ms=(float)((b->stamp-a->stamp)/1e6);
    return 0;
}

int cudaMalloc(void **p,size_t n){
    INIT();
    if(!p)return report(INVALID);
    uint64_t addr=0;
    int rc=cuMemAlloc_v2(&addr,n);
    *p=(void*)(uintptr_t)addr;
    return ecai_rt_result(rc);
}
int cudaFree(void *p){INIT();return p?ecai_rt_result(cuMemFree_v2((uintptr_t)p)):0;}
int cudaMemGetInfo(size_t *avail,size_t *total){INIT();return ecai_rt_result(cuMemGetInfo_v2(avail,total));}
int cudaMemcpy(void *dst,const void *src,size_t n,int kind){
    INIT();
    if(n&&(!src||!dst))return report(INVALID);
    switch(kind){
    case 0:if(n)memmove(dst,src,n);return 0;
    case 1:return ecai_rt_result(cuMemcpyHtoD_v2((uintptr_t)dst,src,n));
    case 2:return ecai_rt_result(cuMemcpyDtoH_v2(dst,(uintptr_t)src,n));
    case 3:return ecai_rt_result(cuMemcpyDtoD_v2((uintptr_t)dst,(uintptr_t)src,n));
    case 4:return report(UNSUPPORTED); // No unified virtual addressing.
    default:return report(BAD_COPY);
    }
}
int cudaMemcpyAsync(void *d,const void *s,size_t n,int kind,void *stream){
    CHECK(ecai_rt_stream(stream));return cudaMemcpy(d,s,n,kind);
}
int cudaMemset(void *d,int v,size_t n){
    INIT();return ecai_rt_result(cuMemsetD8_v2((uintptr_t)d,(uint8_t)v,n));
}
int cudaMemsetAsync(void *d,int v,size_t n,void *stream){
    CHECK(ecai_rt_stream(stream));return cudaMemset(d,v,n);
}

// Pitches are byte strides. Reject overflow before forming any row address.
// Limit pathological, narrow transfers to a bounded number of RPCs.
enum { MAX_ROWS=65535, ROW_ALIGNMENT=128 };
int cudaMallocPitch(void **out,size_t *pitch,size_t width,size_t height){
    if(!out||!pitch||!width||!height)return report(INVALID);
    if(height>MAX_ROWS||width>MAX_BYTES)return report(NOMEM);
    size_t stride=(width+ROW_ALIGNMENT-1)&~(size_t)(ROW_ALIGNMENT-1);
    if(height>MAX_BYTES/stride)return report(NOMEM);
    CHECK(cudaMalloc(out,stride*height));
    *pitch=stride;
    return 0;
}
static bool valid_rows(const void *p,size_t stride,size_t width,size_t height){
    if(!p||!width||!height||width>stride||stride>MAX_BYTES||height>MAX_ROWS)return false;
    if(height-1>(MAX_BYTES-width)/stride)return false;
    return (uintptr_t)p<=UINTPTR_MAX-((height-1)*stride+width-1);
}
int cudaMemcpy2D(void *dst,size_t dp,const void *src,size_t sp,size_t width,size_t height,int kind){
    INIT();
    if(!width||!height)return 0;
    if(!valid_rows(dst,dp,width,height)||!valid_rows(src,sp,width,height))return report(INVALID);
    if(width==dp&&width==sp)return cudaMemcpy(dst,src,width*height,kind);
    for(size_t i=0;i<height;i++)
        CHECK(cudaMemcpy((void*)((uintptr_t)dst+i*dp),(const void*)((uintptr_t)src+i*sp),width,kind));
    return 0;
}
int cudaMemcpy2DAsync(void *dst,size_t dp,const void *src,size_t sp,
                      size_t width,size_t height,int kind,void *stream){
    CHECK(ecai_rt_stream(stream));
    return cudaMemcpy2D(dst,dp,src,sp,width,height,kind);
}
int cudaMemset2D(void *dst,size_t pitch,int value,size_t width,size_t height){
    INIT();
    if(!width||!height)return 0;
    if(!valid_rows(dst,pitch,width,height))return report(INVALID);
    if(width==pitch)return cudaMemset(dst,value,width*height);
    for(size_t i=0;i<height;i++)
        CHECK(cudaMemset((void*)((uintptr_t)dst+i*pitch),value,width));
    return 0;
}
int cudaMemset2DAsync(void *dst,size_t pitch,int value,size_t width,size_t height,void *stream){
    CHECK(ecai_rt_stream(stream));
    return cudaMemset2D(dst,pitch,value,width,height);
}

// NVCC/Clang startup ABI. Registration stores the linked image and exact
// device entry name. Compile lazily, so static constructors need no context.
struct FatWrapper {uint32_t magic,version;void *data,*aux;};
static struct Registration *registered(void **handle){
    for(unsigned i=0;i<MAX_MODULES;i++)
        if(handle==&images[i].image&&images[i].image)return &images[i];
    return NULL;
}
void **__cudaRegisterFatBinary(void *opaque){
    if(!opaque){report(INVALID);return NULL;}
    struct FatWrapper w;
    memcpy(&w,opaque,sizeof w);
    if(w.magic!=0x466243b1u||!w.data||(w.version!=1&&w.version!=2)){
        report(BAD_MODULE);return NULL;
    }
    for(unsigned i=0;i<MAX_MODULES;i++)if(!images[i].image){
        images[i]=(struct Registration){.image=w.data};
        return &images[i].image;
    }
    report(NOMEM);return NULL;
}
void __cudaRegisterFatBinaryEnd(void **handle){
    if(!registered(handle))report(BAD_HANDLE);
}
void __cudaUnregisterFatBinary(void **handle){
    struct Registration *r=registered(handle);
    if(!r)return;
    for(unsigned i=0;i<MAX_FUNCTIONS;i++)if(stubs[i].owner==r)stubs[i]=(struct Stub){0};
    if(r->module)cuModuleUnload(r->module);
    *r=(struct Registration){0};
}
void __cudaRegisterFunction(void **handle,const char *host,char *device,
                           const char *name,int limit,void *tid,void *bid,
                           void *block,void *grid,int *warp){
    (void)tid;(void)bid;(void)block;(void)grid;(void)warp;
    struct Registration *r=registered(handle);
    if(!r){report(BAD_HANDLE);return;}
    if(!name||!*name)name=device;
    size_t len=name?strnlen(name,MAX_NAME+1):0;
    if(!host||!len||len>MAX_NAME){r->error=report(INVALID);return;}
    for(unsigned i=0;i<MAX_FUNCTIONS;i++)if(!stubs[i].owner){
        stubs[i]=(struct Stub){.host=host,.owner=r,.limit=limit};
        memcpy(stubs[i].name,name,len+1);
        return;
    }
    r->error=report(NOMEM);
}
// Registered globals require symbol storage and initialization absent here.
// Decline the affected module instead of letting its kernels read bad data.
void __cudaRegisterVar(void **handle,char *host,char *device,const char *name,
                       int ext,size_t size,int constant,int global){
    (void)host;(void)device;(void)name;(void)ext;(void)size;(void)constant;(void)global;
    struct Registration *r=registered(handle);
    if(r)r->error=UNSUPPORTED;
    else report(BAD_HANDLE);
}
static int resolve(const void *host,struct Stub **out){
    if(!host)return report(BAD_FN);
    for(unsigned i=0;i<MAX_FUNCTIONS;i++)if(stubs[i].host==host){
        struct Stub *s=&stubs[i];
        struct Registration *r=s->owner;
        if(r->error)return report(r->error);
        if(!r->module)CHECK(ecai_rt_result(cuModuleLoadData(&r->module,r->image)));
        if(!s->function)CHECK(ecai_rt_result(cuModuleGetFunction(&s->function,r->module,s->name)));
        *out=s;
        return 0;
    }
    return report(BAD_FN);
}
int cudaFuncGetParamInfo(const void *host,size_t i,size_t *offset,size_t *width){
    INIT();
    struct Stub *s;
    CHECK(resolve(host,&s));
    return ecai_rt_result(cuFuncGetParamInfo(s->function,i,offset,width));
}
int cudaFuncGetParamCount(const void *host,size_t *count){
    INIT();
    struct Stub *s;
    CHECK(resolve(host,&s));
    return ecai_rt_result(cuFuncGetParamCount(s->function,count));
}
static int validate(Dim3 g,Dim3 b,size_t shared,void *stream){
    CHECK(ecai_rt_stream(stream));
    struct invocation x={.grid={g.x,g.y,g.z},.block={b.x,b.y,b.z},.shared=(unsigned)shared};
    return shared>MAX_SHARED||!valid_shape(&x)?report(BAD_CONFIG):0;
}
static int dispatch(struct Stub *s,Dim3 g,Dim3 b,size_t shared,void **args,void **extra){
    if(s->limit>0&&b.x*b.y*b.z>(unsigned)s->limit)return report(BAD_CONFIG);
    return ecai_rt_result(cuLaunchKernel(s->function,g.x,g.y,g.z,b.x,b.y,b.z,
                                         (unsigned)shared,NULL,args,extra));
}
int cudaLaunchKernel(const void *host,Dim3 g,Dim3 b,void **args,size_t shared,void *stream){
    CHECK(validate(g,b,shared,stream));
    struct Stub *s;
    CHECK(resolve(host,&s));
    return dispatch(s,g,b,shared,args,NULL);
}
struct LaunchConfig {Dim3 grid,block;size_t shared;void *stream,*attrs;unsigned count;};
int cudaLaunchKernelExC(const struct LaunchConfig *cfg,const void *host,void **args){
    if(!cfg)return report(INVALID);
    if(cfg->count)return report(UNSUPPORTED);
    return cudaLaunchKernel(host,cfg->grid,cfg->block,args,cfg->shared,cfg->stream);
}

// Modern host stubs use push/pop around cudaLaunchKernel. Older stubs
// supply the packed bytes with cudaSetupArgument before cudaLaunch.
unsigned __cudaPushCallConfiguration(Dim3 g,Dim3 b,size_t shared,void *stream){
    CHECK(validate(g,b,shared,stream));
    if(depth>=DEPTH)return report(NOMEM);
    stack[depth++]=(struct Config){.grid=g,.block=b,.shared=shared,.stream=stream};
    return 0;
}
int __cudaPopCallConfiguration(Dim3 *g,Dim3 *b,size_t *shared,void *stream){
    if(!depth)return report(NO_CONFIG);
    if(!g||!b||!shared||!stream)return report(INVALID);
    struct Config *cfg=&stack[--depth];
    *g=cfg->grid;*b=cfg->block;*shared=cfg->shared;
    memcpy(stream,&cfg->stream,sizeof cfg->stream);
    return 0;
}
int cudaConfigureCall(Dim3 g,Dim3 b,size_t shared,void *stream){
    return (int)__cudaPushCallConfiguration(g,b,shared,stream);
}
int cudaSetupArgument(const void *arg,size_t n,size_t off){
    if(!depth)return report(NO_CONFIG);
    if(!arg||!n||off>=ARG_BYTES||n>ARG_BYTES-off)return report(INVALID);
    struct Config *cfg=&stack[depth-1];
    memcpy(cfg->data+off,arg,n);
    memset(cfg->written+off,1,n);
    if(cfg->size<off+n)cfg->size=off+n;
    return 0;
}
int cudaLaunch(const void *host){
    if(!depth)return report(NO_CONFIG);
    struct Config cfg=stack[--depth];
    CHECK(validate(cfg.grid,cfg.block,cfg.shared,cfg.stream));
    struct Stub *s;
    CHECK(resolve(host,&s));
    size_t count;
    CHECK(ecai_rt_result(cuFuncGetParamCount(s->function,&count)));
    for(size_t i=0;i<count;i++){
        size_t off,width;
        CHECK(ecai_rt_result(cuFuncGetParamInfo(s->function,i,&off,&width)));
        if(off>cfg.size||width>cfg.size-off||memchr(cfg.written+off,0,width))return report(INVALID);
    }
    void *extra[]={(void*)1,cfg.data,(void*)2,&cfg.size,NULL};
    return dispatch(s,cfg.grid,cfg.block,cfg.shared,NULL,extra);
}
