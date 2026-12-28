// SPDX-License-Identifier: Apache-2.0
// CUDA Runtime GL entry points use exactly the same driver registry.
#include "runtime.h"
#include <stdint.h>
#include <stddef.h>

extern int cuGraphicsGLRegisterBuffer(void **,unsigned,unsigned);
extern int cuGraphicsGLRegisterImage(void **,unsigned,unsigned,unsigned);
extern int cuGraphicsMapResources(unsigned,void **,void *);
extern int cuGraphicsUnmapResources(unsigned,void **,void *);
extern int cuGraphicsResourceGetMappedPointer_v2(uint64_t *,size_t *,void *);
extern int cuGraphicsUnregisterResource(void *);
extern int cuGraphicsResourceSetMapFlags_v2(void *,unsigned);
extern int cuGLGetDevices_v2(unsigned *,int *,unsigned,int);
extern int cuGLRegisterBufferObject(unsigned);
extern int cuGLUnregisterBufferObject(unsigned);
extern int cuGLMapBufferObjectAsync_v2(uint64_t *,size_t *,unsigned,void *);
extern int cuGLUnmapBufferObjectAsync(unsigned,void *);
extern int cuGLSetBufferObjectMapFlags(unsigned,unsigned);

#define TRY(f) do { int status_=(f); if (status_) return status_; } while (0)
int cudaGLSetGLDevice(int device) {
    return cudaSetDevice(device);
}
int cudaGLGetDevices(unsigned *n,int *devices,unsigned cap,int list) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGLGetDevices_v2(n,devices,cap,list));
}
int cudaGraphicsGLRegisterBuffer(void **out,unsigned name,unsigned flags) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGraphicsGLRegisterBuffer(out,name,flags));
}
int cudaGraphicsGLRegisterImage(void **out,unsigned name,unsigned target,unsigned flags) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGraphicsGLRegisterImage(out,name,target,flags));
}
int cudaGraphicsMapResources(int n,void **h,void *stream) {
    TRY(ecai_rt_stream(stream));
    return ecai_rt_result(cuGraphicsMapResources((unsigned)n,h,NULL));
}
int cudaGraphicsUnmapResources(int n,void **h,void *stream) {
    TRY(ecai_rt_stream(stream));
    return ecai_rt_result(cuGraphicsUnmapResources((unsigned)n,h,NULL));
}
int cudaGraphicsResourceGetMappedPointer(void **ptr,size_t *size,void *h) {
    TRY(ecai_rt_init());
    if (!ptr) return ecai_rt_result(1);
    uint64_t dev;
    int rc=cuGraphicsResourceGetMappedPointer_v2(&dev,size,h);
    if (!rc) *ptr=(void *)(uintptr_t)dev;
    return ecai_rt_result(rc);
}
int cudaGraphicsUnregisterResource(void *h) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGraphicsUnregisterResource(h));
}
int cudaGraphicsResourceSetMapFlags(void *h,unsigned flags) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGraphicsResourceSetMapFlags_v2(h,flags));
}
int cudaGLRegisterBufferObject(unsigned name) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGLRegisterBufferObject(name));
}
int cudaGLUnregisterBufferObject(unsigned name) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGLUnregisterBufferObject(name));
}
int cudaGLSetBufferObjectMapFlags(unsigned name,unsigned flags) {
    TRY(ecai_rt_init());
    return ecai_rt_result(cuGLSetBufferObjectMapFlags(name,flags));
}
int cudaGLMapBufferObjectAsync(void **ptr,unsigned name,void *stream) {
    TRY(ecai_rt_stream(stream));
    if (!ptr) return ecai_rt_result(1);
    uint64_t dev;
    size_t bytes;
    int rc=cuGLMapBufferObjectAsync_v2(&dev,&bytes,name,NULL);
    if (!rc) *ptr=(void *)(uintptr_t)dev;
    return ecai_rt_result(rc);
}
int cudaGLMapBufferObject(void **ptr,unsigned name) {
    return cudaGLMapBufferObjectAsync(ptr,name,NULL);
}
int cudaGLUnmapBufferObjectAsync(unsigned name,void *stream) {
    TRY(ecai_rt_stream(stream));
    return ecai_rt_result(cuGLUnmapBufferObjectAsync(name,NULL));
}
int cudaGLUnmapBufferObject(unsigned name) {
    return cudaGLUnmapBufferObjectAsync(name,NULL);
}
