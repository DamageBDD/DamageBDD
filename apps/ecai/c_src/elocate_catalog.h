// SPDX-License-Identifier: Apache-2.0
/* Full catalogue scans. Keep the v1 SQLite catalogue authoritative for
 * fingerprints, hash policy and history. The posting lists are derived. */
#ifndef ELOCATE_CATALOG_H
#define ELOCATE_CATALOG_H
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <sqlite3.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static const char cat_schema[] =
    "CREATE TABLE roots(id INTEGER PRIMARY KEY,path TEXT NOT NULL UNIQUE,"
    "dev TEXT NOT NULL,ino TEXT NOT NULL,hash INTEGER NOT NULL,"
    "scanned_at INTEGER NOT NULL,skipped INTEGER NOT NULL);"
    "CREATE TABLE entries(id INTEGER PRIMARY KEY,root INTEGER NOT NULL REFERENCES roots ON DELETE CASCADE,"
    "path TEXT NOT NULL UNIQUE,kind TEXT NOT NULL,dev TEXT NOT NULL,ino TEXT NOT NULL,"
    "size INTEGER NOT NULL,mtime_ns INTEGER NOT NULL,ctime_ns INTEGER NOT NULL,sha256 TEXT);"
    "CREATE INDEX by_root ON entries(root);"
    "CREATE INDEX by_digest ON entries(sha256) WHERE sha256 IS NOT NULL;"
    "CREATE TABLE history(seq INTEGER PRIMARY KEY,root INTEGER NOT NULL REFERENCES roots ON DELETE CASCADE,"
    "path TEXT NOT NULL,kind TEXT NOT NULL,size INTEGER NOT NULL,sha256 TEXT,event TEXT NOT NULL,at INTEGER NOT NULL);"
    "CREATE INDEX history_root ON history(root);"
    "CREATE INDEX history_path ON history(path,seq);"
    "PRAGMA user_version=1;";

static bool cat_sql(sqlite3 *db, const char *sql)
{
    return sqlite3_exec(db, sql, NULL, NULL, NULL) == SQLITE_OK;
}

static bool cat_prepare(sqlite3 *db, sqlite3_stmt **s, const char *sql)
{
    return sqlite3_prepare_v2(db, sql, -1, s, NULL) == SQLITE_OK;
}

static int cat_version(sqlite3 *db)
{
    sqlite3_stmt *s = NULL;
    int version = -1;
    if (cat_prepare(db, &s, "PRAGMA user_version") && sqlite3_step(s) == SQLITE_ROW)
        version = sqlite3_column_int(s, 0);
    sqlite3_finalize(s);
    return version;
}

static bool cat_open(const char *state, bool create, sqlite3 **out)
{
    sqlite3 *db = NULL;
    struct stat st;
    *out = NULL;
    char *path = sqlite3_mprintf("%s/index.sqlite3", state);
    if (!path) return false;
    bool exists = lstat(path, &st) == 0;
    if (exists ? (!S_ISREG(st.st_mode) || st.st_uid != geteuid() ||
                  st.st_nlink != 1 || (st.st_mode & 077)) : (!create || errno != ENOENT))
        goto fail;
    int flags = create ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY;
    if (sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW, NULL) != SQLITE_OK ||
        sqlite3_busy_timeout(db, 3000) != SQLITE_OK ||
        !cat_sql(db, "PRAGMA trusted_schema=OFF;PRAGMA foreign_keys=ON;")) goto fail;
    int version = cat_version(db);
    if (version == 0 && create) {
        if (!cat_sql(db, "PRAGMA journal_mode=WAL;BEGIN IMMEDIATE;")) goto fail;
        version = cat_version(db);
        if (version == 0 && cat_sql(db, cat_schema)) version = 1;
        if (version != 1 || !cat_sql(db, "COMMIT")) goto fail;
    }
    if (version != 1) goto fail;
    *out = db;
    sqlite3_free(path);
    return true;
fail:
    sqlite3_close(db);
    sqlite3_free(path);
    return false;
}

typedef struct {
    sqlite3_int64 id, scanned_at, skipped, count, hashed;
    sqlite3_int64 added, changed, removed, rehashed;
    char *path, *dev, *ino;
    bool hash, online, scanned;
} cat_root;

static const char *cat_text(sqlite3_stmt *s, int col)
{
    return (const char *)sqlite3_column_text(s, col);
}

/* Linux inode numbers can exceed the signed range of SQLite integers. */
static void cat_key(const struct stat *st, char dev[32], char ino[32])
{
    snprintf(dev, 32, "%ju", (uintmax_t)st->st_dev);
    snprintf(ino, 32, "%ju", (uintmax_t)st->st_ino);
}

static bool cat_identity(const char *path, char dev[32], char ino[32])
{
    int fd = open_dir(path);
    if (fd < 0) return false;
    struct stat st;
    bool ok = fstat(fd, &st) == 0;
    close(fd);
    if (ok) cat_key(&st, dev, ino);
    return ok;
}

static bool cat_online(const cat_root *r)
{
    char dev[32], ino[32];
    return cat_identity(r->path, dev, ino) && !strcmp(dev, r->dev) && !strcmp(ino, r->ino);
}

static bool cat_contains(const char *dir, const char *path)
{
    size_t n = strlen(dir);
    return !strncmp(dir, path, n) && (n == 1 || !path[n] || path[n] == '/');
}

static bool cat_register(sqlite3 *db, const char *path, int hash)
{
    char dev[32], ino[32];
    sqlite3_stmt *s = NULL;
    if (!cat_identity(path, dev, ino) ||
        !cat_prepare(db, &s, "SELECT path,dev,ino,hash FROM roots")) return false;
    int rc;
    while ((rc = sqlite3_step(s)) == SQLITE_ROW) {
        const char *other = cat_text(s, 0);
        if (!other || !cat_text(s, 1) || !cat_text(s, 2)) break;
        if (!strcmp(other, path)) {
            if (strcmp(dev, cat_text(s, 1)) || strcmp(ino, cat_text(s, 2))) break;
            if (hash < 0) hash = sqlite3_column_int(s, 3);
        } else if (!strcmp(dev, cat_text(s, 1)) &&
                   (cat_contains(path, other) || cat_contains(other, path))) break;
    }
    sqlite3_finalize(s);
    if (rc != SQLITE_DONE) return false;
    char *sql = sqlite3_mprintf(
        "INSERT INTO roots(path,dev,ino,hash,scanned_at,skipped) VALUES(%Q,%Q,%Q,%d,0,0)"
        " ON CONFLICT(path) DO UPDATE SET hash=excluded.hash;"
        "UPDATE entries SET sha256=NULL WHERE root=(SELECT id FROM roots WHERE hash=0 AND path=%Q)"
        " AND sha256 IS NOT NULL;", path, dev, ino, hash > 0, path);
    bool ok = sql && cat_sql(db, sql);
    sqlite3_free(sql);
    return ok;
}

static bool cat_load(sqlite3 *db, cat_root **roots, size_t *n)
{
    sqlite3_stmt *s = NULL;
    if (!cat_prepare(db, &s, "SELECT id,path,dev,ino,hash,scanned_at,skipped FROM roots ORDER BY path"))
        return false;
    int rc;
    while ((rc = sqlite3_step(s)) == SQLITE_ROW) {
        if (!cat_text(s, 1) || !cat_text(s, 2) || !cat_text(s, 3)) break;
        cat_root *v = realloc(*roots, (*n + 1) * sizeof *v);
        if (!v) break;
        *roots = v;
        cat_root *r = &v[(*n)++];
        *r = (cat_root){ .id = sqlite3_column_int64(s, 0), .path = strdup(cat_text(s, 1)),
            .dev = strdup(cat_text(s, 2)), .ino = strdup(cat_text(s, 3)),
            .hash = sqlite3_column_int(s, 4) != 0, .scanned_at = sqlite3_column_int64(s, 5),
            .skipped = sqlite3_column_int64(s, 6) };
        if (!r->path || !r->dev || !r->ino || r->path[0] != '/') break;
        r->online = cat_online(r);
    }
    sqlite3_finalize(s);
    return rc == SQLITE_DONE;
}

typedef struct {
    cat_root *r;
    sqlite3_stmt *lookup, *save, *seen, *record;
    sqlite3_int64 at;
} cat_walk;

static bool cat_done(sqlite3_stmt *s)
{
    return sqlite3_step(s) == SQLITE_DONE && sqlite3_reset(s) == SQLITE_OK;
}

static bool cat_bind(sqlite3_stmt *s, int col, const char *value)
{
    return sqlite3_bind_text(s, col, value, -1, SQLITE_TRANSIENT) == SQLITE_OK;
}

static bool cat_ns(struct timespec t, sqlite3_int64 *ns)
{
    __int128 value = (__int128)t.tv_sec * 1000000000 + t.tv_nsec;
    if (value < INT64_MIN || value > INT64_MAX) return false;
    *ns = (sqlite3_int64)value;
    return true;
}

static bool cat_visit(void *ctx, const char *path, unsigned kind, uint32_t root_id,
                      int parent, const char *name)
{
    (void)root_id;
    cat_walk *c = ctx;
    cat_root *r = c->r;
    const char *type = kind == 1 ? "file" : "dir";
    struct stat st;
    char dev[32], ino[32], hex[65];
    sqlite3_int64 mt, ct;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) ||
        (kind == SNAP_FILE ? !S_ISREG(st.st_mode) : !S_ISDIR(st.st_mode)) ||
        !cat_ns(st.st_mtim, &mt) || !cat_ns(st.st_ctim, &ct))
        return false;
    cat_key(&st, dev, ino);
    if (strcmp(dev, r->dev)) return false;

    sqlite3_stmt *s = c->lookup;
    if (!cat_bind(s, 1, path)) return false;
    int rc = sqlite3_step(s);
    bool old = rc == SQLITE_ROW;
    if (!old && rc != SQLITE_DONE) return false;
    if (old && (sqlite3_column_int64(s, 1) != r->id || !cat_text(s, 2) ||
                !cat_text(s, 3) || !cat_text(s, 4))) return false;
    sqlite3_int64 id = old ? sqlite3_column_int64(s, 0) : 0;
    bool same_kind = old && !strcmp(type, cat_text(s, 2));
    bool same = same_kind && !strcmp(dev, cat_text(s, 3)) && !strcmp(ino, cat_text(s, 4)) &&
        st.st_size == sqlite3_column_int64(s, 5) && mt == sqlite3_column_int64(s, 6) &&
        ct == sqlite3_column_int64(s, 7);
    bool cached = same && sqlite3_column_type(s, 8) != SQLITE_NULL;
    if (sqlite3_reset(s) != SQLITE_OK) return false;

    const char *digest = NULL;
    if (kind == 1 && r->hash && !cached) {
        if (content_hash(path, &st, hex)) {
            digest = hex;
            ++r->rehashed;
        } else {
            ++r->skipped;
        }
    }
    if (!same || digest) {
        s = c->save;
        if ((old ? sqlite3_bind_int64(s, 1, id) : sqlite3_bind_null(s, 1)) != SQLITE_OK ||
            sqlite3_bind_int64(s, 2, r->id) != SQLITE_OK || !cat_bind(s, 3, path) ||
            !cat_bind(s, 4, type) || !cat_bind(s, 5, dev) || !cat_bind(s, 6, ino) ||
            sqlite3_bind_int64(s, 7, st.st_size) != SQLITE_OK ||
            sqlite3_bind_int64(s, 8, mt) != SQLITE_OK || sqlite3_bind_int64(s, 9, ct) != SQLITE_OK ||
            !cat_bind(s, 10, digest) || !cat_done(s)) return false;
        if (old) ++r->changed;
        else {
            id = sqlite3_last_insert_rowid(sqlite3_db_handle(s));
            ++r->added;
        }
        if (kind == 1 || !same_kind) {
            s = c->record;
            if (!cat_bind(s, 1, !old ? "added" : same ? "hashed" : "changed") ||
                sqlite3_bind_int64(s, 2, c->at) != SQLITE_OK ||
                sqlite3_bind_int64(s, 3, id) != SQLITE_OK || !cat_done(s)) return false;
        }
    }
    return sqlite3_bind_int64(c->seen, 1, id) == SQLITE_OK && cat_done(c->seen);
}

static bool cat_scan(sqlite3 *db, const char *state, cat_root *r)
{
    cat_walk c = { .r = r, .at = time(NULL) };
    r->skipped = 0;
    bool ok = !cat_contains(state, r->path) && cat_sql(db, "DELETE FROM cat_seen") &&
        cat_prepare(db, &c.lookup, "SELECT id,root,kind,dev,ino,size,mtime_ns,ctime_ns,sha256"
            " FROM entries WHERE path=?") &&
        cat_prepare(db, &c.save, "INSERT INTO entries(id,root,path,kind,dev,ino,size,mtime_ns,ctime_ns,sha256)"
            " VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET kind=excluded.kind,"
            "dev=excluded.dev,ino=excluded.ino,size=excluded.size,mtime_ns=excluded.mtime_ns,"
            "ctime_ns=excluded.ctime_ns,sha256=excluded.sha256") &&
        cat_prepare(db, &c.record, "INSERT INTO history(root,path,kind,size,sha256,event,at)"
            " SELECT root,path,kind,size,sha256,?,? FROM entries WHERE id=?") &&
        cat_prepare(db, &c.seen, "INSERT INTO cat_seen VALUES(?)") &&
        snapshot_walk_at(&c, cat_visit, state, r->path, 0) && cat_online(r);
    sqlite3_finalize(c.lookup);
    sqlite3_finalize(c.save);
    sqlite3_finalize(c.record);
    sqlite3_finalize(c.seen);
    if (!ok) return false;
    /* Reconcile removals only after successful enumeration and identity check. */
    char *sql = sqlite3_mprintf(
        "INSERT INTO history(root,path,kind,size,sha256,event,at)"
        " SELECT root,path,kind,size,sha256,'removed',%lld FROM entries"
        " WHERE root=%lld AND id NOT IN (SELECT id FROM cat_seen);"
        "DELETE FROM entries WHERE root=%lld AND id NOT IN (SELECT id FROM cat_seen);",
        c.at, r->id, r->id);
    ok = sql && cat_sql(db, sql);
    sqlite3_free(sql);
    if (!ok) return false;
    r->removed = sqlite3_changes64(db);
    r->scanned_at = time(NULL);
    sql = sqlite3_mprintf("UPDATE roots SET scanned_at=%lld,skipped=%lld WHERE id=%lld",
                          r->scanned_at, r->skipped, r->id);
    r->scanned = sql && cat_sql(db, sql);
    sqlite3_free(sql);
    return r->scanned;
}

static bool cat_counts(sqlite3 *db, cat_root *roots, size_t n)
{
    sqlite3_stmt *s = NULL;
    if (!cat_prepare(db, &s, "SELECT count(*),count(sha256) FROM entries WHERE root=?")) return false;
    bool ok = true;
    for (size_t i = 0; i < n; ++i) {
        if (sqlite3_bind_int64(s, 1, roots[i].id) != SQLITE_OK || sqlite3_step(s) != SQLITE_ROW) {
            ok = false;
            break;
        }
        roots[i].count = sqlite3_column_int64(s, 0);
        roots[i].hashed = sqlite3_column_int64(s, 1);
        if (sqlite3_reset(s) != SQLITE_OK) {
            ok = false;
            break;
        }
    }
    sqlite3_finalize(s);
    return ok;
}

static void cat_display(const char *path)
{
    for (const unsigned char *p = (const unsigned char *)path; *p; ++p) {
        if (*p < 32 || *p == 127) {
            json_string(stdout, path);
            return;
        }
    }
    fputs(path, stdout);
}

static void cat_report(const cat_root *roots, size_t n, bool json, bool index_op, bool update)
{
    sqlite3_int64 count = 0, hashed = 0, skipped = 0;
    for (size_t i = 0; i < n; ++i) {
        count += roots[i].count;
        hashed += roots[i].hashed;
        skipped += roots[i].skipped;
    }
    if (json) printf("{\"count\":%lld,\"hashed\":%lld,\"skipped\":%lld,\"engine\":\"postings\",\"roots\":[",
                     count, hashed, skipped);
    else printf("%lld entries, %lld hashed, %lld skipped · postings\n", count, hashed, skipped);
    for (size_t i = 0; i < n; ++i) {
        const cat_root *r = &roots[i];
        if (json) {
            printf("%s{\"path\":", i ? "," : "");
            json_string(stdout, r->path);
            printf(",\"count\":%lld,\"hashed\":%lld,\"hash\":%s,\"online\":%s,"
                   "\"scanned_at\":%lld,\"skipped\":%lld}", r->count, r->hashed,
                   r->hash ? "true" : "false", r->online ? "true" : "false", r->scanned_at, r->skipped);
        } else {
            printf("%s  %s  %8lld  ", r->online ? "online" : "offline", r->hash ? "hash" : "names", r->count);
            cat_display(r->path);
            putchar('\n');
        }
    }
    if (!json) return;
    if (index_op || update) {
        fputs("],\"scans\":[", stdout);
        bool comma = false;
        for (size_t i = 0; i < n; ++i) {
            const cat_root *r = &roots[i];
            if (!r->scanned) continue;
            printf("%s{\"path\":", comma ? "," : "");
            json_string(stdout, r->path);
            printf(",\"added\":%lld,\"changed\":%lld,\"removed\":%lld,\"rehashed\":%lld,"
                   "\"skipped\":%lld}", r->added, r->changed, r->removed, r->rehashed, r->skipped);
            comma = true;
        }
    }
    if (update) {
        fputs("],\"unavailable\":[", stdout);
        bool comma = false;
        for (size_t i = 0; i < n; ++i) {
            if (roots[i].online) continue;
            if (comma) putchar(',');
            json_string(stdout, roots[i].path);
            comma = true;
        }
    }
    puts("]}");
}

static bool cat_begin_write(sqlite3 *db)
{
    /* Retire the old derived FTS table in the same transaction. An older
     * reader will fall back to its exact scan instead of stale postings. */
    sqlite3_stmt *s = NULL;
    if (!cat_sql(db, "BEGIN IMMEDIATE") ||
        !cat_prepare(db, &s, "SELECT 1 FROM sqlite_master WHERE name='names' AND type='table'"
            " AND lower(sql) LIKE '%virtual table%using fts5%'")) return false;
    int rc = sqlite3_step(s);
    sqlite3_finalize(s);
    return (rc == SQLITE_DONE || (rc == SQLITE_ROW && cat_sql(db, "DROP TABLE names"))) &&
        cat_sql(db, "CREATE TEMP TABLE cat_seen(id INTEGER PRIMARY KEY);"
            "CREATE TEMP TRIGGER cat_trim AFTER INSERT ON history BEGIN"
            " DELETE FROM history WHERE path=NEW.path AND seq <= ("
            " SELECT seq FROM history WHERE path=NEW.path ORDER BY seq DESC LIMIT 1 OFFSET 16); END;");
}

static int cat_command(const char *state, const char *op, const char *path, int hash,
                       bool json, bool quiet)
{
    bool index_op = !strcmp(op, "index"), update = !strcmp(op, "update");
    bool forget = !strcmp(op, "forget"), status = !strcmp(op, "status");
    sqlite3 *db = NULL;
    cat_root *roots = NULL;
    size_t n = 0;
    int result = 2;
    if ((!index_op && !update && !forget && !status) ||
        ((index_op || forget) && (!path || path[0] != '/'))) return 2;
    if (!cat_open(state, !status, &db)) {
        struct stat st;
        char *file = sqlite3_mprintf("%s/index.sqlite3", state);
        bool empty = file && status && lstat(file, &st) != 0 && errno == ENOENT;
        sqlite3_free(file);
        if (empty && !quiet) cat_report(NULL, 0, json, false, false);
        return empty ? 0 : 2;
    }
    if (!(status ? cat_sql(db, "BEGIN") : cat_begin_write(db))) goto out;
    if (index_op && (cat_contains(state, path) || !cat_register(db, path, hash))) goto out;
    if (forget) {
        char *sql = sqlite3_mprintf("DELETE FROM roots WHERE path=%Q", path);
        bool ok = sql && cat_sql(db, sql) && sqlite3_changes(db) == 1;
        sqlite3_free(sql);
        if (!ok) goto out;
    }
    if (!cat_load(db, &roots, &n)) goto out;
    for (size_t i = 0; i < n; ++i) {
        cat_root *r = &roots[i];
        if ((index_op && !strcmp(path, r->path)) || (update && r->online)) {
            if (r->hash && !ct_load()) { ct_error="OpenSSL 3 is required for hashing."; goto out; }
            if (!r->online || !cat_scan(db, state, r)) goto out;
        }
    }
    if (!quiet && !cat_counts(db, roots, n)) goto out;
    if (!status && !publish_sqlite(db, state)) goto out;
    if (!cat_sql(db, "COMMIT")) goto out;
    if (!quiet) cat_report(roots, n, json, index_op, update);
    result = 0;
out:
    if (!sqlite3_get_autocommit(db)) cat_sql(db, "ROLLBACK");
    sqlite3_close(db);
    for (size_t i = 0; i < n; ++i) {
        free(roots[i].path);
        free(roots[i].dev);
        free(roots[i].ino);
    }
    free(roots);
    return result;
}
#endif
