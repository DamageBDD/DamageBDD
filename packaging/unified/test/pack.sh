#!/usr/bin/env bash
# Exercise each available native exporter without installing the package.
set -euo pipefail
umask 022
tested=0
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
# Include the real launcher, policy and production helper in both images.
app=${pack%/*}/../../apps/erm
share=opt/erm-user/share/erm-desktop
lib=opt/erm-user/lib/erm-1/priv/bin
entry=usr/share/applications/erm-robotics.desktop
policy=usr/share/polkit-1/actions/org.damagebdd.erm.apitor.policy
mkdir -p "$root/$share" "$root/${entry%/*}"
install -Dm644 "$app/packaging/desktop/${policy##*/}" "$root/$policy"
# Mirror production even when the source checkout has a private umask.
install -m644 "$root/$policy" "$app/priv/applications/${entry##*/}" "$root/$share/"
ln -sr "$root/$share/${entry##*/}" "$root/$entry"
APITOR_BINDIR="$root/$lib" make -C "$app/c_src/apitor" all
check_lab() {
    [[ -x $1/$lib/erm_apitor && -L $1/$entry && ! -L $1/$policy ]]
    for path in "$1/$share/${entry##*/}" "$1/$share/${policy##*/}" "$1/$policy"; do
        [[ -f $path && ! -L $path && $(stat -c %a "$path") == 644 ]]
    done
    cmp "$root/$lib/erm_apitor" "$1/$lib/erm_apitor"
    cmp "$root/$entry" "$1/$entry"
    cmp "$root/$policy" "$1/$policy"
}

if command -v dpkg-deb >/dev/null; then
    export DAMAGE_PACKAGE_FORMAT=deb
    "$pack" "$root" "$out" 123.gdeadbeef
    file="$out/damagebdd-unified-$(uname -m).deb"
    [[ $(dpkg-deb -f "$file" Package) == damagebdd-unified ]]
    [[ $(dpkg-deb -f "$file" Version) == 123.gdeadbeef-1 ]]
    [[ $(dpkg-deb -f "$file" Architecture) == "$(dpkg --print-architecture)" ]]
    deps=$(dpkg-deb -f "$file" Depends)
    [[ $deps == *systemd* && $deps == *libsodium* && $deps == *libgtk-4-1* && $deps != *greetd* ]]
    [[ $(dpkg-deb -f "$file" Suggests) == *greetd* ]]
    [[ $(dpkg-deb -f "$file" Description) == *"ECAI Desktop and Robotics Lab"* ]]
    for dep in bluez polkitd lxqt-policykit; do
        [[ ", $deps, " == *", $dep, "* ]]
    done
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
    check_lab "$tmp/unpacked"
    # Reject embedded operator settings and preserve the previous package.
    mkdir "$root/etc/damage"
    if "$pack" "$root" "$out" 124.gdeadbeef 2>/dev/null; then exit 1; fi
    [[ $(dpkg-deb -f "$file" Version) == 123.gdeadbeef-1 ]]
    rmdir "$root/etc/damage"
    echo 'Verified unified Debian package, dependencies, Robotics Lab and setup hook.'
    tested=1
fi

if command -v makepkg >/dev/null && (( EUID != 0 )); then
    DAMAGE_PACKAGE_FORMAT=arch "$pack" "$root" "$out" 123.gdeadbeef
    file="$out/damagebdd-unified-$(uname -m).pkg.tar.zst"
    mkdir "$tmp/arch"
    bsdtar -xf "$file" -C "$tmp/arch"
    meta=$tmp/arch/.PKGINFO
    grep -Fxq 'pkgname = damagebdd-unified' "$meta"
    grep -Fxq 'pkgver = 123.gdeadbeef-1' "$meta"
    grep -Fq 'ECAI Desktop and Robotics Lab' "$meta"
    for dep in glib2 bluez polkit polkit-gnome; do
        grep -Fxq "depend = $dep" "$meta"
    done
    check_lab "$tmp/arch"
    echo 'Verified unified Arch package, dependencies and Robotics Lab.'
    tested=1
fi
(( tested )) || { echo 'Use dpkg-deb or run makepkg as a normal user.' >&2; exit 77; }
