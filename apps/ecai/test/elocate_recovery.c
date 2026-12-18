// SPDX-License-Identifier: Apache-2.0
// Transaction and migration checks in a disposable directory supplied by
// test_locate.escript. Exercise the actual writer with two open connections.
#define main elocate_main
#include "../c_src/elocate_native.c"
#undef main
#include <assert.h>

static int scalar(sqlite3 *db,const char *sql) {
    sqlite3_stmt *s=NULL;
    assert(cat_prepare(db,&s,sql) && sqlite3_step(s)==SQLITE_ROW);
    int n=sqlite3_column_int(s,0);
    assert(sqlite3_finalize(s)==SQLITE_OK);
    return n;
}

static bool current(sqlite3 *db,const char *state) {
    unsigned char token[16];
    struct ep_view v={0};
    assert(ep_read(state,&v));
    bool ok=generation(db,token) && !memcmp(v.h->token,token,16);
    ep_close(&v);
    return ok;
}

int main(int argc,char **argv) {
    assert(argc==2);
    umask(077);
    assert(chdir(argv[1])==0 && mkdir("recovery",0700)==0 && chdir("recovery")==0);
    assert(!mkdir("state",0700) && !mkdir("tree",0700));
    char state[PATH_MAX],root[PATH_MAX];
    assert(realpath("state",state) && realpath("tree",root));
    FILE *f=fopen("tree/old.erl","wx");
    assert(f && fputs("abc",f)>=0 && !fclose(f));
    assert(!cat_command(state,"index",root,1,false,true));
    sqlite3 *db=NULL,*reader=NULL;
    assert(cat_open(state,true,&db) && current(db,state));
    // Restore the pre-postings v1 schema. FTS5 was optional.
    assert(cat_sql(db,"DROP TRIGGER elocate_invalidate_entries_INSERT;"
        "DROP TRIGGER elocate_invalidate_entries_DELETE;"
        "DROP TRIGGER elocate_invalidate_entries_UPDATE;"
        "DROP TRIGGER elocate_invalidate_roots_INSERT;"
        "DROP TRIGGER elocate_invalidate_roots_DELETE;"
        "DROP TRIGGER elocate_invalidate_roots_UPDATE;"
        "DROP TABLE elocate_generation;"));
    if (sqlite3_compileoption_used("ENABLE_FTS5"))
        assert(cat_sql(db,"CREATE VIRTUAL TABLE names USING fts5(folded,content='');"));
    assert(!unlink("state/paths.elp"));
    assert(!cat_command(state,"update",NULL,-1,false,true));
    assert(current(db,state));
    assert(!scalar(db,"SELECT count(*) FROM sqlite_master WHERE name='names'"));
    assert(scalar(db,"SELECT count(*) FROM history WHERE length(sha256)=64")==1);
    assert(scalar(db,"SELECT hash FROM roots")==1);
    assert(cat_open(state,false,&reader) && cat_sql(reader,"BEGIN") && current(reader,state));
    assert(!rename("tree/old.erl","tree/new.erl"));
    assert(!cat_command(state,"update",NULL,-1,false,true));
    assert(!current(reader,state) && current(db,state));
    assert(scalar(reader,"SELECT count(*) FROM entries WHERE path LIKE '%/old.erl'")==1);
    assert(cat_sql(reader,"COMMIT") && current(reader,state));
    assert(scalar(reader,"SELECT count(*) FROM entries WHERE path LIKE '%/new.erl'")==1);
    // Simulate termination between sidecar rename and SQL commit.
    assert(cat_sql(db,"BEGIN IMMEDIATE; DELETE FROM entries;") && publish_sqlite(db,state));
    assert(cat_sql(db,"ROLLBACK") && !current(reader,state));
    assert(scalar(reader,"SELECT count(*) FROM entries")==1);
    assert(!cat_command(state,"update",NULL,-1,false,true) && current(db,state));
    // A separate writer that doesn't know ELP1 must invalidate the token.
    assert(cat_sql(db,"UPDATE entries SET path=path;") && !current(reader,state));
    assert(!cat_command(state,"update",NULL,-1,false,true) && current(reader,state));
    assert(!sqlite3_close(reader) && !sqlite3_close(db));
    assert(!chmod("state/index.sqlite3",0644) && !cat_open(state,false,&db));
    puts("Catalogue migration, concurrent reads, rollback and invalidation passed.");
    return 0;
}
