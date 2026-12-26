#!/usr/bin/env bash
# Package the already staged, host-ABI filesystem without rebuilding either VM.
set -euo pipefail
umask 022
die() { echo "pack.sh: $*" >&2; exit 1; }
[[ $# == 3 && -n $1 && -n $2 ]] || die 'usage: pack.sh ROOTFS OUTPUT_DIR VERSION'
root=$(realpath -e -- "$1")
[[ $root != / && -x $root/opt/damage/bin/unified-setup && -d $root/opt/erm-user ]] ||
    die 'incomplete unified payload'
[[ ! -e $root/DEBIAN && ! -L $root/DEBIAN && ! -e $root/etc/damage && ! -L $root/etc/damage ]] ||
    die 'payload must not contain package control data or operator configuration'
version=${3#v}
[[ $version =~ ^[0-9][a-zA-Z0-9.+_-]*$ ]] || die 'invalid package version'
version=${version//[-_]/.}
arch=$(uname -m)
name=damagebdd-unified
format=${DAMAGE_PACKAGE_FORMAT:-}
if [[ -z $format ]]; then
    if [[ -e /etc/arch-release || -e /etc/manjaro-release ]] || { command -v makepkg >/dev/null && ! command -v dpkg-deb >/dev/null; }; then
        format=arch
    else
        format=deb
    fi
fi
out=$(realpath -m -- "$2")
[[ $out != "$root" && $out != "$root/"* ]] || die 'output directory must be outside ROOTFS'
mkdir -p -- "$out"
tmp=$(mktemp -d "$out/.pack.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
configs=()
for path in etc/erm/{greeter,session-host}.config etc/greetd/erm.toml etc/xdg/autostart/erm-autostart.desktop; do
    if [[ -f $root/$path && ! -L $root/$path ]]; then configs+=("$path"); fi
done

case $format in
deb)
    command -v dpkg-deb >/dev/null || die 'dpkg-deb required'
    file="$name-$arch.deb"
    image="$tmp/image"
    mkdir "$image"
    cp -a --reflink=auto -- "$root/." "$image/"
    chmod 0755 "$image"
    mkdir -m 0755 "$image/DEBIAN"
    cat > "$image/DEBIAN/control" <<EOF
Package: $name
Version: $version-1
Architecture: $(dpkg --print-architecture)
Maintainer: Steven Joseph <steven@damagebdd.com>
Section: utils
Priority: optional
Homepage: https://damagebdd.com/
Conflicts: damage, erm-user, damage-pinephone-node, erm-pinephone-dm
Depends: bash, coreutils, util-linux, systemd, passwd, openssh-client, ca-certificates, erlang-base, libc6, libstdc++6, openssl, libssl3 | libssl3t64, libgmp10, libsodium23, libtinfo6, zlib1g, libzstd1, libsqlite3-0, python3, tmux, x11-utils, libgtk-4-1, libshumate-1.0-1, libxcb-screensaver0, libxcb-dpms0, libglib2.0-0t64 | libglib2.0-0, bluez, polkitd, lxqt-policykit
Suggests: tor, git, xterm, mpv, python3-gi, gir1.2-gtk-4.0, libpam-systemd, dbus-user-session, xserver-xorg-core, xserver-xorg-input-libinput, xauth, x11-xserver-utils, x11-xkb-utils, xinput, herbstluftwm, greetd
Description: DamageBDD system node with ECAI Desktop and Robotics Lab
 Runs the verification and intelligence services under the damage account.
 ECAI Desktop runs Robotics Lab in the signed-in user's session.
EOF
    if (( ${#configs[@]} )); then
        printf '/%s\n' "${configs[@]}" > "$image/DEBIAN/conffiles"
    fi
    cat > "$image/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -eu
if [ "$1" = configure ]; then
    exec /opt/damage/bin/unified-setup
fi
EOF
    chmod 0755 "$image/DEBIAN/postinst"
    dpkg-deb --root-owner-group --build "$image" "$tmp/$file"
    ;;
arch)
    command -v makepkg >/dev/null || die 'makepkg required'
    (( EUID != 0 )) || die 'run makepkg as an unprivileged build user'
    file="$name-$arch.pkg.tar.zst"
    ln -s -- "$root" "$tmp/payload"
    cd "$tmp"
    cat > unified.install <<'EOF'
post_install() { /opt/damage/bin/unified-setup; }
post_upgrade() { /opt/damage/bin/unified-setup; }
EOF
    {
        printf 'pkgname=%q\npkgver=%q\narch=(%q)\n' "$name" "$version" "$arch"
        printf 'backup=(%s)\n' "${configs[*]}"
        cat <<'EOF'
pkgrel=1
pkgdesc='DamageBDD system node with ECAI Desktop and Robotics Lab'
url='https://damagebdd.com/'
license=('Apache-2.0')
conflicts=('damage' 'erm-user' 'damage-pinephone-node' 'erm-pinephone-dm')
depends=('bash' 'coreutils' 'util-linux' 'systemd' 'shadow' 'openssh' 'ca-certificates'
         'erlang-core' 'glibc' 'gcc-libs' 'openssl' 'gmp' 'libsodium' 'ncurses' 'zlib' 'zstd' 'sqlite'
         'tmux' 'python' 'xorg-xdpyinfo' 'gtk4' 'libshumate' 'libx11' 'libxcb'
         'glib2' 'bluez' 'polkit' 'polkit-gnome')
optdepends=('kubo: IPFS' 'tor: onion services' 'git: Workbench'
            'xterm: terminal' 'mpv: playback' 'python-gobject: desktop'
            'dbus: desktop'
            'xorg-server' 'xf86-input-libinput' 'xorg-xauth'
            'xorg-xrandr' 'xorg-xinput' 'xorg-setxkbmap'
            'herbstluftwm: ECAI Desktop' 'greetd: optional login manager')
install=unified.install
options=('!strip' '!debug')
PKGEXT=.pkg.tar.zst
package() {
    cp -a -- "$startdir/payload/." "$pkgdir/"
    chmod 0755 "$pkgdir"
    chown -hR 0:0 "$pkgdir"
}
EOF
    } > PKGBUILD
    PKGDEST="$tmp" makepkg --nodeps --noconfirm --nosign
    mv -- "$name-$version-1-$arch.pkg.tar.zst" "$file"
    ;;
*) die 'DAMAGE_PACKAGE_FORMAT must be arch or deb' ;;
esac
mv -fT -- "$tmp/$file" "$out/$file"
printf '%s\n' "$out/$file"
