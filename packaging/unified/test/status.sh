#!/usr/bin/env bash
# Emulate the two systemd managers. Check real desktop process ownership and Unix socket modes.
set -euo pipefail
kit=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export XDG_RUNTIME_DIR=$tmp DESKTOP_PID=$$ DESKTOP_UID=$(id -u)
mkdir -m700 "$tmp/erm-user"
cat > "$tmp/id" <<'SH'
#!/bin/sh
case "$*" in
    '-u damage') echo "$((DESKTOP_UID + 10000))" ;;
    '-u') echo "$DESKTOP_UID" ;;
    *) exit 1 ;;
esac
SH
cat > "$tmp/systemctl" <<'SH'
#!/bin/sh
case "$*" in
    'is-active --quiet damage.service'|'--user is-active --quiet erm-user.service') exit 0 ;;
    'show -p MainPID --value damage.service') echo "${NODE_PID:-99999999}" ;;
    '--user show -p MainPID --value erm-user.service') echo "$DESKTOP_PID" ;;
    *) exit 1 ;;
esac
SH
cat > "$tmp/stat" <<'SH'
#!/bin/sh
# Simulate only the privileged service PID. Run the suite without root.
if [ "$*" = "-c %u /proc/99999999" ]; then echo "$((DESKTOP_UID + 10000))"; else exec /usr/bin/stat "$@"; fi
SH
chmod +x "$tmp"/{id,systemctl,stat}
export PATH="$tmp:$PATH"
unset NODE_PID
"$kit/status.sh" --node-only
if NODE_PID=$$ "$kit/status.sh" --node-only 2>/dev/null; then exit 1; fi
if "$kit/status.sh" >/dev/null 2>&1; then exit 1; fi
python3 - "$tmp/erm-user/cli.sock" <<'PY'
import os, stat, sys
os.mknod(sys.argv[1], stat.S_IFSOCK | 0o600)
os.chmod(sys.argv[1], 0o600)
PY
"$kit/status.sh"
chmod 666 "$tmp/erm-user/cli.sock"
if "$kit/status.sh" >/dev/null 2>&1; then exit 1; fi
echo 'Process ownership and private CLI socket checks passed.'
