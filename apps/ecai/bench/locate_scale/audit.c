// SPDX-License-Identifier: Apache-2.0
// Optional exhaustive cross-check and a separate warm ELP open-time probe.
// Use the existing C reader directly to avoid the CLI's 1M output cap.
#define main elocate_main
#include "../../c_src/elocate_native.c"
#undef main
#include <sys/wait.h>
#include "fixture.h"
struct audit {
    const char *root;
    size_t len;
    int dirs;
    unsigned count;
    unsigned char *seen;
};
static void check(bool ok,const char *what) {
    if(!ok){fprintf(stderr,"audit failed: %s\n",what);exit(1);}
}
static int accept_name(void *ctx,const char *path,unsigned kind,uint32_t rid) {
    struct audit *a=ctx;
    size_t n=strlen(path);
    const char *s=path+a->len;
    check(!rid && (n==a->len+6 || n==a->len+21) && !memcmp(path,a->root,a->len) &&
          s[0]=='/' && s[1]=='d',"root");
    int d=number(s+2),i=9999;
    check(d>=0 && d<a->dirs,"leaf");
    if(s[6]) {
        i=number(s+13);
        check(kind!=2 && s[6]=='/' && i>=0 && i<9999,"file");
        char expected[15];name_of(expected,d,i,true);
        check(!strcmp(expected,s+7),"changed filename");
    }else check(kind!=1,"directory");
    unsigned k=d*10000+i,mask=1u<<(k%8);
    check(!(a->seen[k/8]&mask),"duplicate");
    a->seen[k/8]|=mask; a->count++;
    return 0;
}
static double tick(void){
    struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return t.tv_sec*1000.0+t.tv_nsec/1e6;
}
static void walk_ep(struct audit *a,const char *state) {
    struct ep_view v={0};
    check(ep_read(state,&v),"ELP1");
    unsigned char *bits=malloc(((size_t)v.h->nb+7)/8);
    check(bits!=NULL,"alloc");
    memset(bits,255,((size_t)v.h->nb+7)/8);
    struct query q={.term=a->root};
    check(!ep_range(&v,&q,accept_name,a,bits,0,v.h->nb),"block scan");
    ep_close(&v);free(bits);
    printf(",\"warm_open_ms\":[");
    for(int i=0;i<5;i++){
        double start=tick();
        check(ep_read(state,&v),"probe");
        double elapsed=tick()-start;
        ep_close(&v);printf("%s%.4f",i?",":"",elapsed);
    }
    printf("]");
}
static void walk_other(struct audit *a,const char *exe,const char *db){
    char token[PATH_MAX]; int fds[2];
    check(snprintf(token,sizeof token,"%s/",a->root)<(int)sizeof token && !pipe(fds),"pipe");
    pid_t child=fork();check(child>=0,"fork");
    if(!child){
        if(dup2(fds[1],1)<0)_exit(2);
        close(fds[0]);close(fds[1]);
        execlp(exe,exe,"-0","-d",db,"--",token,(char*)NULL);
        _exit(127);
    }
    close(fds[1]);FILE *f=fdopen(fds[0],"rb");check(f!=NULL,"fdopen");
    char *p=NULL;size_t len=0;ssize_t n;
    while((n=getdelim(&p,&len,0,f))!=-1){
        check(p[n-1]==0,"delimiter"); accept_name(a,p,0,0);
    }
    check(feof(f),"read");free(p);fclose(f);
    int status;check(waitpid(child,&status,0)==child && status==0,"query exit");
}
int main(int argc,char **argv){
    check(argc==5,"ENGINE DATABASE TREE DIRS");
    int dirs=atoi(argv[4]);check(dirs>=10 && dirs<=10000,"size");
    struct audit a={.root=argv[3],.len=strlen(argv[3]),.dirs=dirs,.seen=calloc(dirs,1250)};
    check(a.seen!=NULL,"allocation");
    printf("{\"expected\":%d",dirs*10000);
    if(!strcmp(argv[1],"elocate")) walk_ep(&a,argv[2]);
    else walk_other(&a,argv[1],argv[2]);
    check(a.count==(unsigned)dirs*10000,"incomplete index");
    printf(",\"verified\":%u}\n",a.count);free(a.seen);return 0;
}
