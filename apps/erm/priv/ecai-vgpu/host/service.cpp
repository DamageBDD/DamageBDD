// SPDX-License-Identifier: Apache-2.0
// Resident virtual memory and translated PTX module service.
// A HELLO frame starts a fresh session even if a previous process crashed.
#include "wire.h"
#include "ptx.hpp"
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <climits>
#include <map>
#include <memory>
#include <string>
#include <vector>
#include <exception>

namespace {
struct Function {
    uint32_t module;
    std::string name;
    signature sig;
};
struct Context {
    ptx::Engine engine;
    std::map<uint32_t,size_t> modules;
    std::map<uint32_t,Function> functions;
    // High bits hold a device allocation tag, low 32 bits a byte offset.
    // No arithmetic on a caller-controlled address yields a host pointer
    // before both the tag and the entire requested range have been checked.
    std::map<uint64_t,std::vector<uint8_t>> allocations;
    size_t used=0,text_bytes=0;

    uint8_t *resolve(uint64_t ptr, size_t len) {
        auto it=allocations.find(ptr & ~UINT64_C(0xffffffff));
        size_t off=static_cast<uint32_t>(ptr);
        if(it==allocations.end()||off>it->second.size()||len>it->second.size()-off)return nullptr;
        return it->second.data()+off;
    }
    int launch(uint32_t id,const invocation &x) {
        auto it=functions.find(id);
        if(it==functions.end())return BAD_HANDLE;
        const Function &fn=it->second;
        if(!valid_shape(&x)||x.count!=fn.sig.count)return INVALID;
        for(uint32_t i=0;i<x.count;i++){
            unsigned bits=fn.sig.widths[i]*8u;
            if(bits<64&&(x.args[i]>>bits))return INVALID;
        }
        const ptx::Shape shape{{x.grid[0],x.grid[1],x.grid[2]},
                               {x.block[0],x.block[1],x.block[2]},x.shared};
        std::vector<ptx::Buffer> buffers;
        buffers.reserve(allocations.size());
        for(auto &a:allocations)buffers.push_back({a.first,a.second.size(),a.second.data()});
        return engine.launch(fn.module,fn.name,shape,
                             std::vector<uint64_t>(x.args,x.args+x.count),buffers);
    }
};
struct Reply {
    header h{};
    uint64_t value=0;
    uint32_t token=0;
    signature sig{};
    void *body=nullptr;
    template<class T> int result(T &v) {
        body=&v;h.size=sizeof(T);return OK;
    }
};
struct Session {
    std::unique_ptr<Context> ctx;
    bool ready=false;
    // Keep IDs monotonic across context changes. Never make a stale token
    // from a destroyed context valid again within the same client.
    uint32_t id=0x10000;
    uint64_t next_tag=1;
    int execute(const header &q,const std::string &text,const invocation &x,Reply &res) {
        if(q.op==HELLO){
            ctx.reset();ready=true;id=0x10000;next_tag=1;return OK;
        }
        if(!ready)return NOT_INIT;
        if(q.op==CREATE_CTX){
            if(ctx)return BAD_CONTEXT;
            ctx=std::make_unique<Context>();return OK;
        }
        if(!ctx)return BAD_CONTEXT;
        Context &c=*ctx;
        switch(q.op){
        case DESTROY_CTX:ctx.reset();return OK;
        case LOAD_MOD:{
            if(text.empty())return BAD_MODULE;
            if(c.modules.size()>=MAX_MODULES||text.size()>MAX_ALL_TEXT-c.text_bytes||id==UINT32_MAX)return NOMEM;
            uint32_t token=++id;
            int status=c.engine.load(token,text);
            if(status)return status;
            c.modules.emplace(token,text.size());
            c.text_bytes+=text.size();
            res.token=token;
            return res.result(res.token);
        }
        case UNLOAD_MOD:{
            auto module=c.modules.find(q.handle);
            if(module==c.modules.end())return BAD_HANDLE;
            int status=c.engine.unload(q.handle);
            if(status)return status;
            for(auto i=c.functions.begin();i!=c.functions.end();){
                if(i->second.module==q.handle)i=c.functions.erase(i);
                else ++i;
            }
            c.text_bytes-=module->second;
            c.modules.erase(module);
            return OK;
        }
        case GET_FN:{
            if(!c.modules.count(q.handle))return BAD_HANDLE;
            if(text.empty()||text.find('\0')!=std::string::npos)return INVALID;
            for(auto &f:c.functions)if(f.second.module==q.handle&&f.second.name==text){
                res.sig=f.second.sig;return res.result(res.sig);
            }
            if(c.functions.size()>=MAX_FUNCTIONS||id==UINT32_MAX)return NOMEM;
            std::vector<uint32_t> sizes;
            int status=c.engine.lookup(q.handle,text,sizes);
            if(status)return status;
            if(sizes.size()>MAX_PARAMS)return UNSUPPORTED;
            res.sig.count=static_cast<uint32_t>(sizes.size());
            for(size_t i=0;i<sizes.size();i++){
                if(!scalar_width(sizes[i]))return UNSUPPORTED;
                res.sig.widths[i]=static_cast<uint8_t>(sizes[i]);
            }
            res.sig.handle=++id;
            c.functions.emplace(id,Function{q.handle,text,res.sig});
            return res.result(res.sig);
        }
        case MALLOC_DEV:{
            if(!q.length)return INVALID;
            if(q.length>MAX_BYTES-c.used||c.allocations.size()>=MAX_ALLOCS||next_tag>65535)return NOMEM;
            uint64_t base=next_tag++<<32;
            c.allocations.try_emplace(base,q.length);
            c.used+=q.length;
            res.value=base;
            return res.result(res.value);
        }
        case FREE_DEV:{
            auto alloc=c.allocations.find(q.dst);
            if(alloc==c.allocations.end())return INVALID;
            c.used-=alloc->second.size();c.allocations.erase(alloc);
            return OK;
        }
        case MEMINFO:
            res.value=MAX_BYTES-c.used;
            return res.result(res.value);
        case HTOD:
            // This transfer is received directly into the checked allocation.
            return c.resolve(q.dst,q.size)?OK:INVALID;
        case DTOH:
            res.body=c.resolve(q.src,q.length);
            if(!res.body)return INVALID;
            res.h.size=q.length;
            return OK;
        case DTOD:{
            uint8_t *dst=c.resolve(q.dst,q.length),*src=c.resolve(q.src,q.length);
            if(!dst||!src)return INVALID;
            std::memmove(dst,src,q.length);
            return OK;
        }
        case SET_DEV:{
            if((q.element!=1&&q.element!=2&&q.element!=4)||q.dst%q.element||q.length%q.element)return INVALID;
            uint8_t *dst=c.resolve(q.dst,q.length);
            if(!dst)return INVALID;
            if(q.element==1)std::memset(dst,static_cast<int>(q.src&255),q.length);
            else for(size_t off=0;off<q.length;off+=q.element)
                std::memcpy(dst+off,&q.src,q.element);
            return OK;
        }
        case LAUNCH:return c.launch(q.handle,x);
        default:return UNSUPPORTED;
        }
    }

    bool receive(int fd,const header &q,std::string &text,invocation &x) {
        switch(q.op){
        case LOAD_MOD:case GET_FN:
            if(q.size>(q.op==LOAD_MOD?MAX_TEXT:MAX_NAME))return false;
            text.resize(q.size);
            return transfer(fd,text.data(),q.size,false,false);
        case HTOD:{
            if(q.size>MAX_BYTES)return false;
            uint8_t *buf=ctx?ctx->resolve(q.dst,q.size):nullptr;
            if(buf)return transfer(fd,buf,q.size,false,false);
            // Drain a rejected upload before sending the error to keep the
            // framing intact. No allocation is made for an invalid range.
            unsigned char scratch[16384];
            int64_t deadline=time_ms()+120000;
            for(uint32_t left=q.size;left;){
                size_t part=std::min<size_t>(left,sizeof scratch);
                if(!transfer_until(fd,scratch,part,false,false,deadline))return false;
                left-=part;
            }
            return true;
        }
        case LAUNCH:
            if(q.size<INV_SIZE(0)||q.size>sizeof x)return false;
            return transfer(fd,&x,q.size,false,false)&&x.count<=MAX_PARAMS&&q.size==INV_SIZE(x.count);
        default:return !q.size;
        }
    }
};
void session(int fd) {
    Session state;
    for(;;){
        header q{};
        if(!transfer(fd,&q,sizeof q,false,true)||q.magic!=MAGIC||q.status)break;
        Reply reply{};
        reply.h.magic=MAGIC;reply.h.op=q.op;reply.h.id=q.id;
        std::string text;
        invocation x{};
        try{
            if(!state.receive(fd,q,text,x))break;
        }catch(const std::exception &){ break; }
        try{
            reply.h.status=state.execute(q,text,x,reply);
        }catch(const std::bad_alloc &){
            reply.h.status=NOMEM;
        }catch(const std::exception &e){
            std::fprintf(stderr,"ECAI host error: %s\n",e.what());reply.h.status=INTERNAL;
        }
        if(reply.h.status)reply.h.size=0;
        if(!transfer(fd,&reply.h,sizeof reply.h,true,false)||
           !transfer(fd,reply.body,reply.h.size,true,false))break;
    }
}
}
#include <termios.h>
#include <fcntl.h>
int main(int argc,char **argv){
    int fd=-1;
    if(argc==3&&!strcmp(argv[1],"--fd")){
        char *end;
        long n=strtol(argv[2],&end,10);
        if(!*end&&n>=3&&n<=INT_MAX)fd=(int)n;
    }else if(argc==3&&!strcmp(argv[1],"--port")&&
             !strncmp(argv[2],"/dev/pts/",9)&&argv[2][9]&&
             strspn(argv[2]+9,"0123456789")==strlen(argv[2]+9)){
        fd=open(argv[2],O_RDWR|O_NONBLOCK|O_CLOEXEC|O_NOCTTY|O_NOFOLLOW);
    }
    if(fd<0||!isatty(fd)){
        fprintf(stderr,"Usage: ecai-host --port /dev/pts/N or --fd N (private PTY only)\n");return 2;
    }
    struct termios old,raw;
    if(tcgetattr(fd,&old)){perror("tcgetattr");return 1;}
    raw=old;cfmakeraw(&raw);
    // Compiler processes must not inherit the private control channel.
    if(fcntl(fd,F_SETFD,FD_CLOEXEC)<0||fcntl(fd,F_SETFL,O_NONBLOCK)<0||
       tcsetattr(fd,TCSANOW,&raw)){
        perror("configuring private PTY");return 1;
    }
    fprintf(stderr,"ECAI virtual compute backend ready\n");
    session(fd);
    tcsetattr(fd,TCSANOW,&old);close(fd);
    return 0;
}
