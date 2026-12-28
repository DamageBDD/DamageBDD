// SPDX-License-Identifier: Apache-2.0
#include "ptx.hpp"
#include "runtime.hpp"
#include <omp.h>
#include <dlfcn.h>
#include <unistd.h>
#include <sys/wait.h>
#include <cstdlib>
#include <atomic>
#include <filesystem>
#include <fstream>
#include <map>
#include <deque>
#include <cerrno>

extern "C" {
void *entry_new(void);
void entry_free(void *);
int entry_add(void *,const char *,uint32_t);
int entry_find(void *,const char *,uint32_t,unsigned char *);
}
namespace ptx {
namespace fs=std::filesystem;
struct Entry {
    std::string name;
    std::vector<uint32_t> widths;
    vm::Runner run;
};
struct Module {
    void *handle=nullptr,*index=entry_new();
    std::vector<Entry> entries;
    ~Module(){ if(handle)dlclose(handle);entry_free(index); }
    const Entry *find(const std::string &name)const {
        unsigned char bits[32]={};
        if(!entry_find(index,name.c_str(),entries.size(),bits))return nullptr;
        for(size_t i=0;i<entries.size();i++)
            if((bits[i/8]&(1u<<(i%8))) && entries[i].name==name)return &entries[i];
        return nullptr;
    }
};
struct Scratch {
    fs::path dir;
    ~Scratch(){std::error_code ec;if(!dir.empty())fs::remove_all(dir,ec);}
};
static int compile(Module &m,const std::string &source) {
    if(!m.index)return 2;
    auto script=fs::canonical("/proc/self/exe").parent_path().parent_path()/"host/lower.py";
    auto path=(fs::absolute(fs::temp_directory_path())/"ecai-ptx-XXXXXX").string();
    if(!mkdtemp(path.data()))return 999;
    Scratch temp{path};
    std::ofstream input(temp.dir/"input.ptx",std::ios::binary);
    input.write(source.data(),source.size());input.close();
    if(!input)return 999;
    const char *work=path.c_str(),*lower=script.c_str();
    pid_t pid=fork();
    if(pid<0)return 999;
    if(pid==0){
        if(chdir(work)==0)execl("/usr/bin/python3","python3","-I",lower,(char*)nullptr);
        _exit(127);
    }
    int status=0;
    while(waitpid(pid,&status,0)<0)if(errno!=EINTR)return 999;
    if(!WIFEXITED(status))return 999;
    switch(WEXITSTATUS(status)){
        case 0:break;
        case 81:return 801;
        case 218:return 218;
        case 200:return 200;
        default:return 999;
    }
    m.handle=dlopen((temp.dir/"module.so").c_str(),RTLD_LOCAL|RTLD_NOW);
    if(!m.handle){fprintf(stderr,"PTX dlopen: %s\n",dlerror());return 999;}
    std::ifstream in(temp.dir/"entries");
    std::string name;
    while(in>>name){
        uint32_t count;
        auto i=m.entries.size();
        if(i>=256||!(in>>count)||count>256)return 218;
        std::vector<uint32_t> widths(count);
        for(auto &w:widths)if(!(in>>w)||(w!=1&&w!=2&&w!=4&&w!=8))return 218;
        auto fn=reinterpret_cast<vm::Runner>(dlsym(m.handle,("run_"+std::to_string(i)).c_str()));
        if(!fn)return 999;
        if(!entry_add(m.index,name.c_str(),i))return 2;
        m.entries.push_back({name,std::move(widths),fn});
    }
    return in.eof()&&!m.entries.empty()?0:218;
}
struct Engine::Impl {
    std::map<uint32_t,std::shared_ptr<Module>> active;
    std::deque<std::pair<std::string,std::shared_ptr<Module>>> cache;
    std::vector<vm::Slot> slots=std::vector<vm::Slot>(65536);
    std::vector<uint32_t> live;
    const Entry *find(uint32_t id,const std::string &name)const{
        auto m=active.find(id);
        return m==active.end()?nullptr:m->second->find(name);
    }
};
Engine::Engine():impl(std::make_unique<Impl>()){}
Engine::~Engine()=default;
int Engine::load(uint32_t id,const std::string &source)try{
    if(impl->active.count(id))return 1;
    for(auto &item:impl->cache)if(item.first==source){
        impl->active.emplace(id,item.second);return 0;
    }
    auto m=std::make_shared<Module>();
    int s=compile(*m,source);
    if(s)return s;
    impl->cache.emplace_front(source,m);
    if(impl->cache.size()>4)impl->cache.pop_back();
    impl->active.emplace(id,m);
    return 0;
}catch(const std::bad_alloc &){return 2;}catch(const std::exception &){return 999;}
int Engine::unload(uint32_t id){return impl->active.erase(id)?0:400;}
int Engine::lookup(uint32_t id,const std::string &name,std::vector<uint32_t> &sizes){
    auto e=impl->find(id,name);
    if(!e)return 500;
    sizes=e->widths;return 0;
}
int Engine::launch(uint32_t id,const std::string &name,const Shape &s,
        const std::vector<uint64_t>&args,const std::vector<Buffer>&buffers){
    auto e=impl->find(id,name);
    if(!e)return 500;
    if(e->widths.size()!=args.size())return 1;
    // Dimensions are validated by valid_shape before the wire invocation.
    uint64_t blocks=uint64_t(s.grid[0])*s.grid[1]*s.grid[2];
    uint64_t lanes=uint64_t(s.block[0])*s.block[1]*s.block[2];
    if(!blocks||!lanes||lanes>1024||blocks>(1u<<27)/lanes)return 701;
    for(auto tag:impl->live)impl->slots[tag]={};
    impl->live.clear();
    for(auto &b:buffers){
        uint64_t tag=b.base>>32;
        if(!tag||tag>=impl->slots.size()||uint32_t(b.base))return 700;
        impl->live.push_back(tag);impl->slots[tag]={b.data,b.size};
    }
    vm::Grid g{impl->slots.data(),args.data(),s.grid[0],s.grid[1],s.grid[2],
               s.block[0],s.block[1],s.block[2],s.shared,vm::now()+30000};
    std::atomic<int> err{0};
    int workers=std::min({omp_get_max_threads(),64,int(blocks)});
    auto run=e->run;
    #pragma omp parallel for schedule(static) if(blocks*lanes>=4096 && workers>1) num_threads(workers)
    for(int64_t b=0;b<int64_t(blocks);b++){
        if(err.load(std::memory_order_relaxed))continue;
        int rc=vm::now()>g.deadline?702:run(&g,b);
        if(rc)err.store(rc,std::memory_order_relaxed);
    }
    return err.load();
}
}
