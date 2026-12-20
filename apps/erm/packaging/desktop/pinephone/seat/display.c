/* Unprivileged greetd display client. The peer PID observed by the seat
 * execs BEAM in place. Its parent owns the per-user lock and cleans up. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/openat2.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

enum { FAILURE = 125, COOKIE = 16 };

static int fail(const char *message)
{
    fprintf(stderr, "erm-phone-display: %s\n", message);
    return FAILURE;
}

static int directory(int parent, const char *name)
{
    struct open_how how = {.flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC,
                           .resolve = RESOLVE_NO_SYMLINKS};
    struct stat st;
    int fd = syscall(SYS_openat2, parent, name, &how, sizeof how);
    if (fd >= 0 && !fstat(fd, &st) && st.st_uid == getuid() && (st.st_mode & 0777) == 0700)
        return fd;
    if (fd >= 0) close(fd);
    return -1;
}

static int launch_dir(const char *role, char *path)
{
    const char *base = getenv("XDG_RUNTIME_DIR"), *home = getenv("HOME");
    const char alnum[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    if (!base || *base != '/' || !home) return -1;
    int n = snprintf(path, PATH_MAX, "%s/erm-dm/%s.", base, role);
    if (n <= 0 || n >= PATH_MAX || strncmp(home, path, n) || strlen(home+n) != 8 ||
        strspn(home+n, alnum) != 8 || snprintf(path, PATH_MAX, "%s/Xauthority", home) >= PATH_MAX)
        return -1;
    int run = directory(AT_FDCWD, base);
    if (run < 0) return -1;
    int lock = directory(run, "erm-dm");
    close(run);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) return -1;
    /* The parent keeps lock open through waitpid. CLOEXEC excludes BEAM
     * and all desktop descendants. */
    return directory(lock, strrchr(home, '/') + 1);
}

static int connect_seat(void)
{
    const struct sockaddr_un addr = {.sun_family = AF_UNIX,
        .sun_path = "/run/erm-phone-seat/control"};
    struct passwd *seat = getpwnam("erm-seat");
    if (!seat || !seat->pw_uid || seat->pw_uid == getuid()) return -1;
    /* The seat closes its listener during renewal. Retry only while the
     * endpoint is absent. Never replay a request or retry a rejection. */
    for (unsigned attempt = 0; ; ++attempt) {
        int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
        if (fd < 0) return -1;
        if (!connect(fd, (const struct sockaddr *)&addr, sizeof addr)) {
            struct ucred peer;
            socklen_t size = sizeof peer;
            if (!getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &size) &&
                size == sizeof peer && peer.pid > 0 && peer.uid == seat->pw_uid) return fd;
            close(fd);
            return -1;
        }
        int reason = errno;
        close(fd);
        if (attempt >= 150 || (reason != ENOENT && reason != ECONNREFUSED)) return -1;
        if (poll(NULL, 0, 100) < 0) return -1;
    }
}

static int request(int fd, char role, unsigned char cookie[COOKIE])
{
    struct pollfd wait = {.fd = fd, .events = POLLIN};
    struct iovec data = {cookie, COOKIE};
    struct msghdr msg = {.msg_iov = &data, .msg_iovlen = 1};
    return send(fd, &role, 1, MSG_NOSIGNAL) == 1 &&
        poll(&wait, 1, 5000) == 1 && (wait.revents & POLLIN) &&
        recvmsg(fd, &msg, MSG_CMSG_CLOEXEC) == COOKIE &&
        !(msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC));
}

/* Xauthority has big-endian 16-bit family and counted binary fields.
 * FamilyLocal=256, local host, display number 0, mechanism, cookie. */
static int write_record(int out, unsigned char cookie[COOKIE])
{
    char host[HOST_NAME_MAX + 1];
    if (gethostname(host, sizeof host) || !*host) return 0;
    size_t n = strlen(host);
    unsigned char header[] = {1, 0, (unsigned char)(n >> 8), (unsigned char)n};
    char fields[] = "\000\001" "0" "\000\022" "MIT-MAGIC-COOKIE-1" "\000\020";
    struct iovec record[] = {{header, sizeof header}, {host, n},
                             {fields, sizeof fields - 1}, {cookie, COOKIE}};
    size_t bytes = sizeof header + n + sizeof fields - 1 + COOKIE;
    return writev(out, record, 4) == (ssize_t)bytes;
}

static int launch(char role, char **command, int out, const char *path)
{
    alarm(22);
    int fd = connect_seat();
    if (fd < 0) return fail("cannot verify the seat broker");
    unsigned char cookie[COOKIE];
    int ok = request(fd, role, cookie);
    close(fd);
    if (ok) ok = write_record(out, cookie);
    explicit_bzero(cookie, sizeof cookie);
    if (close(out) || !ok) return fail("display authorization failed");
    if (unsetenv("XAUTHLOCALHOSTNAME") || setenv("DISPLAY", ":0", 1) ||
        setenv("XAUTHORITY", path, 1)) return fail("cannot set the display environment");
    alarm(0);
    execv(command[0], command);
    return fail("cannot start the ERM host");
}

static int supervise(pid_t child, const sigset_t *signals)
{
    int status, stopping = 0;
    struct timespec grace = {.tv_sec = 25};
    for (;;) {
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child) break;
        if (result < 0 && errno != EINTR) return FAILURE;
        int sig = sigtimedwait(signals, NULL, stopping ? &grace : NULL);
        if (sig == SIGCHLD || (sig < 0 && errno == EINTR)) continue;
        if (sig < 0 || stopping) sig = SIGKILL;
        (void)kill(child, sig);
        stopping = 1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

int main(int argc, char **argv)
{
    if (argc < 4 || (strcmp(argv[1], "greeter") && strcmp(argv[1], "session")) ||
        strcmp(argv[2], "--") || argv[3][0] != '/') return 64;
    if (!getuid() || getuid() != geteuid() || getgid() != getegid())
        return fail("an unprivileged login is required");
    char path[PATH_MAX];
    int home = launch_dir(argv[1], path);
    if (home < 0) return fail("invalid private runtime or desktop already active");
    sigset_t signals;
    sigemptyset(&signals);
    sigaddset(&signals, SIGCHLD);
    sigaddset(&signals, SIGTERM);
    sigaddset(&signals, SIGHUP);
    sigaddset(&signals, SIGINT);
    if (sigprocmask(SIG_BLOCK, &signals, NULL) || signal(SIGCHLD, SIG_DFL) == SIG_ERR)
        return fail("cannot supervise the ERM host");
    umask(077);
    int out = openat(home, "Xauthority", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (out < 0) return fail("cannot create private display authority");
    pid_t parent = getpid(), child = fork();
    if (!child) {
        if (prctl(PR_SET_PDEATHSIG, SIGKILL) || getppid() != parent ||
            sigprocmask(SIG_UNBLOCK, &signals, NULL)) _exit(FAILURE);
        _exit(launch(argv[1][0] == 'g' ? 'G' : 'D', &argv[3], out, path));
    }
    int status = child < 0 ? fail("cannot fork the ERM host") : supervise(child, &signals);
    /* Do not remove a file substituted by another same-UID process. */
    struct stat original, current;
    if (!fstat(out, &original) && !fstatat(home, "Xauthority", &current, AT_SYMLINK_NOFOLLOW) &&
        original.st_dev == current.st_dev && original.st_ino == current.st_ino)
        (void)unlinkat(home, "Xauthority", 0);
    return status;
}
