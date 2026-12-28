// SPDX-License-Identifier: Apache-2.0
// Headless, desktop OpenGL test. Link directly to the Mesa/GLVND runtime
// sonames. Only the small ABI subset used below needs to be declared.
#include <dlfcn.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void *eglGetDisplay(void *);
extern unsigned eglInitialize(void *,int *,int *);
extern const char *eglQueryString(void *,int);
extern unsigned eglBindAPI(unsigned);
extern unsigned eglChooseConfig(void *,const int *,void **,int,int *);
extern void *eglCreatePbufferSurface(void *,void *,const int *);
extern void *eglCreateContext(void *,void *,void *,const int *);
extern unsigned eglMakeCurrent(void *,void *,void *,void *);
extern unsigned eglDestroyContext(void *,void *);
extern unsigned eglDestroySurface(void *,void *);
extern unsigned eglTerminate(void *);
extern const unsigned char *glGetString(unsigned);
extern unsigned glGetError(void);
extern void glGetIntegerv(unsigned,int *);
extern void glGenBuffers(int,unsigned *);
extern void glBindBuffer(unsigned,unsigned);
extern void glDeleteBuffers(int,const unsigned *);
extern void glBufferData(unsigned,ptrdiff_t,const void *,unsigned);
extern void glGetBufferSubData(unsigned,ptrdiff_t,ptrdiff_t,void *);
extern void glViewport(int,int,int,int);
extern void glClearColor(float,float,float,float);
extern void glClear(unsigned);
extern void glColor3f(float,float,float);
extern void glEnableClientState(unsigned);
extern void glVertexPointer(int,unsigned,int,const void *);
extern void glDrawArrays(unsigned,int,int);
extern void glReadPixels(int,int,int,int,unsigned,unsigned,void *);

#define CHECK(test) do {if (!(test)) {fprintf(stderr,"gl-test line %d failed: %s\n",__LINE__,#test);exit(1);}} while (0)
#define CALL(expr) do {int rc_=(expr);if(rc_){fprintf(stderr,"gl-test line %d failed: %s (%d)\n",__LINE__,#expr,rc_);exit(1);}} while (0)
#define LOAD(lib,name,...) int (*name)(__VA_ARGS__)=dlsym(lib,#name);CHECK(name)
enum { ARRAY=0x8892, BINDING=0x8894, DYNAMIC_DRAW=0x88e8, NONE=0x3038 };
static const char ptx[]=
    ".version 7.0\n.target sm_75\n.address_size 64\n"
    ".visible .entry scale_xy(.param .u64 vertices) {\n"
    ".reg .b64 %rd<3>; .reg .b32 %r<1>; .reg .f32 %f<2>;\n"
    "ld.param.u64 %rd0,[vertices]; mov.u32 %r0,%tid.x;\n"
    "mul.wide.u32 %rd1,%r0,4; add.u64 %rd2,%rd0,%rd1;\n"
    "ld.global.f32 %f0,[%rd2]; add.rn.f32 %f1,%f0,%f0;\n"
    "st.global.f32 [%rd2],%f1; ret; }\n";

static int draw(unsigned vbo) {
    glBindBuffer(ARRAY,vbo);
    glViewport(0,0,64,64);
    glClearColor(0,0,0,1);glClear(0x4000);
    glColor3f(1,1,1);
    glEnableClientState(0x8074); // GL_VERTEX_ARRAY
    glVertexPointer(2,0x1406,0,NULL);
    glDrawArrays(4,0,3);
    unsigned char rgba[64][64][4];
    glReadPixels(0,0,64,64,0x1908,0x1401,rgba);
    CHECK(!glGetError());
    // Pixel centres against the analytically doubled triangle with vertices
    // (8,8), (56,8), (32,56). No pixel centre sits exactly on an edge.
    int lit=0;
    for (int y=0;y<64;y++) for(int x=0;x<64;x++) {
        int inside=y>=8 && y<56-abs(2*x+1-64);
        for (int c=0;c<3;c++) CHECK(rgba[y][x][c]==(inside?255:0));
        lit+=inside;
    }
    return lit;
}
#include "gl_sass.inc"
int main(void) {
    void *d=eglGetDisplay(NULL),*config=NULL;
    int n=0;
    CHECK(d && eglInitialize(d,NULL,NULL));
    CHECK(eglBindAPI(0x30a2)); // EGL_OPENGL_API
    const int attrs[]={0x3033,1,0x3040,8,0x3024,8,0x3023,8,0x3022,8,0x3031,0,NONE};
    CHECK(eglChooseConfig(d,attrs,&config,1,&n) && n==1);
    const int dims[]={0x3057,64,0x3056,64,NONE};
    void *surface=eglCreatePbufferSurface(d,config,dims);
    void *ctx=eglCreateContext(d,config,NULL,NULL);
    CHECK(surface && ctx && eglMakeCurrent(d,surface,surface,ctx));
    const char *egl_vendor=eglQueryString(d,0x3053); // EGL_VENDOR
    const char *gl_vendor=(const char *)glGetString(0x1f00); // GL_VENDOR
    const char *renderer=(const char *)glGetString(0x1f01); // GL_RENDERER
    fprintf(stderr,"EGL vendor: %s | OpenGL vendor: %s | OpenGL renderer: %s\n",
            egl_vendor ? egl_vendor : "(null)", gl_vendor ? gl_vendor : "(null)",
            renderer ? renderer : "(null)");
    CHECK(renderer && strstr(renderer,"llvmpipe"));
    void *drv=dlopen("libcuda.so.1",RTLD_NOW|RTLD_LOCAL);
    if (!drv) {fprintf(stderr,"%s\n",dlerror());return 1;}
    void *rt=dlopen("libcudart.so.12",RTLD_NOW|RTLD_LOCAL);
    if (!rt) {fprintf(stderr,"%s\n",dlerror());return 1;}
    LOAD(drv,cuModuleLoadData,void **,const void *);
    LOAD(drv,cuModuleGetFunction,void **,void *,const char *);
    LOAD(drv,cuModuleUnload,void *);
    LOAD(drv,cuLaunchKernel,void *,unsigned,unsigned,unsigned,unsigned,unsigned,unsigned,unsigned,void *,void **,void **);
    LOAD(rt,cudaGLGetDevices,unsigned *,int *,unsigned,int);
    LOAD(rt,cudaGraphicsGLRegisterBuffer,void **,unsigned,unsigned);
    LOAD(rt,cudaGraphicsGLRegisterImage,void **,unsigned,unsigned,unsigned);
    LOAD(rt,cudaGraphicsUnregisterResource,void *);
    LOAD(rt,cudaGraphicsResourceSetMapFlags,void *,unsigned);
    LOAD(rt,cudaGraphicsMapResources,int,void **,void *);
    LOAD(rt,cudaGraphicsUnmapResources,int,void **,void *);
    LOAD(rt,cudaGraphicsResourceGetMappedPointer,void **,size_t *,void *);
    LOAD(rt,cudaGLRegisterBufferObject,unsigned);
    LOAD(rt,cudaGLSetBufferObjectMapFlags,unsigned,unsigned);
    LOAD(rt,cudaGLMapBufferObject,void **,unsigned);
    LOAD(rt,cudaGLUnmapBufferObject,unsigned);
    LOAD(rt,cudaGLUnregisterBufferObject,unsigned);
    LOAD(rt,cudaMemcpy,void *,const void *,size_t,int);
    LOAD(rt,cudaStreamCreate,void **);
    LOAD(rt,cudaStreamDestroy,void *);
    LOAD(rt,cudaDeviceReset,void);
    unsigned count=0;
    int device=-1;
    CALL(cudaGLGetDevices(&count,&device,1,1));
    CHECK(count==1 && device==0);
    float vertices[]={-.375f,-.375f,.375f,-.375f,0,.375f},observed[6]={0};
    const float expected[]={-.75f,-.75f,.75f,-.75f,0,.75f};
    unsigned names[2];
    glGenBuffers(2,names);
    glBindBuffer(ARRAY,names[0]);
    glBufferData(ARRAY,sizeof vertices,vertices,DYNAMIC_DRAW);
    glBindBuffer(ARRAY,names[1]); // binding must survive the whole bridge
    void *mod,*fn,*r,*ptr;
    size_t bytes;
    CALL(cuModuleLoadData(&mod,ptx));
    CALL(cuModuleGetFunction(&fn,mod,"scale_xy"));
    CHECK(cudaGraphicsGLRegisterImage(&r,1,0x0de1,0)==801);
    CALL(cudaGraphicsGLRegisterBuffer(&r,names[0],0));
    CHECK(cudaGraphicsResourceGetMappedPointer(&ptr,&bytes,r)!=0);
    void *duplicates[]={r,r};
    CHECK(cudaGraphicsMapResources(2,duplicates,NULL)!=0);
    CALL(cudaGraphicsResourceSetMapFlags(r,0));
    CALL(cudaGraphicsMapResources(1,&r,NULL));
    CHECK(cudaGraphicsMapResources(1,&r,NULL)!=0);
    CHECK(cudaGraphicsUnregisterResource(r)!=0);
    CHECK(cudaGraphicsResourceSetMapFlags(r,1)!=0);
    CALL(cudaGraphicsResourceGetMappedPointer(&ptr,&bytes,r));
    CHECK(ptr && bytes==sizeof vertices);
    void *args[]={&ptr};
    CALL(cuLaunchKernel(fn,1,1,1,6,1,1,0,NULL,args,NULL));
    CALL(cudaGraphicsUnmapResources(1,&r,NULL));
    CHECK(cudaGraphicsResourceGetMappedPointer(&ptr,&bytes,r)!=0);
    CALL(cudaGraphicsUnregisterResource(r));
    CHECK(cudaGraphicsUnregisterResource(r)!=0);
    CALL(cuModuleUnload(mod));
    int binding;
    glGetIntegerv(BINDING,&binding);
    CHECK((unsigned)binding==names[1]);
    glBindBuffer(ARRAY,names[0]);
    glGetBufferSubData(ARRAY,0,sizeof observed,observed);
    CHECK(!glGetError() && !memcmp(observed,expected,sizeof expected));
    int lit=draw(names[0]);
    CHECK(lit==1152);

    glBindBuffer(ARRAY,names[0]);
    glBufferData(ARRAY,sizeof vertices,vertices,DYNAMIC_DRAW);
    CALL(cudaGraphicsGLRegisterBuffer(&r,names[0],0));
    CALL(cudaGraphicsMapResources(1,&r,NULL));
    CALL(cudaGraphicsResourceGetMappedPointer(&ptr,&bytes,r));
    CHECK(ptr && bytes==sizeof vertices);
    launch_vertex(ptr);
    CALL(cudaGraphicsUnmapResources(1,&r,NULL));
    CALL(cudaGraphicsUnregisterResource(r));
    glBindBuffer(ARRAY,names[0]);
    glGetBufferSubData(ARRAY,0,sizeof observed,observed);
    CHECK(!glGetError() && !memcmp(observed,expected,sizeof expected));
    CHECK(draw(names[0])==1152);
    puts("Runtime + synthetic SASS-only fatbinary + GL buffer + 4096 pixel readback passed");

    // Map a source/destination pair together on a logical runtime stream.
    glBindBuffer(ARRAY,names[1]);
    glBufferData(ARRAY,sizeof vertices,vertices,DYNAMIC_DRAW);
    void *stream,*pair[2],*in,*out;
    CALL(cudaStreamCreate(&stream));
    CALL(cudaGraphicsGLRegisterBuffer(&pair[0],names[0],1));
    CALL(cudaGraphicsGLRegisterBuffer(&pair[1],names[1],2));
    CALL(cudaGraphicsMapResources(2,pair,stream));
    CALL(cudaGraphicsResourceGetMappedPointer(&in,&bytes,pair[0]));
    CALL(cudaGraphicsResourceGetMappedPointer(&out,&bytes,pair[1]));
    CHECK(in!=out && bytes==sizeof observed);
    CALL(cudaMemcpy(out,in,sizeof observed,3));
    CALL(cudaGraphicsUnmapResources(2,pair,stream));
    CALL(cudaStreamDestroy(stream));
    CHECK(cudaGraphicsMapResources(2,pair,stream)!=0);
    CALL(cudaGraphicsUnregisterResource(pair[1]));
    CALL(cudaGraphicsUnregisterResource(pair[0]));
    memset(observed,0,sizeof observed);
    glGetBufferSubData(ARRAY,0,sizeof observed,observed);
    CHECK(!glGetError() && !memcmp(observed,expected,sizeof expected));
    glBindBuffer(ARRAY,names[0]);

    // The old runtime path must import existing GL data on a read-only map
    // and send fresh bytes back on a discard map.
    CALL(cudaGLRegisterBufferObject(names[0]));
    CALL(cudaGLSetBufferObjectMapFlags(names[0],1));
    CALL(cudaGLMapBufferObject(&ptr,names[0]));
    memset(observed,0,sizeof observed);
    CALL(cudaMemcpy(observed,ptr,sizeof observed,2));
    CHECK(!memcmp(observed,expected,sizeof observed));
    CALL(cudaGLUnmapBufferObject(names[0]));
    CALL(cudaGLSetBufferObjectMapFlags(names[0],2));
    CALL(cudaGLMapBufferObject(&ptr,names[0]));
    CALL(cudaMemcpy(ptr,vertices,sizeof vertices,1));
    CALL(cudaGLUnmapBufferObject(names[0]));
    CALL(cudaGLUnregisterBufferObject(names[0]));
    glGetBufferSubData(ARRAY,0,sizeof observed,observed);
    CHECK(!glGetError() && !memcmp(observed,vertices,sizeof vertices));
    glDeleteBuffers(2,names);
    CHECK(eglMakeCurrent(d,NULL,NULL,NULL));
    CHECK(cudaGLGetDevices(&count,&device,1,1)!=0);
    CALL(cudaDeviceReset());
    CHECK(eglDestroyContext(d,ctx) && eglDestroySurface(d,surface) && eglTerminate(d));
    puts("PASS GL buffer -> PTX -> GL draw, 6 floats and 4096 pixels checked (1152 lit), legacy round trip");
    return 0;
}
