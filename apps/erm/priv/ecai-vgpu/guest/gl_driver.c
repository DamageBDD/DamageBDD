// SPDX-License-Identifier: Apache-2.0
// Synchronous desktop OpenGL buffer interop. The memory behind the CUDA
// pointer is a host-service allocation. GL and CUDA never share raw pointers.
#include "wire.h"
#include <dlfcn.h>
#include <stdlib.h>

extern int cuCtxGetCurrent(void **);
extern int cuCtxCreate_v2(void **,unsigned,int);
extern int cuCtxSynchronize(void);
extern int cuStreamSynchronize(void *);
extern int cuMemAlloc_v2(uint64_t *,size_t);
extern int cuMemFree_v2(uint64_t);
extern int cuMemcpyHtoD_v2(uint64_t,const void *,size_t);
extern int cuMemcpyDtoH_v2(void *,uint64_t,size_t);

enum { ARRAY=0x8892, BINDING=0x8894, BUFFER_SIZE=0x8764, MAPPED=0x88bc,
       VERSION=0x1f02, BAD_GL=219, NOT_MAPPED=211, ALREADY_MAPPED=208,
       READ_ONLY=1, WRITE_DISCARD=2 };

#define GL_SYMBOLS(X) \
    X(unsigned,GetError,void) \
    X(const unsigned char *,GetString,unsigned) \
    X(void,GetIntegerv,unsigned,int *) \
    X(unsigned char,IsBuffer,unsigned) \
    X(void,BindBuffer,unsigned,unsigned) \
    X(void,GetBufferParameteriv,unsigned,unsigned,int *) \
    X(void,GetBufferSubData,unsigned,ptrdiff_t,ptrdiff_t,void *) \
    X(void,BufferSubData,unsigned,ptrdiff_t,ptrdiff_t,const void *) \
    X(void,Finish,void)
#define DECLARE(t,name,...) static t (*g##name)(__VA_ARGS__);
GL_SYMBOLS(DECLARE)
static void *(*egl_current)(void), *(*glx_current)(void);
static void *libgl,*libegl;
static int load_gl(void) {
    if (libgl) return OK;
    void *lib=dlopen("libGL.so.1",RTLD_NOW|RTLD_LOCAL);
    if (!lib) return UNSUPPORTED;
#define LOOKUP(t,name,...) if (!(g##name=dlsym(lib,"gl"#name))) {dlclose(lib);return UNSUPPORTED;}
    GL_SYMBOLS(LOOKUP)
    libegl=dlopen("libEGL.so.1",RTLD_NOW|RTLD_LOCAL);
    if (libegl) egl_current=dlsym(libegl,"eglGetCurrentContext");
    glx_current=dlsym(lib,"glXGetCurrentContext");
    libgl=lib;
    return OK;
}
struct resource {
    void *handle,*glctx;
    unsigned name,flags;
    uint64_t ptr;
    size_t bytes;
    int legacy;
};
static struct resource table[MAX_ALLOCS];
static uintptr_t serial=0x470000;
static void *last_cuda,*glctx;

#define TRY(f) do { int status_=(f); if (status_) return status_; } while (0)
// cuCtxGetCurrent enforces the driver's single-owner thread rule before
// any access to this registry. Destroying a CUDA context drops all of its
// host allocations, so no local allocation has to survive a transaction.
static int current(int require_cuda) {
    void *ctx=NULL;
    TRY(cuCtxGetCurrent(&ctx));
    if (ctx!=last_cuda) {
        memset(table,0,sizeof table);
        last_cuda=ctx;
    }
    if (require_cuda && !ctx) return BAD_CONTEXT;
    TRY(load_gl());
    glctx=egl_current?egl_current():NULL;
    if (!glctx && glx_current) glctx=glx_current();
    if (!glctx) return BAD_GL;
    const char *v=(const char *)gGetString(VERSION);
    if (!v || !strncmp(v,"OpenGL ES",9)) return UNSUPPORTED;
    return OK;
}
static struct resource *find(void *handle,unsigned name) {
    for (unsigned i=0;i<MAX_ALLOCS;i++) {
        struct resource *r=&table[i];
        if (r->handle && r->glctx==glctx &&
            (handle ? r->handle==handle : r->name==name)) return r;
    }
    return NULL;
}
// Preserve GL_ARRAY_BUFFER_BINDING on every path. Reject buffers mapped by
// OpenGL and sizes beyond the host's allocation cap before copying.
static int access_buffer(struct resource *r,void *data,int writing,size_t *size) {
    if (gGetError() || !gIsBuffer(r->name)) return BAD_HANDLE;
    int prev=0,n=0,mapped=0;
    gGetIntegerv(BINDING,&prev);
    gBindBuffer(ARRAY,r->name);
    gGetBufferParameteriv(ARRAY,BUFFER_SIZE,&n);
    gGetBufferParameteriv(ARRAY,MAPPED,&mapped);
    int err=gGetError() || mapped || n<=0 || n>MAX_BYTES ? INVALID : OK;
    if (!err && r->ptr && (size_t)n!=r->bytes) err=INVALID;
    if (!err && data) {
        if (writing) gBufferSubData(ARRAY,0,n,data);
        else gGetBufferSubData(ARRAY,0,n,data);
    }
    gBindBuffer(ARRAY,(unsigned)prev);
    if (gGetError()) err=writing?206:205;
    if (!err && size) *size=(size_t)n;
    return err;
}
int cuGLInit(void) { return current(0); }
int cuGLCtxCreate_v2(void **ctx,unsigned flags,int dev) {
    TRY(current(0));
    return cuCtxCreate_v2(ctx,flags,dev);
}
int cuGLGetDevices_v2(unsigned *count,int *devices,unsigned capacity,int list) {
    if (!count || !devices || !capacity || list<1 || list>3) return INVALID;
    TRY(current(0));
    *count=1; devices[0]=0;
    return OK;
}
int cuGLGetDevices(unsigned *n,int *d,unsigned cap,int list) {
    return cuGLGetDevices_v2(n,d,cap,list);
}
static int register_buffer(void **out,unsigned name,unsigned flags,int legacy) {
    if (!out || !name || flags>WRITE_DISCARD) return INVALID;
    TRY(current(1));
    if (find(NULL,name)) return BAD_HANDLE;
    struct resource temp={.glctx=glctx,.name=name,.flags=flags,.legacy=legacy};
    TRY(access_buffer(&temp,NULL,0,NULL));
    for (unsigned i=0;i<MAX_ALLOCS;i++) if (!table[i].handle) {
        *out=temp.handle=(void *)++serial;
        table[i]=temp;
        return OK;
    }
    return NOMEM;
}
int cuGraphicsGLRegisterBuffer(void **out,unsigned name,unsigned flags) {
    return register_buffer(out,name,flags,0);
}
int cuGraphicsGLRegisterImage(void **out,unsigned name,unsigned target,unsigned flags) {
    (void)out;(void)name;(void)target;(void)flags;
    return UNSUPPORTED;
}
int cuGraphicsUnregisterResource(void *handle) {
    TRY(current(1));
    struct resource *r=find(handle,0);
    if (!r) return BAD_HANDLE;
    if (r->ptr) return ALREADY_MAPPED;
    memset(r,0,sizeof *r);
    return OK;
}
int cuGraphicsResourceSetMapFlags_v2(void *handle,unsigned flags) {
    TRY(current(1));
    struct resource *r=find(handle,0);
    if (!r) return BAD_HANDLE;
    if (r->ptr) return ALREADY_MAPPED;
    if (flags>WRITE_DISCARD) return INVALID;
    r->flags=flags;
    return OK;
}
int cuGraphicsResourceSetMapFlags(void *h,unsigned flags) {
    return cuGraphicsResourceSetMapFlags_v2(h,flags);
}
int cuGraphicsResourceGetMappedPointer_v2(uint64_t *ptr,size_t *bytes,void *handle) {
    if (!ptr || !bytes) return INVALID;
    TRY(current(1));
    struct resource *r=find(handle,0);
    if (!r) return BAD_HANDLE;
    if (!r->ptr) return NOT_MAPPED;
    *ptr=r->ptr;*bytes=r->bytes;
    return OK;
}
static int resolve_batch(unsigned n,void **handles,void *stream,
                         struct resource **list,int unmap) {
    if (!n || n>MAX_ALLOCS || !handles) return INVALID;
    TRY(current(1));
    TRY(cuStreamSynchronize(stream));
    for (unsigned i=0;i<n;i++) {
        struct resource *r=list[i]=find(handles[i],0);
        if (!r) return BAD_HANDLE;
        if (!!r->ptr!=unmap) return unmap?NOT_MAPPED:ALREADY_MAPPED;
        for (unsigned j=0;j<i;j++) if (list[j]==r) return INVALID;
        TRY(access_buffer(r,NULL,0,&r->bytes));
    }
    return OK;
}
static int drop(struct resource *r) {
    TRY(cuMemFree_v2(r->ptr));
    r->ptr=0;
    return OK;
}
int cuGraphicsMapResources(unsigned n,void **handles,void *stream) {
    struct resource *batch[MAX_ALLOCS];
    TRY(resolve_batch(n,handles,stream,batch,0));
    gFinish();
    if (gGetError()) return 205;
    for (unsigned i=0;i<n;i++) {
        struct resource *r=batch[i];
        int rc=cuMemAlloc_v2(&r->ptr,r->bytes);
        if (!rc && r->flags!=WRITE_DISCARD) {
            void *staging=malloc(r->bytes);
            rc=staging?access_buffer(r,staging,0,NULL):NOMEM;
            if (!rc) rc=cuMemcpyHtoD_v2(r->ptr,staging,r->bytes);
            free(staging);
        }
        if (rc) {
            for (unsigned j=0;j<=i;j++) if (batch[j]->ptr) drop(batch[j]);
            return rc;
        }
    }
    return OK;
}
int cuGraphicsUnmapResources(unsigned n,void **handles,void *stream) {
    struct resource *batch[MAX_ALLOCS];
    TRY(resolve_batch(n,handles,stream,batch,1));
    TRY(cuCtxSynchronize());
    for (unsigned i=0;i<n;i++) {
        struct resource *r=batch[i];
        if (r->flags==READ_ONLY) continue;
        void *staging=malloc(r->bytes);
        if (!staging) return NOMEM;
        int rc=cuMemcpyDtoH_v2(staging,r->ptr,r->bytes);
        if (!rc) rc=access_buffer(r,staging,1,NULL);
        free(staging);
        if (rc) return rc;
    }
    gFinish();
    if (gGetError()) return 206;
    for (unsigned i=0;i<n;i++) TRY(drop(batch[i]));
    return OK;
}
int cuGLRegisterBufferObject(unsigned name) {
    void *h;
    return register_buffer(&h,name,0,1);
}
static int legacy_handle(unsigned name,void **handle) {
    TRY(current(1));
    struct resource *r=find(NULL,name);
    if (!r || !r->legacy) return BAD_HANDLE;
    *handle=r->handle;
    return OK;
}
int cuGLMapBufferObjectAsync_v2(uint64_t *ptr,size_t *bytes,unsigned name,void *stream) {
    if (!ptr || !bytes) return INVALID;
    void *h;
    TRY(legacy_handle(name,&h));
    TRY(cuGraphicsMapResources(1,&h,stream));
    return cuGraphicsResourceGetMappedPointer_v2(ptr,bytes,h);
}
int cuGLMapBufferObject_v2(uint64_t *ptr,size_t *bytes,unsigned name) {
    return cuGLMapBufferObjectAsync_v2(ptr,bytes,name,NULL);
}
int cuGLUnmapBufferObjectAsync(unsigned name,void *stream) {
    void *h;
    TRY(legacy_handle(name,&h));
    return cuGraphicsUnmapResources(1,&h,stream);
}
int cuGLUnmapBufferObject(unsigned name) {return cuGLUnmapBufferObjectAsync(name,NULL);}
int cuGLSetBufferObjectMapFlags(unsigned name,unsigned flags) {
    void *h;
    TRY(legacy_handle(name,&h));
    return cuGraphicsResourceSetMapFlags_v2(h,flags);
}
int cuGLUnregisterBufferObject(unsigned name) {
    void *h;
    TRY(legacy_handle(name,&h));
    return cuGraphicsUnregisterResource(h);
}
