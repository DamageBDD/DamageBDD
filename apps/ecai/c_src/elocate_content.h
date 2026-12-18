// SPDX-License-Identifier: Apache-2.0
// File verification, public ECAI content IDs and local catalogue queries.
#ifndef ELOCATE_CONTENT_H
#define ELOCATE_CONTENT_H
#include <openssl/bn.h>
#include <openssl/evp.h>
#include <openssl/sha.h>
#include <time.h>

// Path-only queries never compute a digest or a point. Defer the cost of
// loading OpenSSL until needed. Use the exact types from the system headers.
#define ELOCATE_CRYPTO(X) \
    X(EVP_MD_CTX_new) X(EVP_MD_CTX_free) X(EVP_sha256) \
    X(EVP_DigestInit_ex) X(EVP_DigestUpdate) X(EVP_DigestFinal_ex) X(SHA512) \
    X(BN_CTX_new) X(BN_CTX_start) X(BN_CTX_get) X(BN_CTX_end) X(BN_CTX_free) \
    X(BN_set_bit) X(BN_sub_word) X(BN_rshift) X(BN_set_word) X(BN_mod_exp) \
    X(BN_add_word) X(BN_rshift1) X(BN_bin2bn) X(BN_nnmod) X(BN_copy) \
    X(BN_mod_mul) X(BN_mod_sqr) X(BN_cmp) X(BN_is_odd) X(BN_sub) X(BN_bn2lebinpad)
static struct {
#define CRYPTO_FIELD(name) __typeof__(&name) name;
    ELOCATE_CRYPTO(CRYPTO_FIELD)
#undef CRYPTO_FIELD
    bool ready;
} crypto;

static bool ct_load(void) {
    if (crypto.ready) return true;
    void *lib=dlopen("libcrypto.so.3",RTLD_LOCAL|RTLD_LAZY);
    if (!lib) return false;
#define CRYPTO_SYMBOL(name) if (!(crypto.name=dlsym(lib,#name))) { dlclose(lib); return false; }
    ELOCATE_CRYPTO(CRYPTO_SYMBOL)
#undef CRYPTO_SYMBOL
    crypto.ready=true;
    return true;
}
#undef ELOCATE_CRYPTO

static const char *ct_error;
static const char ct_digits[] = "0123456789abcdef";

static void ct_hex(const unsigned char raw[32], char hex[65]) {
    for (int i = 0; i < 32; ++i) {
        hex[2*i] = ct_digits[raw[i] >> 4];
        hex[2*i+1] = ct_digits[raw[i] & 15];
    }
    hex[64] = 0;
}

static bool ct_unhex(const char *hex, unsigned char raw[32]) {
    if (!hex || strlen(hex) != 64) return false;
    for (int i = 0; i < 64; ++i) {
        char c = hex[i];
        if (c >= 'A' && c <= 'F') c += 'a' - 'A';
        const char *p = strchr(ct_digits, c);
        if (!p) return false;
        if (i & 1) raw[i/2] |= (unsigned char)(p - ct_digits);
        else raw[i/2] = (unsigned char)((p - ct_digits) << 4);
    }
    return true;
}

static bool ct_same(const struct stat *a, const struct stat *b) {
    return S_ISREG(a->st_mode) && S_ISREG(b->st_mode) &&
        a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_size == b->st_size &&
        a->st_mtim.tv_sec == b->st_mtim.tv_sec && a->st_mtim.tv_nsec == b->st_mtim.tv_nsec &&
        a->st_ctim.tv_sec == b->st_ctim.tv_sec && a->st_ctim.tv_nsec == b->st_ctim.tv_nsec;
}

// Validate both the open descriptor and the path. Never read a FIFO, device,
// or symlink substituted for the regular file observed by the scanner.
static bool ct_hash(const char *path, const struct stat *expected, char hex[65],
                    struct stat *actual) {
    if (!ct_load() || !path || *path != '/') return false;
    const char *slash = strrchr(path, '/'), *name = slash + 1;
    if (!*name) return false;
    char *dir = strndup(path, slash == path ? 1 : (size_t)(slash - path));
    if (!dir) return false;
    int parent = open_dir(dir), fd = -1;
    free(dir);
    if (parent < 0) return false;
    struct stat before, check;
    bool ok = false;
    EVP_MD_CTX *ctx = NULL;
    if (fstatat(parent, name, &before, AT_SYMLINK_NOFOLLOW) || !S_ISREG(before.st_mode) ||
        (expected && !ct_same(&before, expected))) goto done;
    fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0 || fstat(fd, &check) || !ct_same(&before, &check)) goto done;
    ctx = crypto.EVP_MD_CTX_new();
    if (!ctx || !crypto.EVP_DigestInit_ex(ctx, crypto.EVP_sha256(), NULL)) goto done;
    unsigned char buf[65536], raw[32];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (!n) break;
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 || !crypto.EVP_DigestUpdate(ctx, buf, (size_t)n)) goto done;
    }
    if (!crypto.EVP_DigestFinal_ex(ctx, raw, NULL) || fstat(fd, &check) || !ct_same(&before, &check) ||
        fstatat(parent, name, &check, AT_SYMLINK_NOFOLLOW) || !ct_same(&before, &check)) goto done;
    ct_hex(raw, hex);
    if (actual) *actual = before;
    ok = true;
done:
    crypto.EVP_MD_CTX_free(ctx);
    if (fd >= 0) close(fd);
    close(parent);
    return ok;
}

static bool content_hash(const char *path, const struct stat *expected, char hex[65]) {
    return ct_hash(path, expected, hex, NULL);
}

// Mirror ecai:hash_to_curve/2 for public identifiers only. Inputs are framed
// big endian, and the two canonical affine coordinates are little endian.
static bool ct_identity(FILE *out, const char *hex, bool json) {
    static const char domain[] = "ECAI-LOCATE:CONTENT-SHA256:V1";
    static const char seed_tag[] = "ECAI-H2C-CURVE25519-AFFINE-V1:SEED";
    static const char tag[] = "ECAI-H2C-CURVE25519-AFFINE-V1:CANDIDATE";
    unsigned char frame[sizeof seed_tag-1 + 4 + sizeof domain-1 + 8 + 32] = {0};
    unsigned char input[sizeof tag-1 + 64 + 4] = {0}, hash[64];
    size_t pos = sizeof seed_tag-1;
    memcpy(frame, seed_tag, pos);
    frame[pos+3] = sizeof domain-1;
    memcpy(frame+pos+4, domain, sizeof domain-1);
    frame[sizeof frame-33] = 32;
    memcpy(input, tag, sizeof tag-1);
    if (!ct_load() || !ct_unhex(hex, frame+sizeof frame-32) ||
        !crypto.SHA512(frame, sizeof frame, input+sizeof tag-1)) return false;

    bool ok = false;
    BN_CTX *ctx = crypto.BN_CTX_new();
    if (!ctx) return false;
    crypto.BN_CTX_start(ctx);
    BIGNUM *p = crypto.BN_CTX_get(ctx), *x = crypto.BN_CTX_get(ctx), *rhs = crypto.BN_CTX_get(ctx);
    BIGNUM *y = crypto.BN_CTX_get(ctx), *tmp = crypto.BN_CTX_get(ctx), *exp = crypto.BN_CTX_get(ctx);
    BIGNUM *factor = crypto.BN_CTX_get(ctx);
    // p = 2^255 - 19; exponent = (p+3)/8; factor = sqrt(-1) mod p.
    if (!factor || !crypto.BN_set_bit(p, 255) || !crypto.BN_sub_word(p, 19) ||
        !crypto.BN_rshift(exp, p, 2) || !crypto.BN_set_word(tmp, 2) ||
        !crypto.BN_mod_exp(factor, tmp, exp, p, ctx) || !crypto.BN_add_word(exp, 1) ||
        !crypto.BN_rshift1(exp, exp)) goto done;
    for (unsigned i = 0; i < 4096; ++i) {
        input[sizeof input-2] = (unsigned char)(i >> 8);
        input[sizeof input-1] = (unsigned char)i;
        if (!crypto.SHA512(input, sizeof input, hash) || !crypto.BN_bin2bn(hash, 32, x) ||
            !crypto.BN_nnmod(x, x, p, ctx) || !crypto.BN_copy(rhs, x) || !crypto.BN_add_word(rhs, 486662) ||
            !crypto.BN_mod_mul(rhs, rhs, x, p, ctx) || !crypto.BN_add_word(rhs, 1) ||
            !crypto.BN_mod_mul(rhs, rhs, x, p, ctx) || !crypto.BN_mod_exp(y, rhs, exp, p, ctx) ||
            !crypto.BN_mod_sqr(tmp, y, p, ctx)) goto done;
        if (crypto.BN_cmp(tmp, rhs)) {
            if (!crypto.BN_mod_mul(y, y, factor, p, ctx) || !crypto.BN_mod_sqr(tmp, y, p, ctx)) goto done;
            if (crypto.BN_cmp(tmp, rhs)) continue;
        }
        if (crypto.BN_is_odd(y) && !crypto.BN_sub(y, p, y)) goto done;
        if (crypto.BN_bn2lebinpad(x, hash, 32) != 32 || crypto.BN_bn2lebinpad(y, hash+32, 32) != 32) goto done;
        char xhex[65], yhex[65];
        ct_hex(hash, xhex);
        ct_hex(hash+32, yhex);
        if (json)
            fprintf(out, "{\"sha256\":\"%s\",\"domain\":\"%s\",\"x_le\":\"%s\","
                         "\"y_le\":\"%s\",\"counter\":%u}", hex, domain, xhex, yhex, i);
        else
            fprintf(out, "sha256  %s\ndomain  %s\nx_le  %s\ny_le  %s\ncounter  %u\n",
                    hex, domain, xhex, yhex, i);
        ok = true;
        break;
    }
done:
    crypto.BN_CTX_end(ctx);
    crypto.BN_CTX_free(ctx);
    return ok;
}

static bool ct_run(sqlite3 *db, const char *run, char digest[65]) {
    if (!*run || strchr(run, '/') || !strcmp(run, ".") || !strcmp(run, "..")) {
        ct_error = "Expected a DamageBDD run ID, without a path.";
        return false;
    }
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT DISTINCT sha256 FROM history WHERE kind='file' "
        "AND sha256 IS NOT NULL AND substr(path,-length(?1))=?1 LIMIT 2";
    bool ok = false;
    char *suffix = sqlite3_mprintf("/%s.feature", run);
    if (suffix && sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK &&
        sqlite3_bind_text(stmt, 1, suffix, -1, SQLITE_STATIC) == SQLITE_OK) {
        int rc = sqlite3_step(stmt);
        unsigned char raw[32];
        if (rc == SQLITE_DONE)
            ct_error = "No hashed <run-id>.feature snapshot. Index the run folder with --hash.";
        else if (rc == SQLITE_ROW && ct_unhex(column(stmt, 0), raw)) {
            ct_hex(raw, digest);
            rc = sqlite3_step(stmt);
            if (rc == SQLITE_ROW)
                ct_error = "Ambiguous run snapshots. Inspect --history and select --sha256 explicitly.";
            ok = rc == SQLITE_DONE;
        }
    }
    sqlite3_finalize(stmt);
    sqlite3_free(suffix);
    return ok;
}

struct ct_output {
    FILE *out;
    const struct query *q;
    int count;
    bool duplicates;
};

static void ct_display(FILE *out, const char *s) {
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        if (*p < 32 || *p == 127) fprintf(out, "\\x%02x", *p);
        else fputc(*p, out);
    }
}

static bool ct_emit(struct ct_output *o, const char *path, int64_t size, const char *kind,
                    const char *digest, const char *event, int64_t at) {
    FILE *out = o->out;
    if (o->q->json) {
        if (o->count) fputc(',', out);
        fputs("{\"path\":", out);
        json_string(out, path);
        fprintf(out, ",\"size\":%"PRId64",\"kind\":", size);
        json_string(out, kind);
        fputs(",\"sha256\":", out);
        if (digest) json_string(out, digest);
        else fputs("null", out);
        if (event) {
            fputs(",\"event\":", out);
            json_string(out, event);
            fprintf(out, ",\"at\":%"PRId64",\"verified\":false}", at);
        } else fputs(",\"offline\":false,\"verified\":true}", out);
    } else if (o->q->nul) {
        fwrite(path, 1, strlen(path)+1, out);
    } else {
        if (event) {
            time_t t = (time_t)at;
            struct tm utc;
            char stamp[64];
            if (!gmtime_r(&t, &utc) ||
                !strftime(stamp, sizeof stamp, "%Y-%m-%dT%H:%M:%S+00:00", &utc)) return false;
            fprintf(out, "%s  ", stamp);
            ct_display(out, event);
            fputs("  ", out);
            ct_display(out, digest ? digest : "-");
            fputs("  ", out);
        } else if (o->duplicates) fprintf(out, "%s  %"PRId64"  ", digest, size);
        ct_display(out, path);
        fputc('\n', out);
    }
    ++o->count;
    return !ferror(out);
}

static bool ct_online(sqlite3_stmt *row) {
    int fd = open_dir(column(row, 4));
    if (fd < 0) return false;
    struct stat st;
    bool ok = !fstat(fd, &st) && same_file(row, 5, &st);
    close(fd);
    return ok;
}

static bool ct_search(sqlite3 *db, const char *op, const char *arg, const struct query *q,
                      int64_t min_size, FILE *out, bool *truncated) {
    bool history = !strcmp(op, "history"), run = !strcmp(op, "run");
    bool duplicates = !strcmp(op, "duplicates");
    char target[65] = {0};
    if (run) {
        if (!ct_run(db, arg, target)) return false;
    } else if (!strcmp(op, "identity") || !strcmp(op, "same-as")) {
        if (!content_hash(arg, NULL, target)) return false;
        if (!strcmp(op, "identity")) return ct_identity(out, target, q->json);
    } else if (!strcmp(op, "sha256")) {
        unsigned char raw[32];
        if (!ct_unhex(arg, raw)) {
            ct_error = "Expected a 64-character SHA-256 hex digest.";
            return false;
        }
        ct_hex(raw, target);
    } else if (!history && !duplicates) return false;

    const char *sql = history ?
        "SELECT path,kind,size,sha256,event,at FROM history ORDER BY seq DESC" : duplicates ?
        "SELECT e.path,e.kind,e.size,e.sha256,r.path,r.dev,r.ino FROM entries e JOIN roots r "
        "ON e.root=r.id WHERE e.kind='file' AND e.sha256 IN (SELECT sha256 FROM entries "
        "WHERE sha256 IS NOT NULL AND size>=? GROUP BY sha256 HAVING count(*)>1) "
        "ORDER BY e.sha256,e.path" :
        "SELECT e.path,e.kind,e.size,e.sha256,r.path,r.dev,r.ino FROM entries e JOIN roots r "
        "ON e.root=r.id WHERE e.kind='file' AND e.sha256=? ORDER BY e.path";
    struct ct_output o = { out, q, 0, duplicates };
    sqlite3_stmt *row = NULL;
    bool ok = false;
    char group[65] = {0}, *first = NULL;
    int64_t first_size = 0;
    struct ct_key { dev_t dev; ino_t ino; } *seen = NULL;
    size_t nseen = 0, capacity = 0;
    if (sqlite3_prepare_v2(db, sql, -1, &row, NULL) != SQLITE_OK ||
        (duplicates && sqlite3_bind_int64(row, 1, min_size) != SQLITE_OK) ||
        (*target && sqlite3_bind_text(row, 1, target, -1, SQLITE_STATIC) != SQLITE_OK)) goto done;
    if (q->json) fputs("{\"results\":[", out);
    int rc;
    while ((rc = sqlite3_step(row)) == SQLITE_ROW) {
        const char *path = column(row, 0), *kind = column(row, 1), *digest = column(row, 3);
        if (!path || !kind) goto done;
        if (history) {
            const char *event = column(row, 4);
            if (!event) goto done;
            if (!text_match(path, arg, q->folded)) continue;
            if (o.count == q->limit) { *truncated = true; break; }
            if (!ct_emit(&o, path, sqlite3_column_int64(row, 2), kind, digest, event,
                         sqlite3_column_int64(row, 5))) goto done;
            continue;
        }
        struct stat st;
        char live[65];
        if (!digest || !ct_online(row) || !ct_hash(path, NULL, live, &st) ||
            strcmp(live, digest)) continue;
        if (duplicates) {
            if (strcmp(group, live)) {
                free(first);
                first = strdup(path);
                if (!first) goto done;
                first_size = st.st_size;
                memcpy(group, live, sizeof group);
                nseen = 0;
            }
            // Only files with hard links need tracking within a digest group.
            if (st.st_nlink > 1) {
                size_t i = 0;
                while (i < nseen && (seen[i].dev != st.st_dev || seen[i].ino != st.st_ino)) ++i;
                if (i < nseen) continue;
                if (nseen == capacity) {
                    capacity = capacity ? capacity * 2 : 16;
                    struct ct_key *more = reallocarray(seen, capacity, sizeof *seen);
                    if (!more) goto done;
                    seen = more;
                }
                seen[nseen++] = (struct ct_key){st.st_dev, st.st_ino};
            }
            if (first) {
                if (!strcmp(first, path)) continue;
                if (q->limit - o.count < 2) { *truncated = true; break; }
                if (!ct_emit(&o, first, first_size, "file", digest, NULL, 0)) goto done;
                free(first);
                first = NULL;
            }
        }
        if (o.count == q->limit) { *truncated = true; break; }
        if (!ct_emit(&o, path, st.st_size, kind, digest, NULL, 0)) goto done;
    }
    if (rc != SQLITE_DONE && !*truncated) goto done;
    if (q->json) {
        fprintf(out, "],\"truncated\":%s", *truncated ? "true" : "false");
        if (*target) {
            fputs(",\"identity\":", out);
            if (!ct_identity(out, target, true)) goto done;
        }
        if (run) {
            fputs(",\"run_id\":", out);
            json_string(out, arg);
            fputs(",\"source\":\"local_feature_snapshot\"", out);
        }
        fputc('}', out);
    }
    ok = true;
done:
    free(first);
    free(seen);
    sqlite3_finalize(row);
    return ok;
}

static int content_command(sqlite3 *db, const char *op, const char *arg, const struct query *q,
                           int64_t min_size) {
    ct_error = NULL;
    char *buf = NULL;
    size_t size = 0;
    bool truncated = false;
    FILE *out = open_memstream(&buf, &size);
    if (!out) return 2;
    bool ok = ct_search(db, op, arg, q, min_size, out, &truncated);
    if (q->json) fputc('\n', out);
    if (ferror(out) || fflush(out)) ok = false;
    if (fclose(out)) ok = false;
    if (ok && size && fwrite(buf, 1, size, stdout) != size) ok = false;
    free(buf);
    if (ok && truncated && !q->json) fputs("elocate: results truncated. Increase --limit.\n", stderr);
    return ok ? 0 : 2;
}
#endif
