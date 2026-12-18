// SPDX-License-Identifier: Apache-2.0
#define _GNU_SOURCE
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include "fixture.h"
static void fail(const char *s){perror(s);exit(1);}
int main(int argc,char **argv){
    if(argc!=5) return 2;
    int dirs=atoi(argv[2]);
    bool change=!strcmp(argv[3],"change"), physical=!strcmp(argv[4],"physical");
    if(dirs<10 || dirs>10000 || dirs%10 || (!change && strcmp(argv[3],"create")) ||
       (!physical && strcmp(argv[4],"generated"))) return 2;
    if(!change && mkdir(argv[1],0700)) fail("mkdir");
    struct statvfs fs;
    if(statvfs(argv[1],&fs)) fail("statvfs");
    uint64_t need=(uint64_t)dirs*(physical?10000:2);
    if(!change && fs.f_files && fs.f_favail<need+10000){
        fprintf(stderr,"Not enough free inodes for this fixture.\n");return 2;
    }
    int root=open(argv[1],O_DIRECTORY|O_NOFOLLOW|O_RDONLY);
    if(root<0) fail("root");
    for(int d=0;d<dirs;d+=change?10:1){
        char dir[]="d0000"; digits(dir+1,d);
        if(!change && mkdirat(root,dir,0700)) fail("leaf");
        int fd=openat(root,dir,O_RDONLY|O_NOFOLLOW|O_DIRECTORY);
        if(fd<0) fail("openat");
        for(int i=0;i<(physical?(change?1000:9999):1);i++){
            char p[15],q[15]; name_of(p,d,i,false);
            if(change){
                name_of(q,d,i,true);
                if(renameat2(fd,p,fd,q,RENAME_NOREPLACE)) fail("rename");
            }else{
                int f=openat(fd,p,O_WRONLY|O_CREAT|O_EXCL,0600);
                if(f<0 || close(f))fail("create");
            }
        }
        close(fd);
    }
    close(root);
    return 0;
}
