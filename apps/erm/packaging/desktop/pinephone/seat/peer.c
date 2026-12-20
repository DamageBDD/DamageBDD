/* The local socket is reachable before login. Only greetd's active PAM
 * session on this display can receive a cookie. No caller-supplied PID,
 * session ID, account name or environment variable identifies the client. */
#define _GNU_SOURCE
#include <fcntl.h>
#include <poll.h>
#include <pwd.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <systemd/sd-login.h>
#include <unistd.h>

/* Older AArch64 build headers may predate the running phone kernel. */
#if !defined(SO_PEERPIDFD) && (defined(__aarch64__) || defined(__x86_64__))
#define SO_PEERPIDFD 77
#endif

static int matches(const char *session, int (*get)(const char *, char **),
                   const char *expected)
{
    char *value = NULL;
    int ok = get(session, &value) >= 0 && value && !strcmp(value, expected);
    free(value);
    return ok;
}

static int alive(int pidfd)
{
    struct pollfd p = { .fd = pidfd, .events = POLLIN };
    return poll(&p, 1, 0) == 0;
}

/* Return a CLOEXEC lifetime handle to the connecting process, or -1. */
int validate_peer(int fd, char role, uid_t *uid)
{
    struct ucred peer;
    socklen_t n = sizeof peer;
    if (!uid || (role != 'G' && role != 'D') ||
        getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &n) || n != sizeof peer ||
        peer.pid <= 0 || peer.uid == 0 || peer.uid == geteuid()) return -1;

    const struct passwd *greeter = getpwnam("erm-greeter");
    if (!greeter || (peer.uid == greeter->pw_uid) != (role == 'G')) return -1;

    /* pidfd_open(peer.pid) could name a recycled PID. Pin the socket's
     * actual peer and bracket all numeric-PID lookups with liveness checks. */
    int pidfd = -1;
    n = sizeof pidfd;
    if (getsockopt(fd, SOL_SOCKET, SO_PEERPIDFD, &pidfd, &n) || pidfd < 0)
        return -1;
    char *session = NULL;
    uid_t owner;
    unsigned vt;
    int ok = n == sizeof pidfd && fcntl(pidfd, F_SETFD, FD_CLOEXEC) == 0 &&
             alive(pidfd) &&
             sd_pid_get_session(peer.pid, &session) >= 0 && session && *session &&
             sd_session_get_uid(session, &owner) >= 0 && owner == peer.uid &&
             sd_session_is_remote(session) == 0 &&
             sd_session_get_vt(session, &vt) >= 0 && vt == 1 &&
             matches(session, sd_session_get_seat, "seat0") &&
             matches(session, sd_session_get_type, "x11") &&
             matches(session, sd_session_get_class, role == 'G' ? "greeter" : "user") &&
             matches(session, sd_session_get_service,
                     role == 'G' ? "erm-phone-greeter" : "erm-phone-user") &&
             sd_session_is_active(session) > 0 && alive(pidfd);
    free(session);
    if (!ok) {
        close(pidfd);
        return -1;
    }
    *uid = peer.uid;
    return pidfd;
}

/* Exercise the kernel feature without touching a live seat or a PAM stack. */
int peer_supported(void)
{
    int pair[2], pidfd = -1;
    socklen_t size = sizeof pidfd;
    if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair)) return 0;
    int ok = !getsockopt(pair[0], SOL_SOCKET, SO_PEERPIDFD, &pidfd, &size) &&
             size == sizeof pidfd && pidfd >= 0;
    if (pidfd >= 0) close(pidfd);
    close(pair[0]);
    close(pair[1]);
    return ok;
}
