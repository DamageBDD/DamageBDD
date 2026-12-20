/* Keep greetd's controlling terminal outside BEAM: open_port() creates a new
 * session on Linux, so it cannot launch an Xorg console client directly.
 * This unprivileged, one-child broker never calls setsid() or changes uid. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/vt.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define MAGIC UINT32_C(0x45524d31)
#define LOG_FRAME 1u
#define EXIT_FRAME 2u
#define FAILURE 125

struct request { uint32_t magic, display, vt; char authority[PATH_MAX]; };
struct frame { uint32_t kind, size; };
static volatile sig_atomic_t stopping;

static void signal_seen(int sig) { if (sig != SIGCHLD) stopping = sig; }
static long long now_ms(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) < 0) return 0;
    return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
static int fail(const char *message) {
    fprintf(stderr, "erm_tty_owner: %s\n", message);
    return FAILURE;
}
static int number(const char *s, unsigned max, unsigned *out) {
    unsigned n = 0;
    if (!s || !*s) return 0;
    for (; *s; s++) {
        if (*s < '0' || *s > '9' || n > (max - (unsigned)(*s - '0')) / 10) return 0;
        n = n * 10 + (unsigned)(*s - '0');
    }
    *out = n;
    return n <= max;
}
static int private_path(const char *path, mode_t type) {
    struct stat st;
    return path && path[0] == '/' && lstat(path, &st) == 0 &&
        (st.st_mode & S_IFMT) == type && st.st_uid == getuid() && !(st.st_mode & 077);
}
static int desktop_home_ok(const char *home) {
    struct stat st;
    return !home || (home[0] == '/' && stat(home, &st) == 0 &&
                     S_ISDIR(st.st_mode) && st.st_uid == getuid());
}
static int peer_ok(int fd) {
    struct ucred cred;
    socklen_t size = sizeof(cred);
    return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &size) == 0 &&
        size == sizeof(cred) && cred.uid == getuid();
}
static int parent_death(pid_t parent) {
    return prctl(PR_SET_PDEATHSIG, SIGTERM) == 0 && getppid() == parent;
}
static int io_all(int fd, void *data, size_t size, int writing, int timeout) {
    unsigned char *p = data;
    long long until = timeout < 0 ? 0 : now_ms() + timeout;
    while (size && !stopping) {
        int remain = timeout < 0 ? -1 : (int)(until - now_ms());
        struct pollfd ready = {fd, writing ? POLLOUT : POLLIN, 0};
        if (timeout >= 0 && remain <= 0) return 0;
        int polled = poll(&ready, 1, remain);
        if (polled < 0 && errno == EINTR) continue;
        if (polled <= 0) return 0;
        ssize_t n = writing ? write(fd, p, size) : read(fd, p, size);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n <= 0) return 0;
        p += n;
        size -= (size_t)n;
    }
    return size == 0;
}
static int frame(int fd, uint32_t kind, const void *data, uint32_t size) {
    struct frame h = {kind, size};
    return io_all(fd, &h, sizeof(h), 1, 1000) &&
        io_all(fd, (void *)data, size, 1, 1000);
}
static void finish_client(int fd, uint32_t status) {
    if (fd >= 0) { (void)frame(fd, EXIT_FRAME, &status, sizeof(status)); close(fd); }
}
static int status_code(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : FAILURE;
}
static int tty_number(unsigned *vt) {
    struct stat st;
    unsigned actual = 0, given = 0;
    const char *env = getenv("XDG_VTNR");
    if (!isatty(STDIN_FILENO) || tcgetsid(STDIN_FILENO) != getsid(0) ||
        fstat(STDIN_FILENO, &st) < 0) return 0;
    if (major(st.st_rdev) == 4 && minor(st.st_rdev) >= 1 && minor(st.st_rdev) <= 63)
        actual = minor(st.st_rdev);
    if (env && (!number(env, 63, &given) || !given)) return 0;
    if (actual && given && actual != given) return 0;
    *vt = actual ? actual : given;
    if (actual) {
        /* A desktop can close on a parked VT. Wait here before its replacement
         * greeter starts Xorg, which would otherwise take the foreground. */
        while (ioctl(STDIN_FILENO, VT_WAITACTIVE, (unsigned long)actual) < 0) {
            if (errno != EINTR || stopping) return 0;
        }
    }
    return *vt != 0;
}
/* ERM publishes one graphical environment into the systemd manager per UID.
 * Hold the private launch directory until both BEAM and Xorg are reaped. No
 * lockfile deletion race, stale PID, or inherited lock in desktop children. */
static int lock_desktop(void) {
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    char path[PATH_MAX];
    if (!private_path(runtime, S_IFDIR) ||
        snprintf(path, sizeof(path), "%s/erm-dm", runtime) >= (int)sizeof(path) ||
        !private_path(path, S_IFDIR)) return -1;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}
static int listener(char *dir, size_t dir_size, char *path, size_t path_size) {
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    if (!private_path(runtime, S_IFDIR)) return -1;
    if (snprintf(dir, dir_size, "%s/erm-tty-XXXXXX", runtime) >= (int)dir_size) {
        *dir = '\0'; return -1;
    }
    if (!mkdtemp(dir)) { *dir = '\0'; return -1; }
    if (snprintf(path, path_size, "%s/socket", dir) >= (int)path_size ||
        strlen(path) >= sizeof(addr.sun_path)) { *path = '\0'; return -1; }
    memcpy(addr.sun_path, path, strlen(path) + 1);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) return -1;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || chmod(path, 0600) < 0 ||
        listen(fd, 4) < 0) { close(fd); return -1; }
    return fd;
}
static void reset_child_signals(void) {
    struct sigaction sa = {.sa_handler = SIG_DFL};
    sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGTERM, &sa, NULL); (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGHUP, &sa, NULL); (void)sigaction(SIGCHLD, &sa, NULL);
    (void)sigaction(SIGPIPE, &sa, NULL);
}
static pid_t start_xorg(const char *exe, const struct request *r, int *output) {
    int pipes[2];
    if (pipe2(pipes, O_CLOEXEC) < 0) return -1;
    pid_t parent = getpid(), pid = fork();
    if (pid == 0) {
        char display[24], vt[24];
        reset_child_signals();
        if (!parent_death(parent) || dup2(pipes[1], STDOUT_FILENO) < 0 ||
            dup2(pipes[1], STDERR_FILENO) < 0) _exit(FAILURE);
        close(pipes[0]); close(pipes[1]);
        (void)unsetenv("ERM_DM_TTY_SOCKET");
        const char *home = getenv("ERM_DM_DESKTOP_HOME");
        if (!desktop_home_ok(home) || (home && (setenv("HOME", home, 1) || chdir(home))))
            _exit(FAILURE);
        (void)unsetenv("ERM_DM_DESKTOP_HOME");
        snprintf(display, sizeof(display), ":%u", r->display);
        snprintf(vt, sizeof(vt), "vt%u", r->vt);
        const char *handoff = getenv("ERM_PHONE_HANDOFF");
        if (handoff && !strcmp(handoff, "1") && r->vt == 1) {
            execl(exe, exe, display, "-auth", r->authority, "-nolisten", "tcp", "-keeptty",
                  "-novtswitch", "-background", "none", vt, (char *)NULL);
        } else {
            execl(exe, exe, display, "-auth", r->authority, "-nolisten", "tcp", "-keeptty",
                  "-novtswitch", vt, (char *)NULL);
        }
        _exit(127);
    }
    close(pipes[1]);
    if (pid < 0) { close(pipes[0]); return -1; }
    (void)fcntl(pipes[0], F_SETFL, O_NONBLOCK);
    *output = pipes[0];
    return pid;
}
static void relay_output(int output, int *client) {
    char data[4096];
    ssize_t size = read(output, data, sizeof(data));
    if (size > 0 && *client >= 0 && !frame(*client, LOG_FRAME, data, (uint32_t)size)) {
        close(*client); *client = -1;
    }
}
static int host(const char *xorg, char **command) {
    char dir[PATH_MAX] = "", path[PATH_MAX] = "", vt_env[24];
    unsigned vt;
    pid_t beam = -1, xpid = -1;
    int client = -1, output = -1, beam_status = FAILURE << 8, listener_fd = -1;
    long long xstop = 0, bstop = 0;
    if (xorg[0] != '/' || command[0][0] != '/' || access(xorg, X_OK) || access(command[0], X_OK))
        return fail("host executables must be absolute executable paths");
    if (!desktop_home_ok(getenv("ERM_DM_DESKTOP_HOME"))) return fail("invalid desktop home");
    if (!tty_number(&vt)) return fail("an inherited controlling terminal and valid VT are required");
    int desktop_fd = lock_desktop();
    if (desktop_fd < 0) return fail("cannot claim this account's ERM desktop (already running or invalid runtime)");
    umask(077);
    listener_fd = listener(dir, sizeof(dir), path, sizeof(path));
    if (listener_fd < 0) { fail("cannot create private tty socket"); goto done; }
    snprintf(vt_env, sizeof(vt_env), "%u", vt);
    if (setenv("ERM_DM_TTY_SOCKET", path, 1) || setenv("XDG_VTNR", vt_env, 1)) goto done;
    pid_t parent = getpid();
    beam = fork();
    if (beam == 0) {
        reset_child_signals();
        if (!parent_death(parent)) _exit(FAILURE);
        execv(command[0], command);
        _exit(127);
    }
    if (beam < 0) goto done;
    for (;;) {
        int status;
        long long now = now_ms();
        if (beam > 0 && waitpid(beam, &status, WNOHANG) == beam) {
            beam = -1; beam_status = status;
        }
        if (xpid > 0 && waitpid(xpid, &status, WNOHANG) == xpid) {
            /* Drain available output; never wait for inherited grandchild pipes. */
            struct pollfd p = {output, POLLIN, 0};
            for (int i = 0; i < 64 && poll(&p, 1, 0) > 0 && (p.revents & POLLIN); i++)
                relay_output(output, &client);
            close(output); output = -1; xpid = -1; xstop = 0;
            finish_client(client, (uint32_t)status_code(status)); client = -1;
        }
        if ((stopping || beam < 0 || client < 0) && xpid > 0 && !xstop) {
            (void)kill(xpid, SIGTERM); xstop = now + 1500;
        }
        /* OTP needs its supervisor shutdown window to stop the user target and
         * remove activation environment. Xorg retains the shorter grace. */
        if (stopping && beam > 0 && !bstop) { (void)kill(beam, SIGTERM); bstop = now + 30000; }
        if (xstop && xpid > 0 && now >= xstop) { (void)kill(xpid, SIGKILL); xstop = now + 1000; }
        if (bstop && beam > 0 && now >= bstop) { (void)kill(beam, SIGKILL); bstop = now + 1000; }
        if (beam < 0 && xpid < 0) break;
        struct pollfd fds[3] = {
            {stopping || beam < 0 ? -1 : listener_fd, POLLIN, 0},
            {client, POLLIN, 0}, {output, POLLIN, 0}
        };
        if (poll(fds, 3, 100) < 0) continue;
        if (client >= 0 && fds[1].revents) { close(client); client = -1; }
        if (output >= 0 && (fds[2].revents & POLLIN)) relay_output(output, &client);
        if (fds[0].revents & POLLIN) {
            int fd = accept4(listener_fd, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
            struct request r;
            if (fd < 0) continue;
            if (xpid > 0 || !peer_ok(fd) || !io_all(fd, &r, sizeof(r), 0, 2000) ||
                r.magic != MAGIC || r.display > 65535 || r.vt != vt ||
                !memchr(r.authority, '\0', sizeof(r.authority)) ||
                !private_path(r.authority, S_IFREG)) { finish_client(fd, FAILURE); continue; }
            xpid = start_xorg(xorg, &r, &output);
            if (xpid < 0) finish_client(fd, FAILURE);
            else client = fd;
        }
    }
done:
    if (client >= 0) close(client);
    if (output >= 0) close(output);
    if (listener_fd >= 0) close(listener_fd);
    if (*path) (void)unlink(path);
    if (*dir) (void)rmdir(dir);
    close(desktop_fd);
    return status_code(beam_status);
}
static int xorg_client(const char *display, const char *authority, const char *vt_text) {
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    struct request r = {.magic = MAGIC};
    char directory[PATH_MAX], data[4096];
    const char *socket_path = getenv("ERM_DM_TTY_SOCKET");
    if (display[0] != ':' || !number(display + 1, 65535, &r.display) ||
        !number(vt_text, 63, &r.vt) || !r.vt || !private_path(authority, S_IFREG) ||
        strlen(authority) >= sizeof(r.authority)) return fail("invalid display, VT or private authority");
    if (!socket_path || strlen(socket_path) >= sizeof(addr.sun_path) ||
        !private_path(socket_path, S_IFSOCK)) return fail("private tty socket is missing");
    strcpy(directory, socket_path);
    char *slash = strrchr(directory, '/');
    if (!slash || slash == directory) return fail("invalid tty socket directory");
    *slash = '\0';
    if (!private_path(directory, S_IFDIR)) return fail("invalid tty socket directory");
    memcpy(addr.sun_path, socket_path, strlen(socket_path) + 1);
    memcpy(r.authority, authority, strlen(authority) + 1);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return fail("cannot open tty socket");
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || !peer_ok(fd) ||
        !io_all(fd, &r, sizeof(r), 1, 2000)) { close(fd); return fail("cannot contact tty owner"); }
    for (;;) {
        struct frame h;
        if (!io_all(fd, &h, sizeof(h), 0, -1)) break;
        if (h.kind == EXIT_FRAME && h.size == sizeof(uint32_t)) {
            uint32_t status;
            if (io_all(fd, &status, sizeof(status), 0, 2000) && status <= 255) {
                close(fd); return (int)status;
            }
            break;
        }
        if (h.kind != LOG_FRAME || h.size > sizeof(data) ||
            !io_all(fd, data, h.size, 0, 2000) ||
            !io_all(STDOUT_FILENO, data, h.size, 1, -1)) break;
    }
    close(fd);
    return stopping ? 128 + stopping : fail("tty owner disconnected");
}
int main(int argc, char **argv) {
    struct sigaction sa = {.sa_handler = signal_seen};
    sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGTERM, &sa, NULL); (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGHUP, &sa, NULL); (void)sigaction(SIGCHLD, &sa, NULL);
    (void)signal(SIGPIPE, SIG_IGN);
    if (!parent_death(getppid())) return fail("parent exited");
    if (argc >= 5 && !strcmp(argv[1], "--host") && !strcmp(argv[3], "--"))
        return host(argv[2], &argv[4]);
    if (argc == 5 && !strcmp(argv[1], "--xorg")) return xorg_client(argv[2], argv[3], argv[4]);
    fprintf(stderr, "usage: erm_tty_owner --host ABS_XORG -- ABS_COMMAND [ARGS...]\n"
                    "       erm_tty_owner --xorg :DISPLAY ABS_AUTHORITY VT\n");
    return 2;
}
