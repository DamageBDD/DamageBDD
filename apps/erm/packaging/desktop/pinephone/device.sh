#!/usr/bin/env bash
# Verify on any Linux build host. Installation is an explicit on-device action.
set -euo pipefail
umask 077
export LC_ALL=C
die() { printf 'ERM PinePhone: %s\n' "$*" >&2; exit 1; }
[[ $# == 3 && ( $1 == verify || $1 == install ) && -f $2 && $3 =~ ^[0-9a-f]{64}$ ]] ||
    die 'Usage: bash device.sh verify|install PACKAGE TRUSTED_SHA256'
if [[ $1 == install ]]; then
    export PATH=/usr/bin:/bin
    [[ $EUID == 0 && $(uname -sm) == 'Linux aarch64' ]] ||
        die 'Install as root on an ARM64 PinePhone.'
    grep -zExq 'pine64,pinephone(-pro|-[0-9.]+)?' /proc/device-tree/compatible ||
        die 'Unrecognized PinePhone device tree.'
    work=$(mktemp -d /var/tmp/erm-phone.XXXXXXXX)
else
    work=$(mktemp -d)
    work=$(realpath -- "$work")
fi
trap 'rm -rf -- "$work"' EXIT

# Keep verification and pacman on the same private copy.
pkg=$work/erm-pinephone-dm.pkg.tar.zst
cp --reflink=auto -- "$2" "$pkg"
cd "$work"
printf '%s  %s\n' "$3" "${pkg##*/}" | sha256sum --check --quiet -
tar --zstd -xOf "$pkg" .PKGINFO > info
field() { sed -n "s/^$1 = //p" info; }
version=$(field pkgver)
[[ $(field pkgname) == erm-pinephone-dm && $(field arch) == aarch64 &&
   $version =~ ^[a-zA-Z0-9][a-zA-Z0-9._+:-]*$ ]] || die 'Unexpected DM package metadata.'
tar --zstd -tf "$pkg" > files
root=opt/erm-user
for path in .INSTALL usr/bin/erm-dm etc/greetd/erm.toml "$root/bin/phone-autostart" \
    usr/lib/systemd/user/erm-pinephone.service; do
    grep -Fxq "$path" files || die "Missing DM package member $path."
done
app=$(sed -nE 's@^(opt/erm-user/lib/erm-[^/]+)/ebin/erm_virtual_keyboard\.beam$@\1@p' files)
beam=$(grep -E '^opt/erm-user/erts-[0-9.]+/bin/beam\.smp$' files || :)
[[ -n $app && -n $beam && $app != *$'\n'* && $beam != *$'\n'* ]] ||
    die 'Expected one ERM application and one ERTS runtime.'
native=("$beam" "$app/priv/bin/gtknode4" "$app/priv/erm_phone_keys" "$app/priv/erm_greetd_auth")
tar --zstd --no-same-owner -xf "$pkg" "${native[@]}"
for file in "${native[@]}"; do
    [[ -f $file && ! -L $file && -x $file ]] || die "Invalid executable $file."
    # ELF64, little endian, current version, EM_AARCH64.
    header=$(od -An -tx1 -N20 "$file" | tr -d '[:space:]')
    [[ ${header:0:14} == 7f454c46020101 && ${header:36:4} == b700 ]] ||
        die "Expected ARM64 ELF in $file."
done
printf 'Verified erm-pinephone-dm %s (aarch64) %s\n' "$version" "$3"
[[ $1 == install ]] || exit 0
pacman -U "$pkg"
[[ $(pacman -Q erm-pinephone-dm) == "erm-pinephone-dm $version" ]] ||
    die 'Installed version mismatch.'
/usr/bin/erm-dm check
/usr/bin/erm-dm status
