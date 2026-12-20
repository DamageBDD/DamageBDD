#!/usr/bin/env bash
# Real kernel peer credentials and pidfds. No live seat or PAM session needed.
set -euo pipefail
seat=$(cd "$(dirname "$0")/../../packaging/desktop/pinephone/seat" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir systemd
cat > systemd/sd-login.h <<'EOF'
int sd_pid_get_session(pid_t, char **);
int sd_session_get_uid(const char *, uid_t *);
int sd_session_get_vt(const char *, unsigned *);
int sd_session_is_remote(const char *);
int sd_session_is_active(const char *);
int sd_session_get_class(const char *, char **);
int sd_session_get_service(const char *, char **);
int sd_session_get_type(const char *, char **);
int sd_session_get_seat(const char *, char **);
EOF
cat > peer-test.c <<'EOF'
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <pwd.h>
#include <unistd.h>
uid_t fixture_euid(void);
struct passwd *fixture_greeter(const char *name);
#define geteuid fixture_euid
#define getpwnam fixture_greeter
#include "peer.c"
#undef geteuid
#undef getpwnam

static struct passwd greeter;
static uid_t broker, owner;
static pid_t client;
static const char *seat = "seat0", *kind = "x11", *class = "greeter", *service = "erm-phone-greeter";
static int active = 1, remote;
static unsigned vt = 1;
uid_t fixture_euid(void) { return broker; }
struct passwd *fixture_greeter(const char *name) {
    assert(!strcmp(name, "erm-greeter"));
    return &greeter;
}
int sd_pid_get_session(pid_t p, char **id) {
    if (p != client) return -ENODATA;
    *id = strdup("c1");
    return 0;
}
int sd_session_get_uid(const char *s, uid_t *v) { assert(!strcmp(s, "c1")); *v = owner; return 0; }
int sd_session_get_vt(const char *s, unsigned *v) { assert(s); *v = vt; return 0; }
int sd_session_is_remote(const char *s) { assert(s); return remote; }
int sd_session_is_active(const char *s) { assert(s); return active; }
#define FIELD(field, value) int sd_session_get_##field(const char *s, char **v) { \
    assert(s); if (!(value)) return -ENOENT; *v = strdup(value); return 0; }
FIELD(class, class)
FIELD(service, service)
FIELD(type, kind)
FIELD(seat, seat)

/* Create the test socket in the child so the kernel reports its actual
 * credentials. Pass one endpoint to the validator without opening a listener. */
static int exchange(int channel, int fd) {
    char data = 0;
    struct iovec io = {&data, 1};
    union { struct cmsghdr header; char space[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {.msg_iov = &io, .msg_iovlen = 1,
                          .msg_control = &control, .msg_controllen = sizeof control};
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    if (fd >= 0) {
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof fd);
        memcpy(CMSG_DATA(c), &fd, sizeof fd);
        assert(sendmsg(channel, &msg, 0) == 1);
    } else {
        assert(recvmsg(channel, &msg, 0) == 1 && c->cmsg_type == SCM_RIGHTS);
        memcpy(&fd, CMSG_DATA(c), sizeof fd);
    }
    return fd;
}

static void denied(int fd, char role) {
    uid_t uid = (uid_t)-1;
    assert(validate_peer(fd, role, &uid) < 0 && uid == (uid_t)-1);
}
int main(void) {
    alarm(8);
    uid_t uid;
    if (!getuid()) assert(!setuid(65534));
    owner = greeter.pw_uid = getuid();
    broker = owner + 1;
    int pipe[2];
    assert(!socketpair(AF_UNIX, SOCK_SEQPACKET, 0, pipe));
    client = fork();
    assert(client >= 0);
    if (!client) {
        close(pipe[1]);
        int pair[2];
        assert(!socketpair(AF_UNIX, SOCK_SEQPACKET, 0, pair));
        exchange(pipe[0], pair[0]);
        close(pair[0]);
        char cmd;
        assert(read(pair[1], &cmd, 1) == 1);
        _exit(0);
    }
    close(pipe[0]);
    int fd = exchange(pipe[1], -1);
    assert(fd >= 0);
    int guard = validate_peer(fd, 'G', &uid);
    assert(guard >= 0 && uid == owner && (fcntl(guard, F_GETFD) & FD_CLOEXEC));
    denied(fd, 'D'); denied(fd, 'X');
    remote = 1; denied(fd, 'G'); remote = -EIO; denied(fd, 'G'); remote = 0;
    active = 0; denied(fd, 'G'); active = -EIO; denied(fd, 'G'); active = 1;
    vt = 8; denied(fd, 'G'); vt = 1;
    seat = "seat1"; denied(fd, 'G'); seat = "seat0";
    kind = "tty"; denied(fd, 'G'); kind = "x11";
    owner++; denied(fd, 'G'); owner--;
    service = NULL; denied(fd, 'G');
    service = "erm-phone-user"; denied(fd, 'G');
    greeter.pw_uid++; denied(fd, 'G'); denied(fd, 'D');
    class = "user";
    broker = owner; denied(fd, 'D'); broker++;
    service = "sshd"; denied(fd, 'D'); service = "erm-phone-user";
    int user = validate_peer(fd, 'D', &uid);
    assert(user >= 0 && uid == owner);
    assert(write(fd, ".", 1) == 1);
    int status;
    assert(waitpid(client, &status, 0) == client && WIFEXITED(status) && !WEXITSTATUS(status));
    assert(!alive(guard) && !alive(user));
    denied(fd, 'D');
    puts("ok - seat, service, class, UID, VT, remote and active checks, live and dead pidfds");
}
EOF
cc -std=c11 -Wall -Wextra -Werror -I. -I"$seat" peer-test.c -o peer-test
./peer-test
