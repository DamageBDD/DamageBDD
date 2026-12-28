// Same OpenGL buffer workflow, this time through a registered SASS-only
// fatbinary and the runtime API. All kernel arguments use the public ABI.
typedef struct {unsigned x,y,z;} Dim3;
extern void **__cudaRegisterFatBinary(void *);
extern void __cudaRegisterFatBinaryEnd(void **);
extern void __cudaUnregisterFatBinary(void **);
extern void __cudaRegisterFunction(void **,const char *,char *,const char *,int,
                                   void *,void *,void *,void *,int *);
extern int cudaLaunchKernel(const void *,Dim3,Dim3,void **,size_t,void *);
static void vertex_stub(void){}
static const unsigned char image[] __attribute__((section(".nv_fatbin"),aligned(8)))={
#include "vertex_image.inc"
};
static struct {uint32_t magic,version;const void *data,*aux;} image_wrapper
    __attribute__((section(".nvFatBinSegment")))={0x466243b1u,1,image,NULL};
static void launch_vertex(void *addr) {
    void **handle=__cudaRegisterFatBinary(&image_wrapper);
    CHECK(handle);
    __cudaRegisterFunction(handle,(const char *)vertex_stub,"double_xy","double_xy",-1,
                           NULL,NULL,NULL,NULL,NULL);
    __cudaRegisterFatBinaryEnd(handle);
    unsigned n=6;
    void *args[]={&addr,&addr,&addr,&n};
    Dim3 grid={1,1,1},block={32,1,1};
    CALL(cudaLaunchKernel((const void *)vertex_stub,grid,block,args,0,NULL));
    __cudaUnregisterFatBinary(handle);
}
