/* Local ERM frontend selection for GnuPG and sudo -A. Linux, never setuid.
 * GnuPG keeps its entire conversation with stock Pinentry. The sudo adapter
 * translates one Assuan response to the dedicated askpass pipe. */
#define _GNU_SOURCE
#include <assuan.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

static int has_display(void)
{
    const char *x = getenv("DISPLAY"), *w = getenv("WAYLAND_DISPLAY");
    return (x && *x) || (w && *w);
}

static const char *frontend(int graphical)
{
    static const char *const gui[] = {
#ifdef ERM_PREFER_QT
        "/usr/bin/pinentry-qt",
#endif
        "/usr/bin/pinentry-gtk", "/usr/bin/pinentry-gtk-2",
#ifndef ERM_PREFER_QT
        "/usr/bin/pinentry-qt",
#endif
        "/usr/bin/pinentry-gnome3", NULL
    };
    static const char *const tty[] = {
        "/usr/bin/pinentry-curses", "/usr/bin/pinentry-tty", NULL
    };
    const char *const *p = graphical ? gui : tty;

    for (; *p; ++p) {
        struct stat st;
        if (stat(*p, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == 0 &&
            !(st.st_mode & (S_IWGRP | S_IWOTH)) && access(*p, X_OK) == 0)
            return *p;
    }
    return NULL;
}

struct answer {
    size_t len;
    unsigned char bytes[1025];
};

/* libassuan handles percent decoding. Do not emit anything until final OK,
 * even if the frontend sent a data record before cancellation. */
static gpg_error_t collect(void *arg, const void *data, size_t count)
{
    struct answer *a = arg;
    if (!count) return 0;
    if (count > sizeof a->bytes - 1 - a->len || memchr(data, 0, count) ||
        memchr(data, '\r', count) || memchr(data, '\n', count))
        return gpg_error(GPG_ERR_INV_DATA);
    memcpy(a->bytes + a->len, data, count);
    a->len += count;
    return 0;
}

static int askpass(const char *path)
{
    struct stat out;
    const struct rlimit no_core = {0, 0};
    const char *args[] = {path, "--timeout", "120", NULL};
    const char *const setup[] = {
        "SETTITLE ERM - sudo",
        "SETDESC Authenticate a local sudo request. Cancel unless you initiated it.",
        "SETPROMPT Sudo password:",
        "SETOK Authenticate", "SETCANCEL Cancel", NULL
    };
    assuan_context_t ctx = NULL;
    struct answer a = {0};
    int result = 1;

    /* Do not inherit optional Assuan tracing in the helper or GUI child. */
    unsetenv("ASSUAN_DEBUG");
    unsetenv("ASSUAN_FULL_LOGGING");
    /* sudo gives the askpass child a pipe. Never write to a terminal/file. */
    if (fstat(STDOUT_FILENO, &out) || !S_ISFIFO(out.st_mode) ||
        setrlimit(RLIMIT_CORE, &no_core) || prctl(PR_SET_DUMPABLE, 0) ||
        !assuan_check_version(NULL) || assuan_new(&ctx))
        return 1;
    assuan_set_flag(ctx, ASSUAN_NO_LOGGING, 1);
    assuan_begin_confidential(ctx);
    if (assuan_pipe_connect(ctx, path, args, NULL, NULL, NULL, 0))
        goto done;
    for (const char *const *p = setup; *p; ++p)
        if (assuan_transact(ctx, *p, NULL, NULL, NULL, NULL, NULL, NULL))
            goto done;
    if (mlock(&a, sizeof a)) goto done;
    if (!assuan_transact(ctx, "GETPIN", collect, &a, NULL, NULL, NULL, NULL) && a.len) {
        _Static_assert(sizeof a.bytes <= PIPE_BUF, "askpass response fits one write");
        a.bytes[a.len++] = '\n';
        signal(SIGPIPE, SIG_IGN);
        if (write(STDOUT_FILENO, a.bytes, a.len) == (ssize_t)a.len)
            result = 0;
    }
    explicit_bzero(&a, sizeof a);
    munlock(&a, sizeof a);
done:
    assuan_release(ctx);
    return result;
}

static int run_agent(const char *path, char **argv)
{
    if (!path) return 1;
    argv[0] = (char *)path;
    execv(path, argv);
    return 1;
}

int main(int argc, char **argv)
{
    if (argc < 1 || getuid() != geteuid() || getgid() != getegid()) return 1;
    const char *base = strrchr(argv[0], '/');
    base = base ? base + 1 : argv[0];
    int graphical = has_display();

    if (strcmp(base, "erm-askpass") == 0) {
        /* The sudo prompt can be customized by callers. Never inject it into
         * the Assuan protocol or let it impersonate a GPG prompt. */
        if (!graphical || argc > 2) return 1;
        const char *path = frontend(1);
        return path ? askpass(path) : 1;
    }
    /* GPG mode. Forward all agent options and file descriptors untouched. */
    for (int i = 1; i < argc; i++)
        if (!strcmp(argv[i], "--display") || !strncmp(argv[i], "--display=", 10)
            || !strcmp(argv[i], "-D"))
            graphical = 1;
    const char *path = frontend(graphical);
    if (!path && graphical) path = frontend(0);
    return run_agent(path, argv);
}
