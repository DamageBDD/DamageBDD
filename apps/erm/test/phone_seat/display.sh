#!/usr/bin/env bash
# A private socketpair exercises real credential, packet and truncation
# semantics without a live phone broker, X server, PAM or root access.
set -euo pipefail
(( EUID )) || { echo 'Run the display test as an ordinary user.' >&2; exit 77; }
umask 077
src=$(cd "$(dirname "$0")/../../packaging/desktop/pinephone/seat" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
cat > broker.c <<'C'
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int server, attempts;
static int mode(const char *name) { return !strcmp(getenv("CASE"), name); }
struct passwd *__wrap_getpwnam(const char *name)
{
    static struct passwd seat;
    assert(!strcmp(name,"erm-seat"));
    seat.pw_uid = mode("root") ? 0 : getuid()+1;
    return &seat;
}
int __wrap_socket(int domain, int type, int protocol)
{
    int pair[2];
    assert(domain == AF_UNIX && type == (SOCK_SEQPACKET|SOCK_NONBLOCK|SOCK_CLOEXEC));
    assert(!socketpair(domain, type, protocol, pair));
    server = pair[1];
    return pair[0];
}
int __wrap_connect(int fd, const struct sockaddr *addr, socklen_t size)
{
    assert(fd >= 0 && size == sizeof(struct sockaddr_un) && addr->sa_family == AF_UNIX);
    assert(!strcmp(((const struct sockaddr_un *)addr)->sun_path,"/run/erm-phone-seat/control"));
    ++attempts;
    if (mode("retry") && attempts < 3) {
        close(server);
        errno = attempts == 1 ? ENOENT : ECONNREFUSED;
        return -1;
    }
    assert(attempts == (mode("retry") ? 3 : 1));
    return 0;
}
int __real_getsockopt(int, int, int, void *, socklen_t *);
int __wrap_getsockopt(int fd, int level, int option, void *data, socklen_t *size)
{
    assert(level == SOL_SOCKET && option == SO_PEERCRED);
    assert(!__real_getsockopt(fd, level, option, data, size));
    struct ucred *peer = data;
    assert(*size == sizeof *peer && peer->pid == getpid() && peer->uid == getuid());
    if (!mode("foreign")) peer->uid++; /* Simulate the distinct seat UID. */
    return 0;
}
ssize_t __real_send(int, const void *, size_t, int);
ssize_t __wrap_send(int fd, const void *data, size_t size, int flags)
{
    assert(size == 1 && !mode("foreign") && !mode("root"));
    assert(__real_send(fd, data, size, flags) == 1);
    char role;
    assert(recv(server, &role, 1, MSG_TRUNC) == 1 && role == *getenv("ROLE"));
    FILE *log = fopen("client.pid","wx");
    assert(log);
    fprintf(log, "%d\n",getpid());
    assert(!fclose(log));
    if (!mode("reject")) {
        unsigned char test[17];
        for (unsigned i=0; i<sizeof test; i++) test[i] = i;
        size_t n = mode("short") ? 15 : mode("long") ? 17 : 16;
        assert(__real_send(server,test,n,0) == (ssize_t)n);
    }
    close(server);
    return 1;
}
C
"${CC:-cc}" -O2 -std=c11 -Wall -Wextra -Werror "$src/display.c" broker.c -o display \
    -Wl,--wrap=socket,--wrap=connect,--wrap=getsockopt,--wrap=getpwnam,--wrap=send
cat > host <<'HOST'
#!/bin/bash
set -euo pipefail
[[ $# == 1 && $1 == 'literal argument' && $$ == "$(cat client.pid)" ]]
[[ $DISPLAY == :0 && $XAUTHORITY == "$HOME/Xauthority" && $ERM_PHONE_SHARED_X == 1 ]]
[[ ! -v XAUTHLOCALHOSTNAME && $(stat -c %a "$XAUTHORITY") == 600 ]]
[[ $(xauth -f "$XAUTHORITY" list :0) == *'MIT-MAGIC-COOKIE-1  000102030405060708090a0b0c0d0e0f' ]]
[[ $(xauth -f "$XAUTHORITY" nlist | wc -l) == 1 ]]
if flock -n "$XDG_RUNTIME_DIR/erm-dm" true; then exit 99; fi
if [[ $CASE == hold ]]; then
    trap 'exit 31' TERM
    touch ready
    while :; do sleep 0.05; done
fi
exit 37
HOST
chmod 700 host
export XDG_RUNTIME_DIR=$PWD ERM_PHONE_SHARED_X=1 XAUTHLOCALHOSTNAME=stale
mkdir -p erm-dm/{greeter,session}.abcdefgh
attempt() {
    local expected=$1 rc=0
    shift
    rm -f client.pid
    "$@" > output 2>&1 || rc=$?
    [[ $rc == "$expected" ]] || { echo "unexpected status $rc for $CASE" >&2; exit 1; }
    ! grep -q '000102030405060708090a0b0c0d0e0f' output
}
export ROLE=G CASE=retry HOME=$PWD/erm-dm/greeter.abcdefgh
attempt 37 ./display greeter -- "$PWD/host" 'literal argument'
[[ ! -e $HOME/Xauthority && ! -s output ]]
export ROLE=D HOME=$PWD/erm-dm/session.abcdefgh
cmd=(./display session -- "$PWD/host" 'literal argument')
for CASE in root foreign reject short long; do
    attempt 125 "${cmd[@]}"
    [[ ! -e $HOME/Xauthority ]]
done
CASE=valid
attempt 125 ./display session -- /missing-erm-test-program
[[ ! -e $HOME/Xauthority ]]
attempt 64 ./display session -- relative
attempt 125 ./display greeter -- "$PWD/host"
chmod 755 erm-dm
attempt 125 "${cmd[@]}"
chmod 700 erm-dm
echo keep > sentinel
ln -s "$PWD/sentinel" "$HOME/Xauthority"
attempt 125 "${cmd[@]}"
[[ -L $HOME/Xauthority && $(cat sentinel) == keep ]]
rm "$HOME/Xauthority"
mv "$HOME" private
ln -s "$PWD/private" "$HOME"
attempt 125 "${cmd[@]}"
rm "$HOME"
mv private "$HOME"
rm -f client.pid
CASE=hold
"${cmd[@]}" > output 2>&1 &
parent=$!
trap 'kill -TERM "$parent" 2>/dev/null || :; rm -rf -- "$tmp"' EXIT
for ((i=0; i<150; i++)); do [[ ! -f ready ]] || break; sleep .02; done
[[ -f ready ]]
child=$(cat client.pid)
kill -TERM "$parent"
rc=0
wait "$parent" || rc=$?
trap 'rm -rf -- "$tmp"' EXIT
[[ $rc == 31 && ! -e /proc/$child && ! -e $HOME/Xauthority ]]
flock -n erm-dm true
echo 'ok - seat display peer, renewal, binary Xauthority, PID continuity, lock and cleanup'
