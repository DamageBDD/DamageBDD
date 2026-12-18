// SPDX-License-Identifier: Apache-2.0
// No shell. Start a simultaneous wave of CLI processes, wait4 each, then
// validate NUL-delimited stdout outside the timer. Test files stay private.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "fixture.h"
static void die(const char *s){perror(s);exit(1);}
static void require(bool ok,const char *why){if(!ok){fprintf(stderr,"%s\n",why); exit(2);}}
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return 1e3*t.tv_sec+t.tv_nsec/1e6;}
static double ms(struct timeval t){return t.tv_sec*1e3+t.tv_usec/1e3;}
static long residency(int fd,off_t size) {
    long n=(size+4095)/4096,count=0;
    unsigned char *vec=malloc(n);
    void *p=mmap(NULL,size,PROT_READ,MAP_SHARED,fd,0);
    if(!vec||p==MAP_FAILED||mincore(p,size,vec))die("mincore");
    for(long i=0;i<n;i++)count+=vec[i]&1;
    free(vec); munmap(p,size); return count;
}
static long prepare(int fd,off_t size,bool cold) {
    if(fsync(fd))die("fsync");
    long pages=(size+4095)/4096;
    if(cold){
        for(int i=0;i<12;i++){
            int err=posix_fadvise(fd,0,0,POSIX_FADV_DONTNEED);
            if(err){errno=err;die("DONTNEED");}
            if(!residency(fd,size))return 0;
            usleep(50000);
        }
        require(false,"Index pages stayed resident. Refusing a false cold result.");
    }
    static char buf[1<<20];
    ssize_t n; while((n=read(fd,buf,sizeof buf))>0){}
    if(n<0)die("warm");
    long r=residency(fd,size);
    require(r==pages,"Index not fully warm");
    return r;
}
static int verify(FILE *f,const char *root,int dirs,const char *term) {
    // Terms have known multiplicities. Exact unique members + cardinality
    // proves equality, including the 1,000,000-row broad query.
    int expected=!strcmp(term,".erl")?dirs*100:!strcmp(term,"-3489.dat")?dirs:
        !strcmp(term,"b0000-")?1000:!strcmp(term,"a0000-")?8999:
        !strcmp(term,"missing_k9")?0:!strcmp(term,"a0000-0000.erl")?0:
        !strcmp(term,"a0001-0042.dat")?1:-1;
    require(expected>=0,"unknown token");
    unsigned char *seen=calloc((size_t)dirs*10000/8,1);
    if(!seen)die("calloc");
    rewind(f); char *s=NULL;size_t cap=0,n=strlen(root);ssize_t bytes;
    int count=0;
    while((bytes=getdelim(&s,&cap,0,f))!=-1){
        require(bytes==(ssize_t)n+22 && !s[bytes-1] && !memcmp(s,root,n) &&
            !memcmp(s+n,"/d",2) && s[n+6]=='/' && strstr(s+n,term),"bad path");
        int d=number(s+n+2),i=number(s+n+13);
        require(d>=0&&d<dirs&&i>=0&&i<9999,"bad id");
        char want[15];name_of(want,d,i,true);
        require(!strcmp(want,s+n+7),"unexpected name");
        int key=d*10000+i,mask=1<<(key%8);
        require(!(seen[key/8]&mask),"duplicate");
        seen[key/8]|=mask; ++count;
    }
    if(count!=expected)fprintf(stderr,"%s expected %d got %d\n",term,expected,count);
    require(feof(f)&&count==expected,"response incomplete");
    free(s);free(seen);return count;
}

int main(int argc,char **argv){
    require(argc>=10 && sysconf(_SC_PAGESIZE)==4096,"phase db dirs root repeats shim command ... @ tokens");
    const char *phase=argv[1],*db=argv[2],*root=argv[4],*shim=argv[6];
    int dirs=atoi(argv[3]),rounds=atoi(argv[5]);
    int split=7;while(split<argc&&strcmp(argv[split],"@"))split++;
    require(split<argc && dirs>=10 && dirs<=10000 && rounds>0,"invalid arguments");
    int q=argc-split-1,w=q?q:1;
    require(w<=16 && w*rounds<=1000,"wave too large");
    FILE *out[16]; int pipefd[2],received[16];
    struct stat st;long resident=-1,pages=-1;
    if(q){
        int fd=open(db,O_RDONLY|O_NOFOLLOW);
        if(fd<0||fstat(fd,&st))die("index");
        require(st.st_uid==geteuid()&&st.st_size>0,"not a private index");
        pages=(st.st_size+4095)/4096;
        resident=prepare(fd,st.st_size,!strcmp(phase,"cold"));
        close(fd);
    }
    double total=0,user=0,sys=0;long rss=0,max=0,maj=0,min=0,io=0;
    long long hits=0; int runs=w*rounds;
    for(int r=0;r<rounds;r++){
        if(pipe(pipefd))die("pipe");
        for(int j=0;j<w;j++){
            out[j]=tmpfile(); if(!out[j])die("tmpfile");
            received[j]=0;
        }
        double begin=now();
        for(int j=0;j<w;j++){
            int pid=fork(); if(pid<0)die("fork");
            if(!pid){
                close(pipefd[1]); char b;
                if(read(pipefd[0],&b,1)!=0)_exit(112);
                close(pipefd[0]);
                if(dup2(fileno(out[j]),STDOUT_FILENO)<0)_exit(113);
                for(int k=0;k<w;k++)close(fileno(out[k]));
                if(!q && strcmp(shim,"-")){
                    setenv("SCALE_TREE",root,1);setenv("LD_PRELOAD",shim,1);
                }
                argv[split]=q?argv[split+1+(j+r)%q]:NULL;
                argv[split+1]=NULL;
                execvp(argv[7],argv+7);perror("exec");_exit(127);
            }
            received[j]=pid;
        }
        close(pipefd[0]);close(pipefd[1]);
        long wave=0;
        for(int j=0;j<w;j++){
            int status;struct rusage usage;
            if(wait4(received[j],&status,0,&usage)<0)die("wait4");
            require(WIFEXITED(status) && (WEXITSTATUS(status)==0 ||
                (q && WEXITSTATUS(status)==1 && !strstr(argv[7],"elocate") &&
                 (!strcmp(argv[split+1+(j+r)%q],"missing_k9")||
                  !strcmp(argv[split+1+(j+r)%q],"a0000-0000.erl")))),"command failed");
            user+=ms(usage.ru_utime);sys+=ms(usage.ru_stime);
            wave+=usage.ru_maxrss;if(usage.ru_maxrss>max)max=usage.ru_maxrss;
            min+=usage.ru_minflt;maj+=usage.ru_majflt;io+=usage.ru_inblock;
        }
        total+=now()-begin;
        if(wave>rss)rss=wave;
        for(int j=0;j<w;j++){
            if(q) hits+=verify(out[j],root,dirs,argv[split+1+(j+r)%q]);
            else if(strstr(argv[7],"elocate")){
                char s[512],count[64]; rewind(out[j]);
                snprintf(count,sizeof count,"\"count\":%d,",dirs*10000);
                require(fgets(s,sizeof s,out[j]) && strstr(s,count),"wrong elocate index size");
            }
            fclose(out[j]);
        }
    }
    if(stat(db,&st))die("db");
    printf("{\"wall_ms\":%.4f,\"user_ms\":%.4f,\"sys_ms\":%.4f,\"cpu_pct\":%.2f,"
      "\"max_rss_kib\":%ld,\"wave_sum_peak_kib\":%ld,\"minflt\":%ld,\"majflt\":%ld,"
      "\"inblock\":%ld,\"workers\":%d,\"processes\":%d,\"qps\":%.3f,\"hits\":%lld,"
      "\"bytes\":%ld,\"resident\":%ld,\"pages\":%ld}\n",total,user,sys,
      (user+sys)*100/total,max,rss,min,maj,io,w,runs,q?1000*runs/total:0,hits,(long)st.st_size,resident,pages);
}
