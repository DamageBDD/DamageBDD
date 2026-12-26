#!/usr/bin/env bash
# Verify the outer archive from a trusted source before running this script.
set -euo pipefail
cd "$(dirname "$(realpath "$0")")"
case ${1:---check} in --check|--install) ;; *) echo 'Use --check or --install' >&2; exit 64 ;; esac
[[ $(uname -s) == Linux && -d /usr/lib/systemd ]] || { echo 'Linux with systemd required' >&2; exit 69; }
arch=$(uname -m)
case $arch in x86_64|aarch64) ;; *) echo "Unsupported CPU $arch" >&2; exit 69 ;; esac
if [[ -f /etc/arch-release || -f /etc/manjaro-release ]]; then
    pkg=damagebdd-unified-$arch.pkg.tar.zst
    cmd=(pacman -U)
elif [[ -f /etc/debian_version ]]; then
    pkg=damagebdd-unified-$arch.deb
    cmd=(apt-get install)
else
    echo 'No compatible native package manager' >&2; exit 69
fi
[[ -f $pkg && ! -L $pkg ]] || { echo "Bundle lacks $pkg" >&2; exit 66; }
sha256sum REVISION install.sh damagebdd-arch-migrate.py damagebdd-unified-* | cmp - SHA256SUMS || {
    echo 'Bundle integrity check failed' >&2; exit 65;
}
printf 'Revision %s, selected %s\n' "$(cat REVISION)" "$pkg"
# The old FPM post-install hook created aliases and units outside its file list.
# Check those before pacman starts the transaction, while the old templates exist.
if [[ $pkg == *.pkg.tar.zst ]] && /usr/bin/pacman -Qq erm-user >/dev/null 2>&1; then
    exec /usr/bin/python3 -I ./damagebdd-arch-migrate.py "${1:---check}" "./$pkg"
fi
if [[ ${1:-} == --install ]]; then
    (( EUID == 0 )) || { echo 'Run --install as root' >&2; exit 77; }
    exec "${cmd[@]}" "./$pkg"
fi
