// SPDX-License-Identifier: Apache-2.0
// Private Linux CUDA Driver ABI subset. A successful RPC is already
// synchronized. All device storage and translated code live on the host.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "wire.h"
#include "image.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/stat.h>

static int fd=-1;
static _Atomic pid_t owner;
static uint32_t seq;
static uintptr_t serial=1;
static void *context;
static uint32_t modules[MAX_MODULES];
struct function_info {uint32_t module; struct signature sig;};
static struct function_info functions[MAX_FUNCTIONS];

static void release_all(void) {
    memset(functions,0,sizeof functions);
    memset(modules,0,sizeof modules);
    context=NULL;
}
__attribute__((destructor)) static void shutdown_driver(void) {
    release_all();
    if(fd>=0)close(fd);
    fd=-1;
}

static int rpc(struct header q,const void *data,void *out,size_t expected) {
    if(fd<0)return NO_DEVICE;
    struct header reply={0};
    q.magic=MAGIC;q.id=++seq;
    if(!transfer(fd,&q,sizeof q,true,false)||
       !transfer(fd,(void*)data,q.size,true,false)||
       !transfer(fd,&reply,sizeof reply,false,false)||
       reply.id!=q.id||reply.op!=q.op||reply.magic!=MAGIC||
       reply.size!=(reply.status?0:expected)||
       !transfer(fd,out,reply.size,false,false)){
        close(fd);fd=-1;return INTERNAL;
    }
    return (int)reply.status;
}
static int simple(uint32_t op) {
    return rpc((struct header){.op=op},NULL,NULL,0);
}
static int open_endpoint(void) {
    const char *dev=getenv("ECAI_PORT");
    if(!dev)dev="/dev/virtio-ports/org.ecai.compute.0";
    if(strncmp(dev,"/dev/virtio-ports/",18)&&strncmp(dev,"/dev/pts/",9)&&
       strncmp(dev,"/dev/vport",10))return INVALID;
    if(strstr(dev,".."))return INVALID;
    fd=open(dev,O_RDWR|O_NONBLOCK|O_CLOEXEC|O_NOCTTY);
    struct stat st;
    if(fd<0)return NO_DEVICE;
    if(fstat(fd,&st)||!S_ISCHR(st.st_mode)){close(fd);fd=-1;return NO_DEVICE;}
    int status=simple(HELLO);
    if(status&&fd>=0){close(fd);fd=-1;}
    return status;
}
#define INIT_CHECK() do { if(atomic_load(&owner)!=gettid()||fd<0)return NOT_INIT; } while(0)
#define CTX_CHECK() do { INIT_CHECK();if(!context)return BAD_CONTEXT; } while(0)
int cuInit(unsigned flags) {
    if(flags)return INVALID;
    pid_t initial=0;
    if(!atomic_compare_exchange_strong(&owner,&initial,gettid()) && initial!=gettid())return UNSUPPORTED;
    if(fd>=0)return OK;
    release_all();
    int rc=open_endpoint();
    if(rc)atomic_store(&owner,0);
    return rc;
}
int cuDeviceGetCount(int *n){INIT_CHECK();if(!n)return INVALID;*n=1;return OK;}
int cuDeviceGet(int *d,int i){INIT_CHECK();if(!d)return INVALID;if(i)return BAD_DEVICE;*d=0;return OK;}
int cuDeviceGetName(char *dst,int len,int device) {
    INIT_CHECK();if(!dst||len<1)return INVALID;if(device)return BAD_DEVICE;
    snprintf(dst,(size_t)len,"ECAI virtual compute / PTX CPU");return OK;
}
// Numeric CUdevice_attribute IDs are part of the Driver ABI. Report only
// limits implemented by this backend. No NVIDIA SM version is advertised.
int cuDeviceGetAttribute(int *value,int attr,int device) {
    INIT_CHECK();if(!value||attr<=0)return INVALID;if(device)return BAD_DEVICE;
    switch(attr){
    case 1: // MAX_THREADS_PER_BLOCK
    case 2: // MAX_BLOCK_DIM_X
    case 3:*value=1024;break;           // MAX_BLOCK_DIM_Y
    case 4:*value=64;break;             // MAX_BLOCK_DIM_Z
    case 5:*value=1<<27;break;          // MAX_GRID_DIM_X, capped by total lanes
    case 6: // MAX_GRID_DIM_Y
    case 7:*value=65535;break;          // MAX_GRID_DIM_Z
    case 8:*value=MAX_SHARED;break;     // MAX_SHARED_MEMORY_PER_BLOCK
    case 10:*value=32;break;            // WARP_SIZE used by %laneid and %warpsize
    case 17:*value=1;break;             // KERNEL_EXEC_TIMEOUT
    case 9:  // TOTAL_CONSTANT_MEMORY
    case 15: // GPU_OVERLAP
    case 19: // CAN_MAP_HOST_MEMORY
    case 31: // CONCURRENT_KERNELS
    case 40: // ASYNC_ENGINE_COUNT
    case 41: // UNIFIED_ADDRESSING
    case 83: // MANAGED_MEMORY
        *value=0;break;
    default:return UNSUPPORTED;
    }
    return OK;
}
int cuDeviceTotalMem_v2(size_t *bytes,int device) {
    INIT_CHECK();if(!bytes)return INVALID;if(device)return BAD_DEVICE;
    *bytes=MAX_BYTES;return OK;
}
int cuCtxCreate_v2(void **ctx,unsigned flags,int device) {
    INIT_CHECK();if(!ctx)return INVALID;if(flags||context)return UNSUPPORTED;
    if(device)return BAD_DEVICE;
    int status=simple(CREATE_CTX);
    if(status==OK)*ctx=context=(void*)(++serial);
    return status;
}
int cuCtxDestroy_v2(void *ctx) {
    CTX_CHECK();if(ctx!=context)return BAD_CONTEXT;
    int status=simple(DESTROY_CTX);
    release_all();return status;
}
int cuCtxGetCurrent(void **ctx) {INIT_CHECK();if(!ctx)return INVALID;*ctx=context;return OK;}
int cuCtxGetDevice(int *device) {CTX_CHECK();if(!device)return INVALID;*device=0;return OK;}
int cuCtxGetFlags(unsigned *flags) {
    CTX_CHECK();if(!flags)return INVALID;
    *flags=0; // cuCtxCreate_v2 accepts only the default flags.
    return OK;
}
int cuCtxSynchronize(void){CTX_CHECK();return OK;}
int cuStreamSynchronize(void *stream){CTX_CHECK();return stream?UNSUPPORTED:OK;}

// A module or function handle is a non-dereferenceable integer token.
static uint32_t *module_slot(void *m) {
    if(!m)return NULL;
    for(unsigned i=0;i<MAX_MODULES;i++)if(modules[i]==(uintptr_t)m)return &modules[i];
    return NULL;
}
static int load_image(void **mod,const void *image,size_t len) {
    if(!len||len>MAX_TEXT)return BAD_MODULE;
    unsigned i=0;
    while(i<MAX_MODULES&&modules[i])i++;
    if(i==MAX_MODULES)return NOMEM;
    uint32_t token=0;
    int status=rpc((struct header){.op=LOAD_MOD,.size=(uint32_t)len},image,&token,sizeof token);
    if(status!=OK)return status;
    if(!token)return INTERNAL;
    modules[i]=token;
    *mod=(void*)(uintptr_t)token;
    return OK;
}
int cuModuleLoadData(void **mod,const void *image) {
    CTX_CHECK();if(!mod||!image)return INVALID;
    const unsigned char *s=image;
    if(!s[0])return BAD_MODULE;
    if(s[0]==(WRAPPER_MAGIC&255)&&magic32(s)==WRAPPER_MAGIC){
        uint32_t version=magic32(s+4);
        if(version!=1&&version!=2)return UNSUPPORTED;
        memcpy(&s,s+8,sizeof s);
        if(!s||magic32(s)!=FAT_MAGIC)return BAD_MODULE;
    }
    if(s[0]==0x7f || s[0]==(FAT_MAGIC&255)){
        if(magic32(s)==ELF_MAGIC||magic32(s)==FAT_MAGIC){
            size_t n=0;int rc=image_size(s,&n);
            return rc?rc:load_image(mod,s,n);
        }
    }
    if(s[0]>=127||(s[0]<32&&s[0]!='\r'&&s[0]!='\t'&&s[0]!='\n'&&s[0]!='\f'))return BAD_MODULE;
    size_t n=strnlen((const char *)s,(2u<<20)+1);
    if(n>(2u<<20))return BAD_MODULE;
    return load_image(mod,s,n);
}
int cuModuleLoadFatBinary(void **mod,const void *image){
    CTX_CHECK();if(!mod||!image)return INVALID;
    if(magic32(image)!=FAT_MAGIC&&magic32(image)!=WRAPPER_MAGIC)return BAD_MODULE;
    return cuModuleLoadData(mod,image);
}
int cuModuleLoadDataEx(void **mod,const void *image,unsigned n,int *options,void **values) {
    (void)options;(void)values;
    if(n)return UNSUPPORTED;
    return cuModuleLoadData(mod,image);
}
int cuModuleLoad(void **mod,const char *path) {
    CTX_CHECK();if(!mod||!path)return INVALID;
    int file=open(path,O_RDONLY|O_NONBLOCK|O_CLOEXEC);
    if(file<0)return 301;
    struct stat st;
    if(fstat(file,&st)||!S_ISREG(st.st_mode)||st.st_size<=0||st.st_size>MAX_TEXT+1){
        close(file);return BAD_MODULE;
    }
    size_t n=(size_t)st.st_size;
    char *buf=malloc(n);
    if(!buf){close(file);return NOMEM;}
    size_t pos=0;
    while(pos<n){
        ssize_t r=read(file,buf+pos,n-pos);
        if(r<0&&errno==EINTR)continue;
        if(r<=0)break;
        pos+=(size_t)r;
    }
    close(file);
    bool binary=pos>=4&&(magic32(buf)==FAT_MAGIC||magic32(buf)==ELF_MAGIC);
    if(pos==n&&!binary&&n&&buf[n-1]==0){n--;pos--;}
    int status=pos==n&&(binary||!memchr(buf,0,n))?load_image(mod,buf,n):BAD_MODULE;
    free(buf);
    return status;
}
int cuModuleUnload(void *m) {
    CTX_CHECK();
    uint32_t *token=module_slot(m);
    if(!token)return BAD_HANDLE;
    int status=rpc((struct header){.op=UNLOAD_MOD,.handle=*token},NULL,NULL,0);
    if(status==OK){
        for(unsigned i=0;i<MAX_FUNCTIONS;i++)
            if(functions[i].module==*token)functions[i]=(struct function_info){0};
        *token=0;
    }
    return status;
}
int cuModuleGetFunction(void **fn,void *m,const char *name) {
    CTX_CHECK();
    uint32_t *token=module_slot(m);
    if(!token)return BAD_HANDLE;
    if(!fn||!name)return INVALID;
    size_t n=strnlen(name,MAX_NAME+1);
    if(!n||n>MAX_NAME)return INVALID;
    struct signature sig;
    int status=rpc((struct header){.op=GET_FN,.size=(uint32_t)n,.handle=*token},name,&sig,sizeof sig);
    if(status)return status;
    if(!sig.handle||sig.count>MAX_PARAMS)return INTERNAL;
    for(uint32_t i=0;i<sig.count;i++)if(!scalar_width(sig.widths[i]))return INTERNAL;
    unsigned free_slot=MAX_FUNCTIONS;
    for(unsigned i=0;i<MAX_FUNCTIONS;i++){
        if(functions[i].sig.handle==sig.handle){free_slot=i;break;}
        if(!functions[i].module)free_slot=i;
    }
    if(free_slot==MAX_FUNCTIONS)return NOMEM;
    functions[free_slot]=(struct function_info){*token,sig};
    *fn=(void*)(uintptr_t)sig.handle;
    return OK;
}

int cuMemAlloc_v2(uint64_t *p,size_t n) {
    CTX_CHECK();if(!p||!n)return INVALID;
    if(n>MAX_BYTES)return NOMEM;
    return rpc((struct header){.op=MALLOC_DEV,.length=(uint32_t)n},NULL,p,sizeof(*p));
}
int cuMemFree_v2(uint64_t p) {
    CTX_CHECK();
    return rpc((struct header){.op=FREE_DEV,.dst=p},NULL,NULL,0);
}
int cuMemGetInfo_v2(size_t *avail,size_t *total) {
    CTX_CHECK();if(!avail||!total)return INVALID;
    int status=rpc((struct header){.op=MEMINFO},NULL,avail,sizeof(*avail));
    if(!status)*total=MAX_BYTES;
    return status;
}
int cuMemcpyHtoD_v2(uint64_t d,const void *src,size_t n) {
    CTX_CHECK();if(!n)return OK;
    if(n>MAX_BYTES||!src)return INVALID;
    return rpc((struct header){.op=HTOD,.dst=d,.size=(uint32_t)n},src,NULL,0);
}
int cuMemcpyDtoH_v2(void *dst,uint64_t s,size_t n) {
    CTX_CHECK();if(!n)return OK;
    if(n>MAX_BYTES||!dst)return INVALID;
    return rpc((struct header){.op=DTOH,.src=s,.length=(uint32_t)n},NULL,dst,n);
}
int cuMemcpyDtoD_v2(uint64_t d,uint64_t s,size_t n) {
    CTX_CHECK();if(!n)return OK;
    if(n>MAX_BYTES)return INVALID;
    return rpc((struct header){.op=DTOD,.dst=d,.src=s,.length=(uint32_t)n},NULL,NULL,0);
}
static int set_device(uint64_t d,uint32_t value,size_t n,uint32_t width) {
    CTX_CHECK();if(!n)return OK;
    if(n>MAX_BYTES/width||d%width)return INVALID;
    return rpc((struct header){.op=SET_DEV,.dst=d,.src=value,.length=(uint32_t)n*width,
                              .element=width},NULL,NULL,0);
}
int cuMemsetD8_v2(uint64_t d,uint8_t v,size_t n){return set_device(d,v,n,1);}
int cuMemsetD16_v2(uint64_t d,uint16_t v,size_t n){return set_device(d,v,n,2);}
int cuMemsetD32_v2(uint64_t d,uint32_t v,size_t n){return set_device(d,v,n,4);}

static const struct signature *function_signature(void *f) {
    if(f)for(unsigned i=0;i<MAX_FUNCTIONS;i++)
        if(functions[i].sig.handle==(uintptr_t)f)return &functions[i].sig;
    return NULL;
}
// Keep parameter queries and packed launches on the same scalar ABI.
static size_t parameter_offset(size_t end,size_t width) {
    return (end+width-1)&~(width-1);
}
int cuFuncGetParamCount(void *f,size_t *count) {
    CTX_CHECK();
    const struct signature *sig=function_signature(f);
    if(!sig)return BAD_HANDLE;
    if(!count)return INVALID;
    *count=sig->count;
    return OK;
}
int cuFuncGetParamInfo(void *f,size_t index,size_t *offset,size_t *size) {
    CTX_CHECK();
    const struct signature *sig=function_signature(f);
    if(!sig)return BAD_HANDLE;
    if(index>=sig->count||!offset)return INVALID;
    size_t end=0;
    for(size_t i=0;i<index;i++){
        size_t w=sig->widths[i];
        end=parameter_offset(end,w)+w;
    }
    *offset=parameter_offset(end,sig->widths[index]);
    if(size)*size=sig->widths[index];
    return OK;
}

// CUDA packed launch buffers use natural alignment for scalar PTX parameters.
static int launch_arguments(const struct signature *sig,void **args,void **extra,uint64_t *values) {
    if(args&&extra)return INVALID;
    if(!extra){
        if(sig->count&&!args)return INVALID;
        for(uint32_t i=0;i<sig->count;i++){
            if(!args[i])return INVALID;
            memcpy(&values[i],args[i],sig->widths[i]);
        }
        return OK;
    }
    const unsigned char *packed=NULL;
    size_t length=0;
    bool have_buffer=false,have_length=false;
    // POINTER=1, SIZE=2, END=0. Other extra options are unsupported.
    for(unsigned i=0;extra[i];i+=2){
        if(i>=4)return INVALID;
        if((uintptr_t)extra[i]==1){
            if(have_buffer)return INVALID;
            have_buffer=true;packed=extra[i+1];
        }else if((uintptr_t)extra[i]==2){
            if(have_length||!extra[i+1])return INVALID;
            have_length=true;memcpy(&length,extra[i+1],sizeof(length));
        }else return UNSUPPORTED;
    }
    if((!have_buffer||!have_length||!packed)&&sig->count)return INVALID;
    if(length>MAX_PARAMS*8u)return INVALID;
    size_t off=0;
    for(uint32_t i=0;i<sig->count;i++){
        size_t w=sig->widths[i];
        off=parameter_offset(off,w);
        if(off>length||w>length-off)return INVALID;
        memcpy(&values[i],packed+off,w);
        off+=w;
    }
    return OK;
}
int cuLaunchKernel(void *f,unsigned gx,unsigned gy,unsigned gz,unsigned bx,unsigned by,
                   unsigned bz,unsigned shared,void *stream,void **args,void **extra) {
    CTX_CHECK();
    const struct signature *sig=function_signature(f);
    if(!sig)return BAD_HANDLE;
    if(stream)return UNSUPPORTED;
    struct invocation inv={.grid={gx,gy,gz},.block={bx,by,bz},.shared=shared,.count=sig->count};
    if(!valid_shape(&inv))return INVALID;
    int status=launch_arguments(sig,args,extra,inv.args);
    if(status)return status;
    return rpc((struct header){.op=LAUNCH,.handle=sig->handle,.size=INV_SIZE(inv.count)},&inv,NULL,0);
}

struct error_pair { int value; const char *name,*description; };
static const struct error_pair errors[]={
    {OK,"CUDA_SUCCESS","success"},{INVALID,"CUDA_ERROR_INVALID_VALUE","invalid argument"},
    {NOMEM,"CUDA_ERROR_OUT_OF_MEMORY","adapter allocation or resource limit"},
    {NOT_INIT,"CUDA_ERROR_NOT_INITIALIZED","driver not initialized on this thread"},
    {NO_DEVICE,"CUDA_ERROR_NO_DEVICE","no virtual compute endpoint"},
    {BAD_DEVICE,"CUDA_ERROR_INVALID_DEVICE","unknown device"},
    {BAD_MODULE,"CUDA_ERROR_INVALID_IMAGE","invalid or unsupported image"},
    {BAD_CONTEXT,"CUDA_ERROR_INVALID_CONTEXT","invalid context"},
    {218,"CUDA_ERROR_INVALID_PTX","invalid PTX"},{301,"CUDA_ERROR_FILE_NOT_FOUND","file not found"},
    {BAD_HANDLE,"CUDA_ERROR_INVALID_HANDLE","invalid handle"},
    {NOT_FOUND,"CUDA_ERROR_NOT_FOUND","entry not found"},
    {700,"CUDA_ERROR_ILLEGAL_ADDRESS","invalid device address"},
    {701,"CUDA_ERROR_LAUNCH_OUT_OF_RESOURCES","launch resources exceeded"},
    {702,"CUDA_ERROR_LAUNCH_TIMEOUT","launch timeout"},
    {716,"CUDA_ERROR_MISALIGNED_ADDRESS","misaligned device address"},
    {719,"CUDA_ERROR_LAUNCH_FAILED","kernel execution failed"},
    {UNSUPPORTED,"CUDA_ERROR_NOT_SUPPORTED","unsupported adapter feature"},
    {INTERNAL,"CUDA_ERROR_UNKNOWN","transport or internal error"}
};
static int error_info(int code,const char **value,bool name) {
    if(!value)return INVALID;
    *value=NULL;
    for(size_t i=0;i<sizeof errors/sizeof errors[0];i++)if(errors[i].value==code){
        *value=name?errors[i].name:errors[i].description;return OK;
    }
    return INVALID;
}
int cuGetErrorName(int code,const char **name){return error_info(code,name,true);}
int cuGetErrorString(int code,const char **desc){return error_info(code,desc,false);}
