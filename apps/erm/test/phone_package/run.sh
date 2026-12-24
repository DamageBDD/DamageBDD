#!/usr/bin/env bash
# Minimal Arch package fixtures. The ELF headers are data and never executed.
set -euo pipefail
kit=$(cd "$(dirname "$0")/../../packaging/desktop/pinephone" && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
app=opt/erm-user/lib/erm-1
mkdir -p usr/{bin,lib/systemd/user} etc/greetd opt/erm-user/{bin,erts-1/bin} "$app"/{ebin,priv/bin}
touch .INSTALL usr/bin/erm-dm etc/greetd/erm.toml opt/erm-user/bin/phone-autostart \
    usr/lib/systemd/user/erm-pinephone.service "$app/ebin/erm_virtual_keyboard.beam"
printf '%s\n' 'pkgname = erm-pinephone-dm' 'pkgver = 1.0-1' 'arch = aarch64' > .PKGINFO
for file in opt/erm-user/erts-1/bin/beam.smp "$app/priv/bin/gtknode4" \
    "$app/priv/erm_phone_keys" "$app/priv/erm_greetd_auth"; do
    printf '\177ELF\002\001\001\0\0\0\0\0\0\0\0\0\003\0\267\0' > "$file"
    chmod 755 "$file"
done
pack() {
    tar --zstd -cf phone.pkg.tar.zst .PKGINFO .INSTALL usr etc opt
    digest=$(sha256sum phone.pkg.tar.zst | cut -d' ' -f1)
}
verify() { bash "$kit/device.sh" verify phone.pkg.tar.zst "$digest"; }
reject() {
    if verify > result 2>&1; then echo "Accepted $1" >&2; exit 1; fi
    grep -Fq "$1" result || { cat result >&2; exit 1; }
}
pack
verify
echo changed >> phone.pkg.tar.zst
reject FAILED
sed -i s/aarch64/x86_64/ .PKGINFO
pack
reject 'Unexpected DM package metadata'
sed -i s/x86_64/aarch64/ .PKGINFO
printf '\076' | dd of="$app/priv/bin/gtknode4" bs=1 seek=18 conv=notrunc status=none
pack
reject 'Expected ARM64 ELF'
rm .INSTALL
tar --zstd -cf phone.pkg.tar.zst .PKGINFO usr etc opt
digest=$(sha256sum phone.pkg.tar.zst | cut -d' ' -f1)
reject 'Missing DM package member .INSTALL'
