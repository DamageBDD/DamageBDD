// SPDX-License-Identifier: Apache-2.0
// Sorted Linux tree traversal shared by the native catalogue and path snapshots.
#ifndef ELOCATE_SNAPSHOT_H
#define ELOCATE_SNAPSHOT_H

#include <dirent.h>
#include <mntent.h>
#include <stdint.h>

typedef bool (*ep_visitor)(void *, const char *, unsigned, uint32_t);
// The parent descriptor and basename are borrowed for the callback only.
typedef bool (*ep_visitor_at)(void *, const char *, unsigned, uint32_t, int, const char *);

struct snap_walk {
    void *ctx;
    ep_visitor visit;
    ep_visitor_at visit_at;
    uint32_t root_id;
    const char *state;
    dev_t device;
    bool check_files;
    char path[PATH_MAX];
    ino_t ancestors[512];
};

enum snap_kind { SNAP_FILE = 1, SNAP_DIR = 2, SNAP_DESCEND = 3 };
struct snap_item {
    char *key;
    ino_t ino;
    enum snap_kind kind;
};

static bool snap_within(const char *path, const char *base)
{
    size_t n = strlen(base);
    return !strncmp(path, base, n) && (n == 1 || !path[n] || path[n] == '/');
}

// d_type identifies ordinary files on Linux. If any path underneath the
// selected tree is a mount point, stat files too (including file bind mounts).
static bool snap_has_mounts(const char *root)
{
    FILE *file = setmntent("/proc/self/mounts", "r");
    if (!file) return true;
    struct mntent *m;
    while ((m = getmntent(file)))
        if (strcmp(root, m->mnt_dir) && snap_within(m->mnt_dir, root)) break;
    bool check = m || ferror(file);
    endmntent(file);
    return check;
}

static int snap_order(const void *a, const void *b)
{
    return strcmp(((const struct snap_item *)a)->key, ((const struct snap_item *)b)->key);
}

// Consume fd. Only the active branch is resident. Sort a separate key for
// descent so that "lib" precedes "lib.c", which in turn precedes "lib/a".
static bool snap_dir(struct snap_walk *w, int fd, size_t base, unsigned depth)
{
    DIR *dir = fdopendir(fd);
    if (!dir) { close(fd); return false; }
    bool ok = false;
    size_t count = 0, cap = 0;
    struct snap_item *items = NULL;
    if (base > 1) w->path[base++] = '/';
    for (;;) {
        errno = 0;
        struct dirent *de = readdir(dir);
        if (!de) {
            if (errno) goto done;
            break;
        }
        const char *name = de->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..") || !strcmp(name, ".git") ||
            !strcmp(name, ".hg") || !strcmp(name, ".svn") || !rs_utf8(name)) continue;
        if (de->d_type != DT_REG && de->d_type != DT_DIR && de->d_type != DT_UNKNOWN)
            continue;
        size_t len = strlen(name);
        if (base + len >= sizeof w->path) goto done;
        memcpy(w->path + base, name, len + 1);
        if (!strcmp(w->state, w->path)) continue;
        ino_t ino = 0;
        bool subdir = false;
        if (w->check_files || de->d_type != DT_REG) {
            struct stat st;
            if (fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW)) {
                if (errno == ENOENT) continue;
                goto done;
            }
            if (st.st_dev != w->device) continue;
            subdir = S_ISDIR(st.st_mode);
            if (!subdir && !S_ISREG(st.st_mode)) continue;
            ino = st.st_ino;
        }
        if (subdir) {
            bool cycle = false;
            for (unsigned j = 0; j <= depth; ++j)
                if (ino == w->ancestors[j]) cycle = true;
            if (cycle) continue;
            if (faccessat(fd, name, R_OK | X_OK, AT_SYMLINK_NOFOLLOW)) {
                if (errno == ENOENT) continue;
                goto done;
            }
        }
        if (count + 2 > cap) {
            if (cap > SIZE_MAX / 2 / sizeof *items) goto done;
            cap = cap ? 2 * cap : 64;
            void *p = realloc(items, cap * sizeof *items);
            if (!p) goto done;
            items = p;
        }
        char *key = strdup(name);
        if (!key) goto done;
        items[count++] = (struct snap_item){key, ino, subdir ? SNAP_DIR : SNAP_FILE};
        if (subdir) {
            key = malloc(len + 2);
            if (!key) goto done;
            memcpy(key, name, len);
            key[len] = '/';
            key[len + 1] = 0;
            items[count++] = (struct snap_item){key, ino, SNAP_DESCEND};
        }
    }
    if (count > 1) qsort(items, count, sizeof *items, snap_order);
    for (size_t i = 0; i < count; ++i) {
        struct snap_item *item = &items[i];
        size_t len = strlen(item->key);
        if (item->kind == SNAP_DESCEND) item->key[--len] = 0;
        memcpy(w->path + base, item->key, len + 1);
        if (item->kind != SNAP_DESCEND) {
            bool accepted = w->visit_at
                ? w->visit_at(w->ctx, w->path, item->kind, w->root_id, fd, item->key)
                : w->visit(w->ctx, w->path, item->kind, w->root_id);
            if (!accepted) goto done;
            continue;
        }
        if (depth + 1 >= sizeof w->ancestors / sizeof *w->ancestors) goto done;
        int child = openat(fd, item->key, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC);
        if (child < 0) goto done;
        struct stat now;
        if (fstat(child, &now) || now.st_dev != w->device || now.st_ino != item->ino) {
            close(child);
            goto done;
        }
        w->ancestors[depth + 1] = now.st_ino;
        if (!snap_dir(w, child, base + len, depth + 1)) goto done;
    }
    ok = true;
done:
    for (size_t i = 0; i < count; ++i) free(items[i].key);
    free(items);
    return closedir(dir) == 0 && ok;
}

// Callers own publication. Discard all output if any traversal fails.
static bool snap_walk_root(struct snap_walk *w, const char *root)
{
    struct stat before, after;
    int fd = open_dir(root);
    if (fd < 0) return false;
    if (fstat(fd, &before) || faccessat(fd, ".", X_OK, 0) || !realpath(root, w->path) ||
        !rs_utf8(w->path) || snap_within(w->path, w->state)) {
        close(fd);
        return false;
    }
    w->device = before.st_dev;
    w->ancestors[0] = before.st_ino;
    w->check_files = snap_has_mounts(w->path);
    if (!snap_dir(w, fd, strlen(w->path), 0)) return false;
    fd = open_dir(root);
    if (fd < 0) return false;
    bool same = !fstat(fd, &after) && before.st_dev == after.st_dev &&
                before.st_ino == after.st_ino;
    close(fd);
    return same;
}

static bool snapshot_walk(void *ctx, ep_visitor visit, const char *state,
                          const char *root, uint32_t root_id)
{
    struct snap_walk w = {.ctx = ctx, .visit = visit, .state = state, .root_id = root_id};
    return snap_walk_root(&w, root);
}

static bool snapshot_walk_at(void *ctx, ep_visitor_at visit, const char *state,
                             const char *root, uint32_t root_id)
{
    struct snap_walk w = {.ctx = ctx, .visit_at = visit, .state = state, .root_id = root_id};
    return snap_walk_root(&w, root);
}
#endif
