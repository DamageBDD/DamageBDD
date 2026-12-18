// SPDX-License-Identifier: Apache-2.0
// Linux glibc x86-64 fixture. Pass through every real directory entry.
// Expand the marker in each benchmark leaf into 9998 additional regular
// entries only during indexing. Never used for query processes.
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <unistd.h>
#include <limits.h>
#include "fixture.h"
_Static_assert(sizeof(struct dirent)==sizeof(struct dirent64),"64-bit dirent required");
static _Thread_local struct {
    DIR *stream;
    int leaf, next;
    bool changed;
    struct dirent e;
} state;
static struct dirent *entry(DIR *s,bool large) {
    if(state.stream==s && state.next>0 && state.next<=9998) {
        int i=state.next++;
        struct dirent *e=&state.e;
        e->d_type=DT_REG; e->d_ino=1000000ULL+state.leaf*10000+i;
        e->d_off=i; e->d_reclen=40;
        name_of(e->d_name,state.leaf,i,state.changed);
        if(i==9998) state.stream=NULL;
        return e;
    }
    static _Thread_local struct dirent *(*fn[2])(DIR*);
    if(!fn[large]) fn[large]=dlsym(RTLD_NEXT,large?"readdir64":"readdir");
    struct dirent *e=fn[large](s);
    if(!e || (e->d_name[0]!='a' && e->d_name[0]!='b') ||
       strlen(e->d_name)!=14 || strcmp(e->d_name+5,"-0000.erl")) return e;
    int saved=errno;
    char link[64],path[PATH_MAX],expected[PATH_MAX];
    const char *root=getenv("SCALE_TREE");
    int d=number(e->d_name+1);
    snprintf(link,sizeof link,"/proc/self/fd/%d",dirfd(s));
    ssize_t n=readlink(link,path,sizeof path-1);
    if(n>0 && d>=0 && root && snprintf(expected,sizeof expected,"%s/d%04d",root,d)==n &&
       !memcmp(path,expected,n)) {
        state.stream=s; state.leaf=d; state.next=1; state.changed=e->d_name[0]=='b';
    }
    errno=saved;
    return e;
}
struct dirent *readdir(DIR *s) { return entry(s,false); }
struct dirent64 *readdir64(DIR *s) { return (struct dirent64 *)entry(s,true); }
