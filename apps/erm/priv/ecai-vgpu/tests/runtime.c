// SPDX-License-Identifier: Apache-2.0
// Independent Linux Runtime ABI consumer. No private driver headers or calls.
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef struct {unsigned x,y,z;} dim3;
extern void **__cudaRegisterFatBinary(void *);
extern void __cudaRegisterFatBinaryEnd(void **);
extern void __cudaUnregisterFatBinary(void **);
extern void __cudaRegisterFunction(void **,const char *,char *,const char *,int,
                                   void *,void *,void *,void *,int *);
extern unsigned __cudaPushCallConfiguration(dim3,dim3,size_t,void *);
extern int __cudaPopCallConfiguration(dim3 *,dim3 *,size_t *,void *);
extern int cudaGetDeviceCount(int *), cudaSetDevice(int), cudaGetDevice(int *);
extern int cudaDeviceGetAttribute(int *,int,int), cudaGetDeviceFlags(unsigned *);
extern int cudaDeviceSynchronize(void), cudaDeviceReset(void);
extern int cudaStreamCreateWithFlags(void **,unsigned),cudaStreamGetFlags(void *,unsigned *);
extern int cudaStreamSynchronize(void *),cudaStreamDestroy(void *),cudaStreamQuery(void *);
extern int cudaStreamWaitEvent(void *,void *,unsigned);
extern int cudaEventCreate(void **),cudaEventRecord(void *,void *),cudaEventDestroy(void *);
extern int cudaEventSynchronize(void *),cudaEventElapsedTime(float *,void *,void *);
extern int cudaMalloc(void **,size_t), cudaFree(void *), cudaMemGetInfo(size_t *,size_t *);
extern int cudaMallocPitch(void **,size_t *,size_t,size_t);
extern int cudaMemset2DAsync(void *,size_t,int,size_t,size_t,void *);
extern int cudaMemcpy2DAsync(void *,size_t,const void *,size_t,size_t,size_t,int,void *);
extern int cudaMemsetAsync(void *,int,size_t,void *);
extern int cudaMemcpy(void *,const void *,size_t,int);
extern int cudaMemcpyAsync(void *,const void *,size_t,int,void *);
extern int cudaGetLastError(void),cudaPeekAtLastError(void);
extern const char *cudaGetErrorName(int),*cudaGetErrorString(int);
extern int cudaLaunchKernel(const void *,dim3,dim3,void **,size_t,void *);
struct Extended {dim3 grid,block;size_t shared;void *stream,*attrs;unsigned count;};
extern int cudaLaunchKernelExC(const struct Extended *,const void *,void **);
extern int cudaConfigureCall(dim3,dim3,size_t,void *);
extern int cudaSetupArgument(const void *,size_t,size_t),cudaLaunch(const void *);
#define CALL(x) do {int rc=(x); if(rc){fprintf(stderr,"%s failed, %d %s\n",#x,rc,cudaGetErrorString(rc));exit(1);}} while(0)

// Reproduce the host-side constructor pattern with a synthetic linked image.
static const unsigned char image[] __attribute__((section(".nv_fatbin"),aligned(8)))={
#include "runtime_image.inc"
};
static struct Wrapper {uint32_t magic,version;const void *data,*aux;} wrapper
    __attribute__((section(".nvFatBinSegment")))={0x466243b1u,1,image,NULL};
static void **handle;
static void host_stub(void){}
static void nonexistent(void){}
__attribute__((constructor)) static void startup(void){
    handle=__cudaRegisterFatBinary(&wrapper);
    assert(handle);
    __cudaRegisterFunction(handle,(const char *)host_stub,"voxel_id","voxel_id",-1,
                           NULL,NULL,NULL,NULL,NULL);
    __cudaRegisterFatBinaryEnd(handle);
}
__attribute__((destructor)) static void shutdown_runtime(void){
    if(handle)__cudaUnregisterFatBinary(handle);
}
static void exercise(void){
    void *stream,*start,*stop,*output,*temp;
    unsigned flags;
    size_t avail,total;
    CALL(cudaStreamCreateWithFlags(&stream,1));
    CALL(cudaStreamGetFlags(stream,&flags));
    assert(flags==1);
    CALL(cudaEventCreate(&start));
    CALL(cudaEventCreate(&stop));
    enum {n=19};
    unsigned values[n+1]={0},result[n+1]={0};
    values[n]=0xfeedface;
    CALL(cudaMalloc(&output,sizeof values));
    CALL(cudaMalloc(&temp,sizeof values));
    CALL(cudaMemGetInfo(&avail,&total));
    assert(avail+2*sizeof values==total);
    CALL(cudaMemcpyAsync(temp,values,sizeof values,1,stream));
    CALL(cudaMemcpy(output,temp,sizeof values,3));
    CALL(cudaMemsetAsync(output,0xff,n*4,stream));

    unsigned w=n,h=1,d=1,mask=97;
    dim3 grid={3,1,1},block={8,1,1},g,b;
    void *args[]={&w,&output,&h,&d,&mask};
    size_t shared;
    void *s;
    CALL(__cudaPushCallConfiguration(grid,block,0,stream));
    CALL(__cudaPopCallConfiguration(&g,&b,&shared,&s));
    assert(g.x==3&&b.x==8&&!shared&&s==stream);
    CALL(cudaEventRecord(start,s));
    CALL(cudaLaunchKernel(host_stub,g,b,args,shared,s));
    CALL(cudaEventRecord(stop,s));
    CALL(cudaEventSynchronize(stop));
    CALL(cudaStreamWaitEvent(NULL,stop,0));
    float elapsed=-1;
    CALL(cudaEventElapsedTime(&elapsed,start,stop));
    assert(elapsed>=0);
    CALL(cudaMemcpyAsync(result,output,sizeof result,2,s));
    CALL(cudaStreamSynchronize(s));
    for(unsigned i=0;i<n;i++)assert(result[i]==(i^mask)+1);
    assert(result[n]==values[n]);
    struct Extended cfg={grid,block,0,s,NULL,0};
    mask=71;
    CALL(cudaLaunchKernelExC(&cfg,host_stub,args));
    CALL(cudaMemcpy(result,output,sizeof result,2));
    for(unsigned i=0;i<n;i++)assert(result[i]==(i^mask)+1);
    assert(result[n]==values[n]);
    cfg.count=1;
    assert(cudaLaunchKernelExC(&cfg,host_stub,args)==801);
    assert(cudaGetLastError()==801);
    // Exercise the pre-CUDA-9 ABI including 4 bytes of alignment padding.
    mask=37;
    CALL(cudaConfigureCall(grid,block,0,s));
    CALL(cudaSetupArgument(&w,4,0));
    CALL(cudaSetupArgument(&output,8,8));
    CALL(cudaSetupArgument(&h,4,16));
    CALL(cudaSetupArgument(&d,4,20));
    CALL(cudaSetupArgument(&mask,4,24));
    CALL(cudaLaunch(host_stub));
    CALL(cudaDeviceSynchronize());
    CALL(cudaMemcpy(result,output,sizeof result,2));
    for(unsigned i=0;i<n;i++)assert(result[i]==(i^mask)+1);
    assert(result[n]==values[n]);

    CALL(cudaConfigureCall(grid,block,0,s));
    CALL(cudaSetupArgument(&mask,4,24));
    assert(cudaLaunch(host_stub)==1); // The other parameters are missing.
    assert(cudaGetLastError()==1);
    assert(cudaLaunchKernel(nonexistent,g,b,args,0,s)==98);
    assert(cudaPeekAtLastError()==98&&cudaGetLastError()==98&&!cudaPeekAtLastError());
    assert(strcmp(cudaGetErrorName(98),"cudaErrorInvalidDeviceFunction")==0);
    CALL(cudaEventDestroy(stop));
    CALL(cudaEventDestroy(start));
    size_t pitch;
    unsigned char rows[5][12], copied[5][16];
    memset(rows,0x37,sizeof rows);
    memset(copied,0,sizeof copied);
    void *plane;
    CALL(cudaMallocPitch(&plane,&pitch,9,5));
    assert(pitch>=9);
    CALL(cudaMemcpy2DAsync(plane,pitch,rows,12,9,5,1,s));
    CALL(cudaMemset2DAsync(plane,pitch,0xba,4,5,s));
    CALL(cudaMemcpy2DAsync(copied,16,plane,pitch,9,5,2,s));
    CALL(cudaStreamSynchronize(s));
    for(unsigned y=0;y<5;y++)for(unsigned x=0;x<16;x++)
        assert(copied[y][x]==(x<4?0xba:x<9?0x37:0));
    assert(cudaMemcpy2DAsync(copied,8,plane,pitch,9,5,2,s)==1);
    assert(cudaGetLastError()==1);
    CALL(cudaFree(plane));
    CALL(cudaStreamDestroy(s));
    assert(cudaStreamQuery(s)==400);
    assert(cudaGetLastError()==400);
    CALL(cudaFree(output));
    CALL(cudaFree(temp));
    CALL(cudaEventCreate(&start));
    CALL(cudaDeviceReset());
    assert(cudaEventSynchronize(start)==400);
    assert(cudaGetLastError()==400);
}
int main(void){
    extern int cudaRuntimeGetVersion(int *); int abi=0; CALL(cudaRuntimeGetVersion(&abi)); assert(abi==EXPECTED_ABI);
    int n;
    unsigned flags;
    CALL(cudaGetDeviceCount(&n));
    assert(n==1);
    CALL(cudaSetDevice(0));
    CALL(cudaGetDevice(&n));
    assert(n==0);
    CALL(cudaGetDeviceFlags(&flags));
    assert(!flags);
    CALL(cudaDeviceGetAttribute(&n,10,0));
    assert(n==32);
    exercise();
    exercise(); // Same linked image must reload after device reset.
    __cudaUnregisterFatBinary(handle);
    handle=NULL;
    dim3 one={1,1,1};
    assert(cudaLaunchKernel(host_stub,one,one,NULL,0,NULL)==98);
    CALL(cudaDeviceReset());
    puts("Dynamic Runtime ABI passed constructor registration, modern and legacy launches, pitched copies, streams, events, reset and unload");
    return 0;
}
