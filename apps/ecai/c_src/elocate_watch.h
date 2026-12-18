// SPDX-License-Identifier: Apache-2.0
// ERM owns stdin in managed mode. Notifications are hints only. Always
// reconcile against the registered online roots using the regular writer.
#ifndef ELOCATE_WATCH_H
#define ELOCATE_WATCH_H

#include <poll.h>
#include <pthread.h>
#include <sys/eventfd.h>
#include <sys/file.h>
#include <sys/inotify.h>
#include <time.h>

static int64_t wt_now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

// Compare local dates. Skip a repeated hour and catch up after a skipped one.
static bool wt_daily_due(int minutes, int *last, const struct tm *local)
{
    int day = local->tm_year * 366 + local->tm_yday;
    if (minutes < 0 || day <= *last ||
        local->tm_hour * 60 + local->tm_min < minutes) return false;
    *last = day;
    return true;
}

static void wt_stop(int sig)
{
    (void)sig;
    // The writer publishes atomically. Stop even during hashing or lock waits.
    _exit(0);
}

// Keep the control channel responsive throughout directory walks. The main
// thread alone accesses the catalogue and the eventfd merges queued reloads.
static void *wt_commands(void *arg)
{
    int wake = *(int *)arg;
    char buf[4096], line[64];
    size_t used = 0;
    for (;;) {
        ssize_t n = read(STDIN_FILENO, buf, sizeof buf);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno == EAGAIN) {
            struct pollfd input = {STDIN_FILENO, POLLIN, 0};
            if (poll(&input, 1, -1) > 0 || errno == EINTR) continue;
        }
        if (n <= 0) _exit(0);
        for (ssize_t i = 0; i < n; ++i) {
            if (buf[i] != '\n') {
                if (used == sizeof line) _exit(0);
                line[used++] = buf[i];
                continue;
            }
            if (used == 4 && !memcmp(line, "stop", 4)) _exit(0);
            if (used == 6 && !memcmp(line, "reload", 6)) {
                while (eventfd_write(wake, 1)) {
                    if (errno == EAGAIN) break;
                    if (errno != EINTR) _exit(2);
                }
            }
            used = 0;
        }
    }
}

static bool wt_add(void *ctx, const char *path, unsigned kind, uint32_t root_id)
{
    (void)root_id;
    if (kind != SNAP_DIR) return true;
    // Watch the opened directory, never a replacement symlink at its name.
    int dir = open_dir(path);
    if (dir < 0) return false;
    char target[64];
    snprintf(target, sizeof target, "/proc/self/fd/%d", dir);
    uint32_t mask = IN_ONLYDIR | IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE |
                    IN_CREATE | IN_DELETE | IN_MOVE | IN_DELETE_SELF | IN_MOVE_SELF;
    int wd = inotify_add_watch(*(int *)ctx, target, mask);
    close(dir);
    return wd >= 0;
}

static int wt_listen(const char *state, char **paths, int n, bool managed, bool *warned)
{
    if (!n) return -1;
    int fd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
    bool complete = fd >= 0;
    for (int i = 0; fd >= 0 && i < n; ++i) {
        if (!wt_add(&fd, paths[i], SNAP_DIR, i) ||
            !snapshot_walk(&fd, wt_add, state, paths[i], i)) complete = false;
    }
    // Keep any working watches on exhaustion. Full scans retry installation.
    if (!complete && !managed && !*warned)
        fputs("elocate: incomplete inotify coverage, using periodic scans.\n", stderr);
    *warned = !complete;
    return fd;
}

struct wt_pending {
    bool changed, rebuild, reload;
};

static bool wt_events(int fd, struct wt_pending *pending)
{
    _Alignas(struct inotify_event) char buf[65536];
    ssize_t n = read(fd, buf, sizeof buf);
    if (n < 0) return errno == EAGAIN || errno == EINTR;
    if (!n) return false;
    for (ssize_t off = 0; off < n; ) {
        const struct inotify_event *ev = (const void *)(buf + off);
        off += sizeof *ev + ev->len;
        if (ev->len && (!strcmp(ev->name, ".git") || !strcmp(ev->name, ".hg") ||
                        !strcmp(ev->name, ".svn"))) continue;
        pending->changed = true;
        if (ev->mask & (IN_ISDIR | IN_UNMOUNT | IN_Q_OVERFLOW | IN_IGNORED |
                        IN_MOVE_SELF | IN_DELETE_SELF)) pending->rebuild = true;
    }
    return true;
}

static bool wt_wait(int *listener, int wake, int64_t deadline, struct wt_pending *pending)
{
    struct pollfd fds[] = {{*listener, POLLIN, 0}, {wake, POLLIN, 0}};
    int64_t until = wt_now() + 3000; // Discover root changes without a full scan.
    if (deadline < until) until = deadline;
    *pending = (struct wt_pending){0};
    for (;;) {
        int64_t left = until - wt_now();
        if (left <= 0) return true;
        int rc = poll(fds, 2, (int)left);
        if (rc < 0 && errno == EINTR) continue;
        if (rc <= 0) return rc == 0;
        if (fds[1].revents) {
            eventfd_t value;
            if (eventfd_read(wake, &value)) {
                if (errno == EINTR) continue;
                return false;
            }
            pending->reload = true;
            return true;
        }
        if (fds[0].revents) {
            if ((fds[0].revents & ~POLLIN) || !wt_events(*listener, pending)) {
                close(*listener);
                *listener = -1;
                pending->changed = pending->rebuild = true;
                return true;
            }
            // The first event sets the upper bound, even under steady writes.
            int64_t debounce = wt_now() + 200;
            if (pending->changed && debounce < until) until = debounce;
        }
    }
}

static void wt_free(char **paths, int n)
{
    for (int i = 0; i < n; ++i) free(paths[i]);
    free(paths);
}

static int wt_order(const void *a, const void *b)
{
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static bool wt_locked(const char *state, int lock)
{
    int current = open_dir(state);
    if (current < 0) return false;
    struct stat a, b;
    bool same = !fstat(lock, &a) && !fstat(current, &b) &&
                a.st_dev == b.st_dev && a.st_ino == b.st_ino;
    close(current);
    return same;
}

static void wt_report(bool managed, const char *reason, char **paths, int n, int errors)
{
    if (managed) {
        printf("{\"event\":\"scan\",\"reason\":\"%s\",\"count\":%d,\"errors\":%d}\n",
               reason, n, errors);
    } else {
        for (int i = 0; i < n; ++i) {
            fputs("{\"path\":", stdout);
            json_string(stdout, paths[i]);
            printf(",\"reason\":\"%s\",\"errors\":%d}\n", reason, errors);
        }
        if (errors) fputs("elocate: watch reconciliation failed.\n", stderr);
    }
    fflush(stdout);
}

static int watch_main(const char *state, bool managed, int interval, int daily_minutes)
{
    if (interval < 1 || interval > 86400 || daily_minutes < -1 || daily_minutes >= 1440)
        return 2;
    int lock = open_dir(state);
    if (lock < 0) return 2;
    if (flock(lock, LOCK_EX | LOCK_NB)) {
        int status = errno == EWOULDBLOCK ? 75 : 2;
        if (status == 75 && !managed)
            fputs("elocate: another watcher owns this index.\n", stderr);
        close(lock);
        return status;
    }
    signal(SIGTERM, wt_stop);
    signal(SIGINT, wt_stop);
    int wake = -1;
    pthread_t control;
    if (managed) {
        wake = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
        if (wake < 0 || pthread_create(&control, NULL, wt_commands, &wake)) {
            if (wake >= 0) close(wake);
            close(lock);
            return 2;
        }
        puts("{\"event\":\"ready\"}");
        fflush(stdout);
    }

    int listener = -1, count = 0, last_day = INT_MIN;
    char **paths = NULL;
    int64_t deadline = 0;
    bool warned = false, startup = true, retry = false;
    struct wt_pending pending = {0};
    do {
        if (!wt_locked(state, lock)) break;
        char **next = NULL;
        int n = watch_roots(state, &next);
        if (n > 1) qsort(next, (size_t)n, sizeof *next, wt_order);
        bool different = retry || n != count;
        for (int i = 0; !different && i < n; ++i)
            different = strcmp(next[i], paths[i]) != 0;
        time_t now = time(NULL);
        struct tm local;
        bool daily = localtime_r(&now, &local) && wt_daily_due(daily_minutes, &last_day, &local);
        const char *full = startup ? "startup" : pending.reload ? "reload" :
                           daily ? "daily" : wt_now() >= deadline ? "interval" : NULL;
        const char *reason = full ? full : different ? "roots" :
                             pending.changed ? "event" : NULL;
        retry = n < 0;
        if (retry) {
            wt_report(managed, reason, NULL, 0, 1);
        } else {
            wt_free(paths, count);
            paths = next;
            count = n;
            if (reason) {
                // Install before reconciliation so events during the scan queue up.
                if (full || different || pending.rebuild || listener < 0) {
                    if (listener >= 0) close(listener);
                    listener = wt_listen(state, paths, count, managed, &warned);
                }
                if (!wt_locked(state, lock)) break;
                int errors = count > 0 && watch_update(state) != 0;
                wt_report(managed, reason, paths, count, errors);
            }
        }
        if (full) deadline = wt_now() + (int64_t)interval * 1000;
        startup = false;
    } while (wt_wait(&listener, wake, deadline, &pending));

    if (managed) {
        pthread_cancel(control);
        pthread_join(control, NULL);
        close(wake);
    }
    if (listener >= 0) close(listener);
    wt_free(paths, count);
    close(lock);
    return 2; // Losing the state lock or a control descriptor requires a restart.
}
#endif
