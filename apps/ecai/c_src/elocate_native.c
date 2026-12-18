// SPDX-License-Identifier: Apache-2.0
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include <sqlite3.h>
#include <dlfcn.h>
#include <getopt.h>
#include <sys/file.h>

struct query {
    const char *term;
    int limit;
    bool folded, json, nul, snapshot, include_offline;
};

static bool enabled(const char *key) {
    const char *s = getenv(key);
    return s && strcmp(s, "1") == 0;
}

// Never follow a replaced directory anywhere in a registered path.
static int open_dir(const char *path) {
    if (!path || *path != '/') return -1;
    const int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    char *s = strdup(path);
    if (!s) return -1;
    int fd = open("/", flags);
    char *save = NULL;
    for (char *p = strtok_r(s, "/", &save); p && fd >= 0; p = strtok_r(NULL, "/", &save)) {
        int child = openat(fd, p, flags);
        close(fd);
        fd = child;
    }
    free(s);
    return fd;
}

static bool ascii_only(const char *s, bool printable) {
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p)
        if (*p >= 128 || (printable && (*p < ' ' || *p == 127))) return false;
    return true;
}

static bool private_path(const struct stat *st) {
    return st->st_uid == geteuid() && !(st->st_mode & 077);
}

static bool rs_utf8(const char *s)
{
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        unsigned c = *p++;
        if (c < 0x80) continue;
        if (c < 0xc2 || c > 0xf4 ||
            (c == 0xe0 && *p < 0xa0) || (c == 0xed && *p >= 0xa0) ||
            (c == 0xf0 && *p < 0x90) || (c == 0xf4 && *p >= 0x90))
            return false;
        int n = c < 0xe0 ? 1 : c < 0xf0 ? 2 : 3;
        while (n--) if ((*p++ & 0xc0) != 0x80) return false;
    }
    return true;
}

static bool rs_number(sqlite3_stmt *q, int col, uintmax_t value)
{
    char expected[32];
    int n = snprintf(expected, sizeof expected, "%" PRIuMAX, value);
    const unsigned char *s = sqlite3_column_text(q, col);
    return s && sqlite3_column_bytes(q, col) == n && !memcmp(expected, s, (size_t)n);
}

static bool rs_time(sqlite3_int64 ns, struct timespec ts)
{
    // Avoid overflow on dates outside the database timestamp range.
    return (__int128)ts.tv_sec * 1000000000 + ts.tv_nsec == ns;
}

static const char *column(sqlite3_stmt *row, int i) {
    const char *s = (const char *)sqlite3_column_text(row, i);
    return s && strlen(s) == (size_t)sqlite3_column_bytes(row, i) ? s : NULL;
}

static bool same_file(sqlite3_stmt *row, int i, const struct stat *st) {
    return rs_number(row, i, st->st_dev) && rs_number(row, i+1, st->st_ino);
}

static bool online_root(sqlite3_stmt *row) {
    struct stat st;
    int fd = open_dir(column(row, 9));
    if (fd < 0) return false;
    bool ok = !fstat(fd, &st) && same_file(row, 10, &st);
    close(fd);
    return ok;
}

static void json_string(FILE *out, const char *s) {
    fputc('"', out);
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        if (*p == '"' || *p == '\\') fputc('\\', out);
        if (*p < 32) fprintf(out, "\\u%04x", *p);
        else fputc(*p, out);
    }
    fputc('"', out);
}

static void json_hit(FILE *out, sqlite3_stmt *row, const char *path, const char *kind,
                     const struct stat *st, bool comma) {
    const char *digest = row ? column(row, 7) : NULL;
    if (comma) fputc(',', out);
    fputs("{\"path\":", out);
    json_string(out, path);
    fprintf(out, ",\"size\":%jd,\"kind\":\"%s\",\"sha256\":", (intmax_t)st->st_size, kind);
    if (digest && same_file(row, 2, st) && st->st_size == sqlite3_column_int64(row, 4) &&
        rs_time(sqlite3_column_int64(row, 5), st->st_mtim) &&
        rs_time(sqlite3_column_int64(row, 6), st->st_ctim)) json_string(out, digest);
    else fputs("null", out);
    fputs(",\"offline\":false,\"verified\":false}", out);
}

// The library is loaded only for case-insensitive operations. Keep the
// ordinary, case-sensitive path free of locale and Unicode setup.
static char *(*fold_utf8)(const char *,long);
static void (*release_utf8)(void *);
static bool init_fold(void) {
    void *lib=dlopen("libglib-2.0.so.0",RTLD_LAZY|RTLD_LOCAL);
    if (!lib) return false;
    fold_utf8=dlsym(lib,"g_utf8_casefold");
    release_utf8=dlsym(lib,"g_free");
    return fold_utf8 && release_utf8;
}

static bool text_match(const char *path,const char *term,bool folded) {
    if (!folded) return strstr(path,term)!=NULL;
    if (ascii_only(path,false) && ascii_only(term,false)) return strcasestr(path,term)!=NULL;
    char *a=fold_utf8(path,-1), *b=fold_utf8(term,-1);
    bool hit=a && b && strstr(a,b);
    release_utf8(a); release_utf8(b);
    return hit;
}

#include "elocate_postings.h"
#include "elocate_snapshot.h"
#include "elocate_content.h"
static bool publish_sqlite(sqlite3 *,const char *);
#include "elocate_catalog.h"

static bool generation(sqlite3 *db,unsigned char token[16]) {
    sqlite3_stmt *s=NULL;
    bool ok=cat_prepare(db,&s,"SELECT token FROM elocate_generation WHERE id=1") &&
            sqlite3_step(s)==SQLITE_ROW && sqlite3_column_type(s,0)==SQLITE_BLOB &&
            sqlite3_column_bytes(s,0)==16;
    if (ok) memcpy(token,sqlite3_column_blob(s,0),16);
    sqlite3_finalize(s);
    return ok && memcmp(token,(unsigned char[16]){0},16);
}

// Called inside the write transaction. Rename before COMMIT so that a
// concurrent reader or an interrupted writer can at worst force a SQL scan.
// Other catalogue writers invalidate the token via triggers.
static bool publish_sqlite(sqlite3 *db,const char *state) {
    if (!cat_sql(db,"CREATE TABLE IF NOT EXISTS elocate_generation(id INTEGER PRIMARY KEY,token BLOB);"
                    "INSERT OR REPLACE INTO elocate_generation VALUES(1,randomblob(16));")) return false;
    const char *tables[]={"entries","roots"},*actions[]={"INSERT","UPDATE","DELETE"};
    for (int i=0;i<2;i++) for (int j=0;j<3;j++) {
        char sql[350];
        snprintf(sql,sizeof sql,"CREATE TRIGGER IF NOT EXISTS elocate_invalidate_%s_%s "
            "AFTER %s ON %s BEGIN DELETE FROM elocate_generation; END;",
            tables[i],actions[j],actions[j],tables[i]);
        if (!cat_sql(db,sql)) return false;
    }
    struct ep_builder b={0};
    sqlite3_stmt *r=NULL,*e=NULL;
    bool ok=false;
    if (!generation(db,b.h.token) ||
        !cat_prepare(db,&r,"SELECT id,path,dev,ino,hash FROM roots ORDER BY path||'/'") ||
        !cat_prepare(db,&e,"SELECT path,kind FROM entries WHERE root=? ORDER BY path")) goto done;
    int rc;
    while ((rc=sqlite3_step(r))==SQLITE_ROW) {
        const char *path=column(r,1), *dev=column(r,2), *ino=column(r,3);
        if (!path || !dev || !ino ||
            !ep_root_add(&b,path,strtoull(dev,NULL,10),strtoull(ino,NULL,10),sqlite3_column_int(r,4)) ||
            sqlite3_bind_int64(e,1,sqlite3_column_int64(r,0))!=SQLITE_OK) goto done;
        int step;
        while ((step=sqlite3_step(e))==SQLITE_ROW) {
            const char *name=column(e,0),*kind=column(e,1);
            if (!kind || !name || !snap_within(name,path) ||
                !ep_add(&b,name,!strcmp(kind,"file")?1:2,b.h.nr-1)) goto done;
        }
        if (step!=SQLITE_DONE || sqlite3_reset(e)!=SQLITE_OK) goto done;
    }
    ok=rc==SQLITE_DONE && ep_write(&b,state);
done:
    sqlite3_finalize(r); sqlite3_finalize(e); ep_free(&b);
    return ok;
}

static bool root_stat(const char *name,struct stat *st) {
    int fd=open_dir(name);
    if (fd<0) return false;
    bool ok=!fstat(fd,st);
    close(fd);
    return ok;
}
static bool connected(const struct ep_view *v,uint32_t i) {
    struct stat st;
    return root_stat(ep_path(v,i),&st) && st.st_dev==v->r[i].dev && st.st_ino==v->r[i].ino;
}

static bool present(const char *state,const char *file) {
    char path[PATH_MAX];
    struct stat st;
    return snprintf(path,sizeof path,"%s/%s",state,file)>=(int)sizeof path ||
           !lstat(path,&st) || errno!=ENOENT;
}

static bool compact_view(const char *state,struct ep_view *v) {
    if (ep_read(state,v) && v->h->nr==1 && !memcmp(v->h->token,(unsigned char[16]){0},16))
        return true;
    ep_close(v);
    return false;
}

static int compact_op(const char *state,const char *op,const char *path,bool json,bool quiet) {
    struct ep_view v={0};
    struct ep_builder b={0};
    int result=2;
    bool old=present(state,"paths.elp");
    if (old && !compact_view(state,&v)) return 2;
    const char *root=old ? ep_path(&v,0) : path;
    if (!root || (path && strcmp(path,root))) {
        ct_error="A paths-only index supports one root. Set ECAI_LOCATE_HOME for a different index.";
        goto done;
    }
    bool online=!old || connected(&v,0);
    cat_root r={.path=(char *)root,.online=online};
    if (old) { r.count=v.h->total; r.scanned_at=v.h->when; }
    if (!strcmp(op,"forget")) {
        char file[PATH_MAX];
        if (!old || snprintf(file,sizeof file,"%s/paths.elp",state)>=(int)sizeof file ||
            unlink(file)) goto done;
        if (!quiet) cat_report(NULL,0,json,false,false);
        result=0;
        goto done;
    }
    if (!strcmp(op,"index") && !online) goto done;
    if (online && strcmp(op,"status")) {
        struct stat st,after;
        if (!root_stat(root,&st) || (old && (st.st_dev!=v.r[0].dev || st.st_ino!=v.r[0].ino)) ||
            !ep_root_add(&b,root,st.st_dev,st.st_ino,false) ||
            !snapshot_walk(&b,ep_add,state,root,0) || !root_stat(root,&after) ||
            st.st_dev!=after.st_dev || st.st_ino!=after.st_ino || !ep_write(&b,state)) goto done;
        r.count=b.h.total; r.scanned_at=b.h.when;
    }
    if (!quiet) cat_report(&r,1,json,false,!strcmp(op,"update"));
    result=0;
done:
    ep_close(&v); ep_free(&b);
    return result;
}

static int catalogue(const char *state,const char *op,const char *path,int hash,
                     bool json,bool quiet,bool paths_only) {
    int lock=-1,rc=2;
    if (strcmp(op,"status")) {
        char file[PATH_MAX];
        if (snprintf(file,sizeof file,"%s/write.lock",state)>=(int)sizeof file) return 2;
        lock=open(file,O_CLOEXEC|O_NOFOLLOW|O_CREAT|O_RDWR,0600);
        struct stat st;
        if (lock<0 || fstat(lock,&st) || !S_ISREG(st.st_mode) ||
            !private_path(&st) || st.st_nlink!=1 || flock(lock,LOCK_EX)) goto done;
    }
    bool sql=present(state,"index.sqlite3");
    if ((sql && paths_only) || (!sql && (paths_only || present(state,"paths.elp")) && hash==1)) {
        ct_error="Keep paths-only and full catalogues in separate ECAI_LOCATE_HOME directories.";
    } else if (!sql && (paths_only || present(state,"paths.elp"))) {
        rc=compact_op(state,op,path,json,quiet);
    } else if (!sql && !strcmp(op,"update")) {
        if (!quiet) cat_report(NULL,0,json,false,true);
        rc=0;
    } else rc=cat_command(state,op,path,hash,json,quiet);
done:
    if (lock>=0) close(lock);
    return rc;
}

static int watch_update(const char *state) {
    return catalogue(state,"update",NULL,-1,false,true,false);
}

static int watch_roots(const char *state,char ***paths) {
    *paths=NULL;
    if (!present(state,"index.sqlite3")) {
        if (!present(state,"paths.elp")) return 0;
        struct ep_view v={0};
        if (!compact_view(state,&v)) return -1;
        bool online=connected(&v,0);
        if (online) {
            *paths=calloc(1,sizeof(char *));
            if (*paths) (*paths)[0]=strdup(ep_path(&v,0));
        }
        ep_close(&v);
        if (!online) return 0;
        if (*paths && (*paths)[0]) return 1;
        free(*paths); *paths=NULL;
        return -1;
    }
    sqlite3 *db=NULL;
    cat_root *roots=NULL;
    size_t n=0;
    int count=0;
    if (!cat_open(state,false,&db)) return -1;
    if (!cat_load(db,&roots,&n) || !(*paths=calloc(n+1,sizeof(char*)))) count=-1;
    for (size_t i=0;i<n;i++) {
        if (count>=0 && roots[i].online) (*paths)[count++]=roots[i].path;
        else free(roots[i].path);
        free(roots[i].dev); free(roots[i].ino);
    }
    free(roots);
    sqlite3_close(db);
    return count;
}

#include "elocate_watch.h"

struct results {
    struct ep_bytes *batch;
    const struct ep_view *v;
    const struct query *q;
    sqlite3_stmt *lookup;
    uint32_t root;
    int rootfd, parentfd, count;
    size_t rootlen,parentlen;
    char parent[PATH_MAX];
    bool truncated,online;
};

static void reset_parent(struct results *r) {
    if (r->parentfd>=0) close(r->parentfd);
    r->parentfd=-1;
    r->parentlen=0;
}

// Pin the verified root and one parent for adjacent siblings. Each matched
// basename is stat'ed separately, with no symlink traversal at any level.
static bool live_path(struct results *r,const char *path,unsigned kind,struct stat *st) {
    const char *slash=strrchr(path,'/');
    if (!slash || !slash[1]) return false;
    size_t len=slash==path?1:(size_t)(slash-path);
    if (len!=r->parentlen || memcmp(path,r->parent,len)) {
        reset_parent(r);
        memcpy(r->parent,path,len);
        r->parent[len]=0;
        if (r->rootfd<0) r->parentfd=open_dir(r->parent);
        else {
            if (len<r->rootlen) return false;
            char *start=r->parent+r->rootlen;
            int fd=dup(r->rootfd);
            while (fd>=0 && *start) {
                if (*start=='/') ++start;
                char *s=strchr(start,'/');
                if (s) *s=0;
                int next=strcmp(start,"..") ?
                    openat(fd,start,O_CLOEXEC|O_DIRECTORY|O_NOFOLLOW|O_RDONLY) : -1;
                close(fd);
                fd=next;
                if (!s) break;
                *s='/'; start=s;
            }
            r->parentfd=fd;
        }
        if (r->parentfd<0) return false;
        r->parentlen=len;
    }
    return !fstatat(r->parentfd,slash+1,st,AT_SYMLINK_NOFOLLOW) &&
           (kind==1 ? S_ISREG(st->st_mode) : S_ISDIR(st->st_mode));
}

static int output_hit(struct results *r,const char *path,unsigned kind,sqlite3_stmt *row) {
    const struct query *q=r->q;
    struct stat st={0};
    if (!q->snapshot) {
        if (!r->online && !q->include_offline) return 0;
        if (r->online && !live_path(r,path,kind,&st)) return 0;
    }
    if (r->count>=q->limit) { r->truncated=true; return 1; }
    if (r->batch) {
        if (!ep_push(r->batch,path,strlen(path)+1)) return 2;
        return ++r->count>=q->limit;
    }
    if (q->json) {
        if (r->lookup) {
            row=r->lookup;
            if (sqlite3_reset(row)!=SQLITE_OK ||
                sqlite3_bind_text(row,1,path,-1,SQLITE_TRANSIENT)!=SQLITE_OK ||
                sqlite3_step(row)!=SQLITE_ROW) return 2;
        }
        const char *type=kind==1?"file":"dir";
        if (r->online) json_hit(stdout,row,path,type,&st,r->count>0);
        else {
            if (r->count) putchar(',');
            fputs("{\"path\":",stdout);
            json_string(stdout,path);
            printf(",\"kind\":\"%s\",\"offline\":true,\"verified\":false,\"size\":",type);
            if (row) printf("%lld",sqlite3_column_int64(row,4));
            else fputs("null",stdout);
            fputs(",\"sha256\":",stdout);
            if (row && column(row,7)) json_string(stdout,column(row,7));
            else fputs("null",stdout);
            putchar('}');
        }
    } else if (q->nul) {
        size_t n=strlen(path)+1;
        if (fwrite_unlocked(path,1,n,stdout)!=n) return 2;
    } else {
        if (!r->online && !q->snapshot) fputs("[offline] ",stdout);
        if (ascii_only(path,true)) fputs_unlocked(path,stdout);
        else ct_display(stdout,path);
        putchar_unlocked('\n');
    }
    ++r->count;
    return !q->json && r->count>=q->limit;
}

static int index_hit(void *ctx,const char *path,unsigned kind,uint32_t root) {
    struct results *r=ctx;
    if (!r->q->snapshot && r->root!=root) {
        reset_parent(r);
        if (r->rootfd>=0) close(r->rootfd);
        r->root=root;
        r->rootlen=r->v->r[root].len;
        r->rootfd=open_dir(ep_path(r->v,root));
        struct stat st;
        r->online=r->rootfd>=0 && !fstat(r->rootfd,&st) &&
                  st.st_dev==r->v->r[root].dev && st.st_ino==r->v->r[root].ino;
    }
    return output_hit(r,path,kind,NULL);
}

#include "elocate_parallel.h"

static int sql_scan(sqlite3 *db,struct results *r) {
    sqlite3_stmt *s=NULL;
    if (!cat_prepare(db,&s,"SELECT e.path,e.kind,e.dev,e.ino,e.size,e.mtime_ns,e.ctime_ns,"
           "e.sha256,e.root,r.path,r.dev,r.ino FROM entries e JOIN roots r ON r.id=e.root"
           " ORDER BY e.path")) return 2;
    int rc,ret=0;
    while ((rc=sqlite3_step(s))==SQLITE_ROW) {
        const char *path=column(s,0),*kind=column(s,1);
        if (!path || !kind || !column(s,9) || !snap_within(path,column(s,9))) break;
        if (!text_match(path,r->q->term,r->q->folded)) continue;
        r->online=r->q->snapshot || online_root(s);
        ret=output_hit(r,path,!strcmp(kind,"file")?1:2,s);
        if (ret) break;
    }
    sqlite3_finalize(s);
    return ret==1 || rc==SQLITE_DONE ? 0 : 2;
}

static int search(const char *state,const struct query *q) {
    sqlite3 *db=NULL;
    struct ep_view v={0};
    struct results r={.v=&v,.q=q,.root=UINT32_MAX,.rootfd=-1,.parentfd=-1};
    int rc=2;
    bool indexed=false;
    if (present(state,"index.sqlite3")) {
        unsigned char token[16];
        if (!cat_open(state,false,&db) || !cat_sql(db,"BEGIN")) goto done;
        indexed=generation(db,token) && ep_read(state,&v) && !memcmp(token,v.h->token,16);
        if (indexed && q->json && !cat_prepare(db,&r.lookup,
            "SELECT path,kind,dev,ino,size,mtime_ns,ctime_ns,sha256 FROM entries WHERE path=?")) goto done;
    } else if (present(state,"paths.elp")) {
        if (!compact_view(state,&v)) goto done;
        indexed=true;
    }
    if (!indexed && enabled("ECAI_LOCATE_REQUIRE_POSTINGS")) goto done;
    if (q->json) fputs("{\"results\":[",stdout);
    rc=indexed ? ep_visit(&r) : db ? sql_scan(db,&r) : 0;
    if (q->json) printf("],\"truncated\":%s}\n",r.truncated?"true":"false");
done:
    reset_parent(&r);
    if (r.rootfd>=0) close(r.rootfd);
    sqlite3_finalize(r.lookup);
    ep_close(&v);
    sqlite3_close(db);
    return rc;
}

struct options {
    struct query q;
    const char *op,*arg;
    int hash,interval,daily;
    int64_t min_size;
    bool managed,paths_only;
};

static int64_t parse_size(const char *s,bool units) {
    if (!s || *s<'0' || *s>'9') return -1;
    char *end;
    errno=0;
    int64_t v=strtoll(s,&end,10);
    if (errno || (!units && *end)) return -1;
    if (units && *end) {
        const char *prefix="kmgt";
        const char *k=strchr(prefix,ep_lower(*end));
        if (k) {
            ++end;
            for (int i=0;i<=k-prefix;i++) {
                if (v>INT64_MAX/1024) return -1;
                v*=1024;
            }
        }
        if (*end && strcasecmp(end,"b") && strcasecmp(end,"ib")) return -1;
    }
    return v;
}
static bool parse(int argc,char **argv,struct options *o) {
    static const struct option opts[]={
        {"index",1,NULL,1},{"forget",1,NULL,1},{"update",0,NULL,1},{"status",0,NULL,1},
        {"identity",1,NULL,1},{"same-as",1,NULL,1},{"sha256",1,NULL,1},{"run",1,NULL,1},
        {"history",1,NULL,1},{"duplicates",0,NULL,1},{"watch",0,NULL,1},
        {"hash",0,NULL,2},{"no-hash",0,NULL,3},{"json",0,NULL,4},
        {"paths-only",0,NULL,5},{"include-offline",0,NULL,6},{"snapshot",0,NULL,7},
        {"interval",1,NULL,8},{"rescan-at",1,NULL,9},{"managed",0,NULL,10},
        {"min-size",1,NULL,11},{"ignore-case",0,NULL,'i'},{"limit",1,NULL,'l'},
        {"null",0,NULL,'0'},{"help",0,NULL,'h'},{NULL,0,NULL,0}
    };
    *o=(struct options){.q.limit=1000,.hash=-1,.daily=-1,.min_size=1};
    struct query *q=&o->q;
    bool min=false;
    opterr=0;
    int opt,idx=0;
    int64_t v;
    while ((opt=getopt_long(argc,argv,"il:0h",opts,&idx))!=-1) {
        if (optarg && (!*optarg || !rs_utf8(optarg))) return false;
        switch (opt) {
        case 1: if (o->op) return false;
            o->op=opts[idx].name; o->arg=optarg; break;
        case 2: case 3: if (o->hash!=-1) return false;
            o->hash=(opt==2); break;
        case 4: q->json=true; break;
        case 5: o->paths_only=true; break;
        case 6: q->include_offline=true; break;
        case 7: q->snapshot=true; break;
        case 8: v=parse_size(optarg,false);
            if (v<1 || v>86400) return false;
            o->interval=v; break;
        case 9: {
            if (strlen(optarg)!=5 || optarg[2]!=':' || strspn(optarg,"0123456789")!=2 ||
                strspn(optarg+3,"0123456789")!=2) return false;
            int h=atoi(optarg),m=atoi(optarg+3);
            if (h>23 || m>59) return false;
            o->daily=h*60+m; break;
        }
        case 10: o->managed=true; break;
        case 11: o->min_size=parse_size(optarg,true);
            min=true; if (o->min_size<0) return false;
            break;
        case 'i': q->folded=true; break;
        case 'l': v=parse_size(optarg,false);
            if (v<1 || v>1000000) return false;
            q->limit=v; break;
        case '0': q->nul=true; break;
        case 'h':
            puts("elocate [-i] [-0 | --json] [--snapshot | --include-offline] [-l LIMIT] [--] TEXT\n"
                 "elocate --index DIR [--hash | --no-hash] [--paths-only]\n"
                 "elocate --status | --update | --forget DIR | --watch [--interval SEC] [--rescan-at HH:MM]\n"
                 "elocate --history TEXT | --duplicates [--min-size SIZE] | --same-as FILE\n"
                 "elocate --sha256 HEX | --identity FILE | --run ID\n"
                 "Paths-only keeps one root without history. Use a separate ECAI_LOCATE_HOME.\n"
                 "Snapshot mode returns stored names even if deleted or offline.");
            exit(0);
        default: return false;
        }
    }
    if (!o->op) {
        if (optind+1!=argc || !*argv[optind] || !rs_utf8(argv[optind])) return false;
        q->term=argv[optind++];
        o->op="search";
    }
    const char *op=o->op;
    if (optind!=argc || (q->json && q->nul) ||
        ((o->hash!=-1 || o->paths_only) && strcmp(op,"index")) ||
        (min && strcmp(op,"duplicates")) || (q->limit<2 && !strcmp(op,"duplicates")) ||
        (q->folded && !q->term && strcmp(op,"history")) ||
        (q->snapshot && (q->json || q->include_offline || !q->term)) ||
        (q->include_offline && (!q->term || q->nul)) ||
        (q->nul && !q->term && strcmp(op,"duplicates") && strcmp(op,"same-as") &&
            strcmp(op,"sha256") && strcmp(op,"run")) ||
        ((o->managed || o->interval || o->daily>=0) && strcmp(op,"watch"))) return false;
    if (!o->interval) o->interval=300;
    return true;
}

// Absolute lexical paths also work for --forget when the drive is absent.
// Preserve symlinks for the no-follow checks in open_dir and content_hash.
static bool absolute_name(const char *s,char out[PATH_MAX]) {
    char temp[PATH_MAX],cwd[PATH_MAX];
    if (*s=='/') cwd[0]=0;
    else if (!getcwd(cwd,sizeof cwd)) return false;
    if (snprintf(temp,sizeof temp,"%s%s%s",cwd,*cwd?"/":"",s)>=(int)sizeof temp) return false;
    char *save=NULL;
    size_t n=0;
    for (char *p=strtok_r(temp,"/",&save);p;p=strtok_r(NULL,"/",&save)) {
        if (!strcmp(p,".")) continue;
        if (!strcmp(p,"..")) {
            if (n) while (n && out[--n]!='/') {}
        } else {
            out[n++]='/';
            size_t bytes=strlen(p);
            memcpy(out+n,p,bytes);
            n+=bytes;
        }
    }
    if (!n) out[n++]='/';
    out[n]=0;
    return rs_utf8(out);
}

static bool state_dir(char state[PATH_MAX]) {
    const char *home=getenv("HOME"),*xdg=getenv("XDG_STATE_HOME"),*base=getenv("ECAI_LOCATE_HOME");
    char name[PATH_MAX];
    if (!base || !*base) {
        bool use_xdg=xdg && *xdg;
        const char *dir=use_xdg?xdg:home;
        if (!dir || snprintf(name,sizeof name,"%s%s/ecai/locate",dir,
                             use_xdg?"":"/.local/state")>=(int)sizeof name) return false;
        base=name;
    }
    if (*base!='/' || !absolute_name(base,state) || !strcmp(state,"/")) return false;
    for (char *p=state+1;;p++) {
        if (*p && *p!='/') continue;
        char saved=*p; *p=0;
        struct stat st;
        if ((mkdir(state,0700) && errno!=EEXIST) || lstat(state,&st) || !S_ISDIR(st.st_mode))
            return false;
        if (!saved) return private_path(&st);
        *p=saved;
    }
}

static int execute(struct options *o) {
    char state[PATH_MAX],path[PATH_MAX];
    const char *op=o->op;
    if (!strcmp(op,"index") || !strcmp(op,"forget") ||
        !strcmp(op,"identity") || !strcmp(op,"same-as")) {
        if (!absolute_name(o->arg,path)) return 2;
        o->arg=path;
    }
    if (o->q.folded && !init_fold()) {
        ct_error="Install GLib 2 for Unicode case folding.";
        return 2;
    }
    if ((!strcmp(op,"identity") || !strcmp(op,"same-as") || !strcmp(op,"sha256") ||
         !strcmp(op,"run") || !strcmp(op,"duplicates")) && !ct_load()) {
        ct_error="OpenSSL 3 is required for content verification.";
        return 2;
    }
    if (!strcmp(op,"identity")) return content_command(NULL,op,path,&o->q,0);
    if (!state_dir(state)) {
        ct_error="Expected a private, user-owned state directory without symlinks.";
        return 2;
    }
    if (!strcmp(op,"watch")) return watch_main(state,o->managed,o->interval,o->daily);
    if (!strcmp(op,"search")) return search(state,&o->q);
    if (!strcmp(op,"index") || !strcmp(op,"update") || !strcmp(op,"status") || !strcmp(op,"forget"))
        return catalogue(state,op,o->arg,o->hash,o->q.json,false,o->paths_only);
    sqlite3 *db=NULL;
    if (!cat_open(state,false,&db)) {
        ct_error="This command requires a full catalogue. Use --index DIR with --hash for content queries.";
        return 2;
    }
    int rc=cat_sql(db,"BEGIN") ? content_command(db,op,o->arg,&o->q,o->min_size) : 2;
    sqlite3_close(db);
    return rc;
}

int main(int argc,char **argv) {
    umask(0077);
    if (argc==2 && !strcmp(argv[1],"--native-info")) {
        printf("{\"implementation\":\"elocate-native\",\"postings\":1,"
               "\"marker\":\"ecai-locate/native-install/v2\",\"sqlite\":\"%s\",\"zstd\":\"%s\"}\n",
               sqlite3_libversion(),ZSTD_versionString());
        return 0;
    }
    static char buffer[131072];
    setvbuf(stdout,buffer,_IOFBF,sizeof buffer);
    struct options o;
    bool valid=parse(argc,argv,&o);
    int64_t ms=parse_size(getenv("ECAI_LOCATE_TIMEOUT_MS"),false);
    if (ms>0 && ms<=UINT32_MAX && valid && strcmp(o.op,"watch")) {
        struct itimerval timer={.it_value={ms/1000,(ms%1000)*1000}};
        if (setitimer(ITIMER_REAL,&timer,NULL)) return 2;
    }
    int rc=valid?execute(&o):2;
    if (rc==2) {
        const char *msg=ct_error?ct_error:valid?
            "Locate failed. Check the index, root identity, permissions and available space.":
            "Invalid arguments. Try elocate --help.";
        if (o.q.json || (argc>1 && !strcmp(argv[1],"--json"))) {
            fputs("{\"error\":",stdout);
            json_string(stdout,msg);
            puts("}");
        } else fprintf(stderr,"elocate: %s\n",msg);
    }
    return fflush(stdout) || ferror(stdout) ? 2 : rc;
}
