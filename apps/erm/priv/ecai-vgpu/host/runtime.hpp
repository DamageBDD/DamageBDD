// SPDX-License-Identifier: Apache-2.0
// Shared by the host and the locally generated C++ for each PTX module.
#pragma once
#include <algorithm>
#include <cstdint>
#include <cstddef>
#include <cstring>
#include <memory>
#include <type_traits>
#include <cmath>
#include <limits>
#include <chrono>

namespace vm {
using U=uint64_t;
struct Slot {uint8_t *p; size_t bytes;};
struct Grid {
    const Slot *slots;
    const U *args;
    uint32_t gx,gy,gz,bx,by,bz,shared;
    int64_t deadline;
};
using Runner=int (*)(const Grid*,uint64_t);
inline int64_t now(){
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}
struct Thread {
    const Grid &g;
    uint32_t cx,cy,cz,tx,ty,tz,linear;
    uint8_t *sh,*local;
    uint32_t shsize,localsize;
    int error=0;
    template<class T> T *ptr(U address, int space){
        // Only opaque guest addresses are accepted. No pointer from a PTX
        // operand is ever dereferenced as a native address.
        Slot s{};
        U offset=address;
        if(space==1) s={sh,shsize};
        else if(space==2) s={local,localsize};
        else if((address>>32)<65536){
            s=g.slots[address>>32];offset=uint32_t(address);
        }
        if(!s.p||s.bytes<sizeof(T)||offset>s.bytes-sizeof(T)||(offset%sizeof(T))){
            error=700;return nullptr;
        }
        return reinterpret_cast<T*>(s.p+offset);
    }
    template<class T> U load(U addr,int space){
        T *p=ptr<T>(addr,space);
        return p?__atomic_load_n(p,__ATOMIC_RELAXED):0;
    }
    template<class T> void store(U addr,int space,U value){
        T *p=ptr<T>(addr,space);
        if(p)__atomic_store_n(p,T(value),__ATOMIC_RELAXED);
    }
    template<class T> U atom(U addr,int space,U value,unsigned op,U other=0){
        T *p=ptr<T>(addr,space);if(!p)return 0;
        switch(op){
          case 0:return __atomic_fetch_add(p,T(value),__ATOMIC_SEQ_CST);
          case 1:return __atomic_exchange_n(p,T(value),__ATOMIC_SEQ_CST);
          case 2:return __atomic_fetch_and(p,T(value),__ATOMIC_SEQ_CST);
          case 3:return __atomic_fetch_or(p,T(value),__ATOMIC_SEQ_CST);
          case 4:return __atomic_fetch_xor(p,T(value),__ATOMIC_SEQ_CST);
          case 5:{T expected=T(value);__atomic_compare_exchange_n(p,&expected,T(other),false,__ATOMIC_SEQ_CST,__ATOMIC_SEQ_CST);return expected;}
          default:error=801;return 0;
        }
    }
};
template<typename T> inline T real(U v){
    using Bits=typename std::conditional<sizeof(T)==4,uint32_t,U>::type;
    Bits b=Bits(v);T f;std::memcpy(&f,&b,sizeof f);return f;
}
template<typename T> inline U bits(T f){
    U v=0;std::memcpy(&v,&f,sizeof f);return v;
}
template<typename T> inline U quotient(T a,T b,bool rem,Thread &t){
    if(!b || (std::is_signed_v<T>&&a==std::numeric_limits<T>::min()&&b==T(-1))){
        t.error=719;return 0;
    }
    return rem?U(a%b):U(a/b);
}
template<typename T,typename F> inline U toint(F x,int mode,Thread &t){
    long double d=mode==0?std::trunc((long double)x):mode==1?std::nearbyint((long double)x):
                  mode==2?std::floor((long double)x):std::ceil((long double)x);
    if(!std::isfinite(d)||d<std::numeric_limits<T>::lowest()||d>std::numeric_limits<T>::max()){
        t.error=801;return 0;
    }
    return U(T(d));
}
inline uint32_t reverse32(uint32_t n){
    n=((n&0x55555555u)<<1)|((n>>1)&0x55555555u);
    n=((n&0x33333333u)<<2)|((n>>2)&0x33333333u);
    n=((n&0x0f0f0f0fu)<<4)|((n>>4)&0x0f0f0f0fu);
    return __builtin_bswap32(n);
}
template<int N, int L> struct Lane {
    U r[N?N:1];
    alignas(16) uint8_t local[L?L:1];
    uint32_t pc,fuel;
};
// One worker per CTA. A barrier yields every live lane to a cooperative
// block scheduler. Divergent barrier sites are rejected.
template<int N,int L,int S,int Align,bool Sync,typename Step>
int block(const Grid &g,U bid,Step step){
    using State=Lane<N,L>;
    uint32_t lanes=g.bx*g.by*g.bz;
    uint32_t cx=bid%g.gx, cy=(bid/g.gx)%g.gy, cz=(bid/g.gx)/g.gy;
    constexpr unsigned fixed=(S+Align-1)/Align*Align;
    if(fixed+g.shared>49152)return 701;
    alignas(16) uint8_t shared[(S||Align>1)?49152:1];
    // A declared dynamic buffer uses Align >= 2.
    if constexpr(S||Align>1)std::memset(shared,0,fixed+g.shared);
    unsigned totalShared=(S||Align>1)?fixed+g.shared:0;
    auto execute=[&](State &state,uint32_t i){
        Thread t{g,cx,cy,cz,i%g.bx,(i/g.bx)%g.by,(i/g.bx)/g.by,i,
                 shared,state.local,totalShared,L};
        int status=step(t,state);
        return t.error?-t.error:status;
    };
    if constexpr(!Sync){
        for(uint32_t i=0;i<lanes;i++){
            State state{};
            int rc=execute(state,i);
            if(rc)return rc<0?-rc:719;
        }
    }else{
        std::unique_ptr<State[]> states(new(std::nothrow) State[lanes]{});
        if(!states)return 2;
        for(uint32_t phase=0;;phase++){
            if(phase>=65536||((phase&127)==0&&now()>g.deadline))return 702;
            int site=0;
            for(uint32_t i=0;i<lanes;i++){
                if(states[i].pc==UINT32_MAX)continue;
                int rc=execute(states[i],i);
                if(rc<0)return -rc;
                if(!rc)states[i].pc=UINT32_MAX;
                else if(!site)site=rc;
                else if(rc!=site)return 719;
            }
            if(!site)break;
        }
    }
    return 0;
}
}
