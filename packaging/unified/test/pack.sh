#!/usr/bin/env bash
# Exercise the actual Debian exporter without installing the package.
set -euo pipefail
command -v dpkg-deb >/dev/null || { echo 'dpkg-deb required' >&2; exit 77; }
pack=$(cd "$(dirname "$0")/.." && pwd -P)/pack.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
root="$tmp/root fs"
out="$tmp/packages"
mkdir -p "$root"/{opt/{damage,erm-user}/bin,usr/bin,usr/lib/systemd/{system,user}}
printf '#!/bin/sh\nexit 99\n' > "$root/opt/damage/bin/unified-setup"
chmod 755 "$root/opt/damage/bin/unified-setup"
touch "$root/opt/erm-user/bin/erm" "$root/usr/lib/systemd/system/damage.service" \
      "$root/usr/lib/systemd/user/erm-user.service"
ln -s /opt/erm-user/bin/erm "$root/usr/bin/erm"
for f in /etc/erm/{greeter,session-host}.config /etc/greetd/erm.toml /etc/xdg/autostart/erm-autostart.desktop; do
    mkdir -p "$root${f%/*}"
    printf 'fixture\n' > "$root$f"
    echo "$f" >> "$tmp/expected"
done
export DAMAGE_PACKAGE_FORMAT=deb
"$pack" "$root" "$out" 123.gdeadbeef
file="$out/damagebdd-unified-$(uname -m).deb"
[[ $(dpkg-deb -f "$file" Package) == damagebdd-unified ]]
[[ $(dpkg-deb -f "$file" Version) == 123.gdeadbeef-1 ]]
[[ $(dpkg-deb -f "$file" Architecture) == "$(dpkg --print-architecture)" ]]
deps=$(dpkg-deb -f "$file" Depends)
[[ $deps == *systemd* && $deps == *libsodium* && $deps == *libgtk-4-1* && $deps != *greetd* ]]
[[ $(dpkg-deb -f "$file" Suggests) == *greetd* ]]
dpkg-deb -e "$file" "$tmp/control"
dpkg-deb -x "$file" "$tmp/unpacked"
cmp "$tmp/expected" "$tmp/control/conffiles"
[[ -x $tmp/control/postinst && ! -e $root/DEBIAN && ! -e $tmp/unpacked/etc/damage ]]
[[ $(readlink "$tmp/unpacked/usr/bin/erm") == /opt/erm-user/bin/erm ]]
[[ -x $tmp/unpacked/opt/damage/bin/unified-setup ]]
[[ -f $tmp/unpacked/usr/lib/systemd/system/damage.service ]]
[[ -f $tmp/unpacked/usr/lib/systemd/user/erm-user.service ]]
sh -n "$tmp/control/postinst"
grep -Fxq '    exec /opt/damage/bin/unified-setup' "$tmp/control/postinst"
grep -Fxq 'if [ "$1" = configure ]; then' "$tmp/control/postinst"
# Reject embedded operator settings and preserve the previous package.
mkdir "$root/etc/damage"
if "$pack" "$root" "$out" 124.gdeadbeef 2>/dev/null; then exit 1; fi
[[ $(dpkg-deb -f "$file" Version) == 123.gdeadbeef-1 ]]
echo 'Verified Debian package, launcher, service units, configuration and hook.'
