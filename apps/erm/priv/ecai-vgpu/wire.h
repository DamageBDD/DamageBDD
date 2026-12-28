// SPDX-License-Identifier: Apache-2.0
// Local little-endian protocol for QEMU virtio-serial and paired PTYs.
// Data transfers are synchronous. Only opaque tags cross the boundary.
#pragma once
#include <errno.h>
#include <poll.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__ || __SIZEOF_POINTER__ != 8
#error This adapter requires little-endian 64-bit hosts and guests
#endif
enum wire_op {
    HELLO=1, CREATE_CTX, DESTROY_CTX, LOAD_MOD, UNLOAD_MOD, GET_FN,
    MALLOC_DEV, FREE_DEV, HTOD, DTOH, DTOD, SET_DEV, MEMINFO, LAUNCH
};
enum {
    MAGIC=0x32414345, MAX_BYTES=128*1024*1024, MAX_ALLOCS=256,
    MAX_TEXT=32*1024*1024, MAX_ALL_TEXT=64*1024*1024, MAX_MODULES=64,
    MAX_FUNCTIONS=512, MAX_NAME=1024, MAX_PARAMS=256, MAX_SHARED=48*1024
};
enum { OK=0, INVALID=1, NOMEM=2, NOT_INIT=3, NO_DEVICE=100, BAD_DEVICE=101,
       BAD_MODULE=200, BAD_CONTEXT=201, BAD_HANDLE=400, NOT_FOUND=500,
       UNSUPPORTED=801, INTERNAL=999 };

// Size is always the following payload length. Length is a byte count
// independent of it, for example on a read or device-to-device copy.
struct header {
    uint32_t magic,op,id,size,status,handle,length,element;
    uint64_t dst,src;
};
struct signature {
    uint32_t handle,count;
    uint8_t widths[MAX_PARAMS];
};
struct invocation {
    uint32_t grid[3],block[3],shared,count;
    uint64_t args[MAX_PARAMS];
};
#define INV_SIZE(n) ((uint32_t)(offsetof(struct invocation,args)+sizeof(uint64_t)*(n)))
#ifdef __cplusplus
#define WIRE_ASSERT static_assert
#else
#define WIRE_ASSERT _Static_assert
#endif
WIRE_ASSERT(sizeof(struct header)==48,"unexpected wire header layout");
WIRE_ASSERT(sizeof(struct signature)==8+MAX_PARAMS,"unexpected signature layout");
WIRE_ASSERT(sizeof(struct invocation)==32+MAX_PARAMS*8,"unexpected launch layout");
#undef WIRE_ASSERT

static inline bool valid_shape(const struct invocation *x) {
    return x->grid[0] && x->grid[0]<=2147483647u &&
           x->grid[1] && x->grid[1]<=65535 && x->grid[2] && x->grid[2]<=65535 &&
           x->block[0] && x->block[0]<=1024 && x->block[1] && x->block[1]<=1024 &&
           x->block[2] && x->block[2]<=64 && x->block[0]*x->block[1]*x->block[2]<=1024 &&
           x->shared<=MAX_SHARED && x->count<=MAX_PARAMS;
}
static inline bool scalar_width(uint32_t w) {
    return w==1 || w==2 || w==4 || w==8;
}
static inline int64_t time_ms(void) {
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC,&t))return 0;
    return (int64_t)t.tv_sec*1000+t.tv_nsec/1000000;
}
// An idle host waits for HELLO or another command indefinitely. A frame
// already in flight gets at most 120 seconds per header or body.
static inline bool transfer_until(int fd, void *ptr, size_t left, bool send_data,
                                  bool idle, int64_t deadline) {
    unsigned char *p=(unsigned char *)ptr;
    while(left){
        int remain=idle?-1:(int)(deadline-time_ms());
        if(!idle && remain<=0){errno=ETIMEDOUT;return false;}
        struct pollfd f={fd,(short)(send_data?POLLOUT:POLLIN),0};
        int ready=poll(&f,1,remain);
        if(ready<0 && errno==EINTR)continue;
        if(ready<=0||!(f.revents&f.events))return false;
        ssize_t n=send_data?write(fd,p,left):read(fd,p,left);
        if(n<0&&(errno==EAGAIN||errno==EINTR))continue;
        if(n<=0)return false;
        if(idle){deadline=time_ms()+120000;idle=false;}
        left-=(size_t)n;p+=n;
    }
    return true;
}
static inline bool transfer(int fd, void *ptr, size_t len, bool send_data, bool idle) {
    return !len||transfer_until(fd,ptr,len,send_data,idle,time_ms()+120000);
}
