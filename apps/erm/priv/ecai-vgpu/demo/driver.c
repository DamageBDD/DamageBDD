// SPDX-License-Identifier: Apache-2.0
// Guest side. Only standard CUDA Driver API symbols cross this boundary.
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "game.h"

typedef int CUdevice;
typedef struct CUctx_st *CUcontext;
typedef struct CUmod_st *CUmodule;
typedef struct CUfunc_st *CUfunction;
typedef struct CUstream_st *CUstream;
typedef unsigned long long CUdeviceptr;
typedef int CUresult;
typedef struct {
    CUresult (*cuInit)(unsigned);
    CUresult (*cuDeviceGetCount)(int *);
    CUresult (*cuDeviceGet)(CUdevice *,int);
    CUresult (*cuDeviceGetName)(char *,int,CUdevice);
    CUresult (*cuCtxCreate_v2)(CUcontext *,unsigned,CUdevice);
    CUresult (*cuCtxDestroy_v2)(CUcontext);
    CUresult (*cuModuleLoadData)(CUmodule *,const void *);
    CUresult (*cuModuleGetFunction)(CUfunction *,CUmodule,const char *);
    CUresult (*cuMemAlloc_v2)(CUdeviceptr *,size_t);
    CUresult (*cuMemcpyHtoD_v2)(CUdeviceptr,const void *,size_t);
    CUresult (*cuLaunchKernel)(CUfunction,unsigned,unsigned,unsigned,
                              unsigned,unsigned,unsigned,unsigned,CUstream,void **,void **);
    CUresult (*cuCtxSynchronize)(void);
    CUresult (*cuMemcpyDtoH_v2)(void *,CUdeviceptr,size_t);
    CUresult (*cuMemFree_v2)(CUdeviceptr);
    CUresult (*cuModuleUnload)(CUmodule);
} Driver;

unsigned int lightfield[FIELD*FIELD];
_Static_assert(sizeof(unsigned int)==4 && sizeof(CUdeviceptr)==8,"Requires 32-bit outputs and 64-bit CUDA addresses");
_Static_assert(FIELD==800,"The fixture uses an 800 by 800 lightmap");

static int status(const char *operation,CUresult result) {
    if(result)fprintf(stderr,"%s returned CUDA error %d\n",operation,result);
    return result==0;
}
#define LOAD(name) do { \
    api.name=dlsym(library,#name); \
    if(!api.name){fprintf(stderr,"Missing driver function %s\n",#name);goto done;} \
} while(0)
#define CHECK(name,...) do { \
    if(!status(#name,api.name(__VA_ARGS__))) goto done; \
} while(0)

int load_lightfield(void) {
    static char source[65536];
    FILE *ptx=fopen("lighting.ptx","rb");
    if(!ptx){perror("lighting.ptx");return 0;}
    size_t n=fread(source,1,sizeof source,ptx);
    int valid=!ferror(ptx)&&n>0&&n<sizeof source&&!memchr(source,0,n);
    fclose(ptx);
    if(!valid){fprintf(stderr,"Expected nonempty PTX text under 64 KiB\n");return 0;}
    source[n]=0;
    if(light_count!=34){fprintf(stderr,"Unexpected emitter count\n");return 0;}

    Driver api={0};
    int devices=0,ok=0;
    char name[256]={0};
    CUdevice dev=0;
    CUcontext ctx=NULL;
    CUmodule module=NULL;
    CUfunction kernel=NULL;
    CUdeviceptr out=0,in=0;
    uint32_t count=(uint32_t)light_count,width=FIELD,height=FIELD;
    int32_t lights[LIGHTS][4];
    for(int i=0;i<light_count;i++) {
        lights[i][0]=lx[i];lights[i][1]=ly[i];
        lights[i][2]=radius[i];lights[i][3]=tone[i];
    }
    size_t bytes=count*sizeof lights[0];
    void *args[]={&out,&in,&count,&width,&height};
    void *library=dlopen("libcuda.so.1",RTLD_NOW|RTLD_LOCAL);
    if(!library){fprintf(stderr,"%s\n",dlerror());return 0;}
    LOAD(cuInit);LOAD(cuDeviceGetCount);LOAD(cuDeviceGet);LOAD(cuDeviceGetName);
    LOAD(cuCtxCreate_v2);LOAD(cuCtxDestroy_v2);LOAD(cuModuleLoadData);
    LOAD(cuModuleGetFunction);LOAD(cuMemAlloc_v2);LOAD(cuMemcpyHtoD_v2);
    LOAD(cuLaunchKernel);LOAD(cuCtxSynchronize);LOAD(cuMemcpyDtoH_v2);
    LOAD(cuMemFree_v2);LOAD(cuModuleUnload);

    CHECK(cuInit,0);
    CHECK(cuDeviceGetCount,&devices);
    if(devices<1){fprintf(stderr,"No compute device found\n");goto done;}
    CHECK(cuDeviceGet,&dev,0);
    CHECK(cuDeviceGetName,name,(int)sizeof name-1,dev);
    fprintf(stderr,"Guest compute device 0 = %s\n",name);
    CHECK(cuCtxCreate_v2,&ctx,0,dev);
    CHECK(cuModuleLoadData,&module,source);
    CHECK(cuModuleGetFunction,&kernel,module,"rift_light");
    CHECK(cuMemAlloc_v2,&out,sizeof lightfield);
    CHECK(cuMemAlloc_v2,&in,bytes);
    CHECK(cuMemcpyHtoD_v2,in,lights,bytes);
    CHECK(cuLaunchKernel,kernel,2500,1,1,256,1,1,0,NULL,args,NULL);
    CHECK(cuCtxSynchronize);
    CHECK(cuMemcpyDtoH_v2,lightfield,out,sizeof lightfield);
    ok=1;
done:
    if(in)ok&=status("cuMemFree_v2",api.cuMemFree_v2(in));
    if(out)ok&=status("cuMemFree_v2",api.cuMemFree_v2(out));
    if(module)ok&=status("cuModuleUnload",api.cuModuleUnload(module));
    if(ctx)ok&=status("cuCtxDestroy_v2",api.cuCtxDestroy_v2(ctx));
    dlclose(library);
    return ok;
}
