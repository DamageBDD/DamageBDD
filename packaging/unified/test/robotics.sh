#!/usr/bin/env bash
# Exercise the shared production build, offline installer and image checks.
# Relx and unrelated desktop services are represented by isolated fixtures.
set -euo pipefail
umask 022
top=$(cd "$(dirname "$0")/../../.." && pwd -P)
tmp=$(realpath "$(mktemp -d)")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
out="$tmp/two releases"
root="$tmp/offline"
kit=packaging/unified
erm=apps/erm
mkdir -p "$kit" "$root" commands "$erm"/{c_src,packaging/userspace} apps/damage/priv/pkg/postinst.d
cp "$top/$kit"/{stage.sh,check-image.py,erm-device,status.sh,session.conf,node.conf,damage-node,unified-setup,node-capacity,damage.config} "$kit/"
cp "$top/$erm/packaging/userspace/stage-desktop.sh" "$erm/packaging/userspace/"
cp -R "$top/$erm/c_src/apitor" "$erm/c_src/"
touch apps/damage/priv/pkg/{damage.service,postinst.d/11-host-key.sh}
mkdir "$erm/c_src/voice_notes"
printf 'all:\n\tcp /bin/true "$(TARGET)"\n' > "$erm/c_src/Makefile.phrase_lab"
cp "$erm/c_src/Makefile.phrase_lab" "$erm/c_src/voice_notes/Makefile"
# Use the existing install fixture as the output of the desktop escript.
python3 -IB - "$top" "$out" <<'PY'
from pathlib import Path
import shutil
import sys
top, out = map(Path, sys.argv[1:])
sys.path.insert(0, str(top / "apps/erm/test/packaging_install_isolated"))
from test_setup import SetupTests
s = SetupTests()
s.setUp()
try:
    user = out / "erm_user"
    shutil.copytree(s.release, user, symlinks=True)
finally:
    s.tearDown()
node = out / "damage"
(node / "bin").mkdir(parents=True)
(node / "releases").mkdir()
(node / "releases/start_erl.data").write_text("1.2.3 0.1.0")
for role in (user, node):
    runtime = role / "erts-1.2.3/bin"
    runtime.mkdir(parents=True, exist_ok=True)
    for name in ("beam.smp", "erlexec"):
        shutil.copy2("/bin/true", runtime / name)
    bindir = role / "lib/erm-0.1.0/priv/bin"
    bindir.mkdir(parents=True, exist_ok=True)
    shutil.copy2("/bin/true", bindir / "gtknode4")
    shutil.copy2("/bin/true", bindir / "erm_apitor")
PY
cat >commands/escript <<'SH'
#!/bin/sh
case "$1" in */verify.escript|*/verify-release.escript|*/stage-release.escript) exit 0 ;; *) exit 64 ;; esac
SH
cat >commands/systemctl <<'SH'
#!/bin/sh
set -eu
[ "$1" = --root ] && [ "$2" = "$EXPECTED_ROOT" ] || exit 73
d=$2/etc/systemd/user/graphical-session.target.wants
mkdir -p "$d"
ln -s /usr/lib/systemd/user/erm-user.service "$d/erm-user.service"
SH
chmod 755 commands/*
export PATH="$tmp/commands:$PATH" EXPECTED_ROOT="$root"
if PKG_CONFIG=false bash "$kit/stage.sh" "$out" "$root" >failed.log 2>&1; then
    echo 'Unified stage accepted a cached helper without a compiler preflight' >&2
    exit 1
fi
grep -Fq 'GLib/GIO development files' failed.log
[[ -z $(ls -A -- "$root") ]]
bash "$kit/stage.sh" "$out" "$root"
port=lib/erm-0.1.0/priv/bin/erm_apitor
[[ ! -e "$root/opt/damage/$port" && -x "$root/opt/erm-user/$port" ]]
cmp /bin/true "$out/damage/$port"
grep -aqF '/run/dbus/system_bus_socket' "$root/opt/erm-user/$port"
echo 'Unified ECAI Robotics Lab staged with the production helper in the desktop only.'
