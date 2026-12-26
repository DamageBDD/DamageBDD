#!/bin/sh
# Both the standalone ERM release and the unified DamageBDD package stage
# exactly one ECAI Desktop. Only the user release gets the Bluetooth port.
set -eu
[ "$#" -eq 1 ] || { echo 'usage: stage-desktop.sh USER_RELEASE' >&2; exit 64; }
script=$(readlink -f -- "$0")
root=$(CDPATH= cd -- "$(dirname -- "$script")/../../../.." && pwd -P)
release=$1
escript "$root/apps/erm/packaging/userspace/verify-release.escript" "$release"
escript "$root/apps/erm/packaging/desktop/stage-release.escript" "$release" "$root"
# Compile into this release after the stager validates paths and symlinks.
# Never reuse an Apitor port from a developer's priv tree.
set -- "$release"/lib/erm-*/ebin/erm.app
[ "$#" -eq 1 ] && [ -f "$1" ] || { echo 'Expected one staged ERM application.' >&2; exit 66; }
bindir="${1%/ebin/erm.app}/priv/bin"
APITOR_BINDIR="$bindir" make -C "$root/apps/erm/c_src/apitor" all
for asset in "$bindir/erm_apitor" "$release/share/erm-desktop/erm-robotics.desktop" \
        "$release/share/erm-desktop/org.damagebdd.erm.apitor.policy"; do
    [ -f "$asset" ] && [ -s "$asset" ] && [ ! -L "$asset" ] ||
        { printf 'Incomplete ECAI Robotics Lab payload: %s\n' "$asset" >&2; exit 66; }
done
[ -x "$bindir/erm_apitor" ] || { echo 'ECAI Robotics Lab helper is not executable.' >&2; exit 66; }
