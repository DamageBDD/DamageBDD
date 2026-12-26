#!/usr/bin/env bash
# Two simulated logins under one test UID. Use the real user launcher and
# file locks, replacing only the PTY and VM in a temporary release.
set -euo pipefail
top=$(cd "$(dirname "$0")/../../.." && pwd -P)
tmp=$(realpath "$(mktemp -d)")
pids=()
cleanup() {
    for pid in "${pids[@]}"; do
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    done
    rm -rf "$tmp"
}
trap cleanup EXIT
umask 077
cd "$tmp"
mkdir -p bin releases/1 erts-1/bin
cp "$top/apps/erm/packaging/userspace/erm-user" "$top/packaging/unified/erm-device" bin/
printf '1 1' > releases/start_erl.data
touch releases/1/start.boot erts-1/bin/to_erl
cat > erts-1/bin/run_erl <<'SH'
#!/bin/sh
set -eu
test "$1" = "$XDG_RUNTIME_DIR/erm-user/console/erlang.pipe"
test "$2" = "$XDG_STATE_HOME/erm/console"
exec sh -c "$3"
SH
cat > erts-1/bin/erlexec <<'SH'
#!/bin/sh
set -eu
test "$1" = -boot
test "$2" = "$ROOTDIR/releases/1/start"
test "$ERM_USER_SERVICE" = 1
test "$ERM_UNIFIED_SESSION" = 1
test "$ERM_VIRTUAL_KEYBOARD" = 1
test "$HOME" = "$ERM_USER_COOKIE_HOME"
test "$ERM_USER_DESKTOP_HOME" = "${XDG_RUNTIME_DIR%/*}/home"
test -z "${ERL_FLAGS:-}${ERL_LIBS:-}"
printf '%s\n' "$HOME" > "$XDG_RUNTIME_DIR/ready.tmp"
mv "$XDG_RUNTIME_DIR/ready.tmp" "$XDG_RUNTIME_DIR/ready"
exec sleep 15
SH
chmod 755 erts-1/bin/*
launch() {
    exec env -i PATH=/usr/bin:/bin HOME="$1/home" \
        XDG_RUNTIME_DIR="$1/run" XDG_STATE_HOME="$1/state" \
        ERM_DEVICE_PROFILE=touch ERL_FLAGS=-sname ERL_LIBS=/ignored "$tmp/bin/erm-user" foreground
}
for login in "$tmp/alice" "$tmp/bob"; do
    mkdir -p "$login"/{run,state,home}
    launch "$login" &
    pids+=("$!")
    for ((n=0; n<100; n++)); do
        [[ -f "$login/run/ready" ]] && break
        sleep 0.03
    done
    cookie=$(cat "$login/run/ready")
    [[ $cookie == "$login/run/erm-user/cookie-home."* && $(stat -c %a "$cookie") == 700 ]]
    [[ $(stat -c %a "$login/state/erm/console") == 700 ]]
done
[[ $(cat alice/run/ready) != "$(cat bob/run/ready)" ]]
status=0
(launch "$tmp/alice") 2>duplicate.log || status=$?
[[ $status == 75 ]]
grep -q 'already owns this console' duplicate.log
kill -0 "${pids[@]}"
echo 'Isolated ERM runtime directories, cookie homes and duplicate exclusion passed.'
