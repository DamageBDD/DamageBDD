#!/usr/bin/env bash
# Read-only on a live machine. Run as the signed-in user, never via sudo.
set -euo pipefail
owner() {
    local uid=$1 unit=$2 pid
    shift 2
    systemctl "$@" is-active --quiet "$unit" || { echo "$unit inactive" >&2; return 1; }
    pid=$(systemctl "$@" show -p MainPID --value "$unit")
    [[ $pid =~ ^[1-9][0-9]*$ && $(stat -c %u "/proc/$pid") == "$uid" ]] ||
        { echo "$unit has no visible main process owned by UID $uid" >&2; return 1; }
    printf '%s running as UID %s, PID %s\n' "$unit" "$uid" "$pid"
}
owner "$(id -u damage)" damage.service
if [[ ${1:-} == --node-only ]]; then exit 0; fi
uid=$(id -u)
[[ $uid != 0 && $uid != "$(id -u damage)" ]] || { echo 'Use the graphical account' >&2; exit 77; }
owner "$uid" erm-user.service --user
dir=${XDG_RUNTIME_DIR:?Missing graphical runtime}/erm-user
[[ ! -L $dir && $(stat -c %u:%a "$dir") == "$uid:700" &&
   ! -L $dir/cli.sock && -S $dir/cli.sock && $(stat -c %u:%a "$dir/cli.sock") == "$uid:600" ]] ||
   { echo 'Missing or unsafe ERM CLI socket' >&2; exit 1; }
echo 'ERM command socket ownership and permissions verified.'
