/* Systemd runs this fixed launcher on tty1. No session-supplied paths,
 * arguments, configuration or requests are processed with privileges. */
#define _GNU_SOURCE
#include <X11/Xauth.h>
#include <fcntl.h>
#include <grp.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/un.h>
#include <unistd.h>
#include <termios.h>

#define DIR "/run/erm-phone-seat"
#define AUTH DIR "/server.auth"
#define SOCKET_FILE DIR "/control"
#define SERVER "/usr/lib/Xorg"
#define COVER "/opt/erm-user/bin/erm-phone-cover"
#define LOGO "/usr/share/plymouth/themes/erm-pinephone/logo.png"

int run_seat(int listener, pid_t server, const char *cover, const char *logo);
int peer_supported(void);

static int fail(const char *reason)
{
    fprintf(stderr, "erm-phone-seat: %s\n", reason);
    return 1;
}

static int write_auth(uid_t owner)
{
    char key[16];
    if (getrandom(key, sizeof key, 0) != sizeof key) return 0;
    Xauth record = {.family = FamilyWild, .address = "", .number = "0",
        .number_length = 1, .name = "MIT-MAGIC-COOKIE-1", .name_length = 18,
        .data = key, .data_length = sizeof key};
    FILE *out = fopen(AUTH, "wxe");
    if (!out) return 0;
    int ok = XauWriteAuth(out, &record) && !fflush(out) &&
             !fchmod(fileno(out), 0400) && !fchown(fileno(out), owner, (gid_t)-1);
    explicit_bzero(key, sizeof key);
    return !fclose(out) && ok;
}

int main(int argc, char **argv)
{
    if (argc == 2 && !strcmp(argv[1], "--check"))
        return peer_supported() ? 0 : fail("kernel lacks SO_PEERPIDFD");
    if (argc != 1 || getuid() || geteuid()) return fail("requires the seat service");
    struct stat st;
    if (lstat(DIR, &st) || !S_ISDIR(st.st_mode) || st.st_uid || (st.st_mode & 022) ||
        fstat(0, &st) || !S_ISCHR(st.st_mode) || st.st_rdev != makedev(4, 1) ||
        tcgetsid(0) != getsid(0)) return fail("require root-owned runtime directory and tty1");
    struct passwd *pw = getpwnam("erm-seat");
    if (!pw || !pw->pw_uid || !pw->pw_gid) return fail("missing seat account");
    uid_t uid = pw->pw_uid;
    gid_t gid = pw->pw_gid;
    umask(077);
    unlink(SOCKET_FILE);
    unlink(AUTH);
    if (!write_auth(uid)) return fail("cannot create the server authority");
    int sock = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    struct sockaddr_un address = {.sun_family = AF_UNIX, .sun_path = SOCKET_FILE};
    if (sock < 0 || bind(sock, (struct sockaddr *)&address, sizeof address) ||
        chmod(SOCKET_FILE, 0666)) return fail("cannot bind seat socket");
    if (clearenv() || setenv("PATH", "/usr/bin", 1) || setenv("HOME", "/", 1) ||
        setenv("DISPLAY", ":0", 1) || setenv("XAUTHORITY", AUTH, 1))
        return fail("cannot prepare server environment");

    /* Wait for this specific X server to report readiness before using
     * the bootstrap cookie. Never probe an arbitrary server already on :0. */
    sigset_t waitset;
    sigemptyset(&waitset);
    sigaddset(&waitset, SIGUSR1);
    sigaddset(&waitset, SIGCHLD);
    if (sigprocmask(SIG_BLOCK, &waitset, NULL)) return 1;
    /* Only the first server can inherit Plymouth. Never show pixels from
     * a previous desktop on logout, including after a service crash.
     * The marker lives outside the per-generation RuntimeDirectory. */
    int initial = !access("/run/erm-phone-splash", F_OK) &&
                  mkdir("/run/erm-phone-seat-first", 0700) == 0;
    pid_t parent = getpid(), server = fork();
    if (server < 0) return fail("cannot fork Xorg");
    if (!server) {
        if (prctl(PR_SET_PDEATHSIG, SIGTERM) || getppid() != parent ||
            signal(SIGUSR1, SIG_IGN) == SIG_ERR ||
            sigprocmask(SIG_UNBLOCK, &waitset, NULL)) _exit(1);
        char *args[] = {SERVER, ":0", "-auth", AUTH, "-nolisten", "tcp", "-noreset",
                        "-keeptty", "-novtswitch", "vt1",
                        initial ? "-background" : NULL, "none", NULL};
        execv(SERVER, args);
        _exit(127);
    }
    int null = open("/dev/null", O_RDONLY | O_CLOEXEC);
    if (null < 0 || dup2(null, 0) < 0 || setgroups(0, NULL) ||
        setresgid(gid, gid, gid) || setresuid(uid, uid, uid) ||
        prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || prctl(PR_SET_DUMPABLE, 0))
        return fail("cannot drop seat privileges");
    close(null);
    alarm(16);
    siginfo_t info;
    if (sigwaitinfo(&waitset, &info) != SIGUSR1 || info.si_pid != server ||
        sigprocmask(SIG_UNBLOCK, &waitset, NULL))
        return fail("Xorg failed to start");
    alarm(0);
    fprintf(stderr, "ERM seat started Xorg pid=%ld on :0\n", (long)server);
    /* listen() captures erm-seat credentials for the unprivileged wrapper. */
    return run_seat(sock, server, COVER, LOGO);
}
