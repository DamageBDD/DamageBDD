#!/usr/bin/env bash
# Run the real deploy helper in a disposable home with no real SSH or sudo.
set -euo pipefail
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
w=$(mktemp -d /tmp/phone-deploy-test.XXXXXXXX)
trap 'rm -rf -- "$w"' EXIT
export HOME="$w/home" TMPDIR="$w" TRACE="$w/actions" LC_ALL=C
unset PHONE EXPECTED SELECTED FAULT ARCH
mkdir -p "$HOME" "$w/bin" "$w/repo/packaging/pinephone"
cd "$w/repo"
cp "$kit"/{deploy,manifest}.sh packaging/pinephone/
mkdir -p apps/erm/packaging/desktop/pinephone
cat > apps/erm/packaging/desktop/pinephone/erm-phone-boot <<'BOOT'
#!/bin/bash
echo "helper $1" >> "$TRACE"
[[ ${FAULT:-} != "boot-$1" ]]
BOOT
archive=damage-pinephone-aarch64.tar
fixture() (
    mkdir -p "$1"
    cd "$1"
    sha=$(printf "$2%.0s" {1..40})
    for pkg in damage-pinephone-node erm-pinephone-dm; do
        printf 'pkgname = %s\npkgver = 1.0.0.g%s-1\narch = aarch64\n' "$pkg" "${sha:0:12}" > .PKGINFO
        tar --zstd -cf "$pkg.pkg.tar.zst" .PKGINFO
    done
    echo session > erm-phone-aarch64.run
    echo guide > PINEPHONE.md
    bash "$kit/manifest.sh" . "$sha" 1.0.0 >/dev/null
    tar -cf "$archive" *.pkg.tar.zst erm-phone-aarch64.run PINEPHONE.md pinephone.json SHA256SUMS.pinephone
    sha256sum "$archive" > phone-tar.sha256
)
old=_build/pinephone-local/phone.older
new=_build/pinephone-local/release.newer
fixture "$old" a
fixture "$new" b
touch -d yesterday "$old/$archive"

cat > "$w/bin/mock" <<'MOCK'
#!/bin/bash
set -euo pipefail
cmd=${0##*/}
echo "$cmd $*" >> "$TRACE"
case $cmd in
    ssh)
        [[ " $* " != *' -O exit '* ]] || exit 0
        cd "$HOME"
        exec bash -c "${!#}" ;;
    scp)
        [[ ${FAULT:-} != scp ]] || exit 1
        dest=${!#}
        dest=${dest#*:}
        [[ $dest =~ ^\.damage-pinephone\.[a-zA-Z0-9]+/?$ ]]
        for f in "$@"; do
            if [[ -f $f ]]; then cp -- "$f" "$HOME/$dest"; fi
        done
        if [[ ${FAULT:-} == transfer ]]; then
            echo bad >> "$HOME/$dest/damage-pinephone-aarch64.tar"
        elif [[ ${FAULT:-} == helper-transfer ]]; then
            echo bad >> "$HOME/$dest/erm-phone-boot"
        fi ;;
    uname) echo "${ARCH:-aarch64}" ;;
    sudo)
        # All simulated root operations stay inside the disposable home.
        virtual=/run/erm-phone-boot.abcdefghij
        case $1 in
            test)
                [[ $2 == -s && ${FAULT:-} != "$3" ]] || exit 1
                if [[ ${PRO:-} == 1 && $3 == /boot/extlinux/extlinux.conf ]]; then exit 1; fi ;;
            mktemp)
                [[ $* == 'mktemp /run/erm-phone-boot.XXXXXXXXXX' ]]
                echo "$virtual" ;;
            install)
                [[ $4 == "$virtual" ]]
                cp "$3" "$HOME/mock-helper"
                if [[ ${FAULT:-} == helper-copy ]]; then echo bad >> "$HOME/mock-helper"; fi ;;
            sha256sum) [[ $2 == "$virtual" ]]; sha256sum "$HOME/mock-helper" ;;
            /usr/bin/bash)
                [[ $2 == -p && $3 == "$virtual" ]]
                exec bash -p "$HOME/mock-helper" "$4" ;;
            rm) [[ $* == "rm -f -- $virtual" ]]; rm -f "$HOME/mock-helper" ;;
            *) exec "${0%/*}/${1##*/}" "${@:2}" ;;
        esac ;;
    pacman)
        if [[ $* == '-S --needed --noconfirm plymouth' ]]; then exit 0; fi
        [[ $* == *damage-pinephone-node.pkg.tar.zst* && $* == *erm-pinephone-dm.pkg.tar.zst* ]]
        tar -xOf erm-pinephone-dm.pkg.tar.zst .PKGINFO | grep -Fxq "pkgver = 1.0.0.g${EXPECTED:-bbbbbbbbbbbb}-1"
        [[ ${FAULT:-} != pacman ]] ;;
    erm-phone-boot) [[ ${FAULT:-} != "boot-$1" ]] ;;
    erm-dm)
        [[ ${FAULT:-} != "$1" ]] || exit 1
        if [[ $1 == status ]]; then echo "ERM login selected for next boot: ${SELECTED:-yes}"; fi ;;
    systemctl|systemd-run) : ;;
    *) exit 99 ;;
esac
MOCK
chmod 700 "$w/bin/mock"
for tool in ssh scp uname sudo pacman erm-dm erm-phone-boot systemctl systemd-run mkinitcpio mkimage; do ln -s mock "$w/bin/$tool"; done
for tool in bash cat cp dirname grep mktemp realpath rm sed sha256sum tar zstd; do
    ln -s "$(command -v "$tool")" "$w/bin/$tool"
done
attempt() {
    local expected=$1 rc=ok
    shift
    : > "$TRACE"
    PATH="$w/bin" bash packaging/pinephone/deploy.sh "$@" > "$w/log" 2>&1 || rc=failed
    if [[ $rc != "$expected" ]]; then cat "$w/log" "$TRACE" >&2; exit 1; fi
    if [[ -e $HOME/mock-helper ]] || compgen -G "$HOME/.damage-pinephone.*" >/dev/null; then
        echo 'Remote staging directory left behind' >&2; exit 1
    fi
    if [[ $rc == failed ]] && grep -Eq '^(systemd-run|systemctl) .*reboot' "$TRACE"; then
        echo 'Reboot after failure' >&2; exit 1
    fi
}
attempt ok --dry-run
[[ ! -s $TRACE ]]
attempt failed --dry-run --archive "$w/nonexistent/$archive"
attempt failed '-oProxyCommand=bad'
[[ ! -s $TRACE ]]
attempt ok steven@pinephone
grep -q '^scp .*steven@pinephone:' "$TRACE"
grep -q '^ssh .* -t steven@pinephone ' "$TRACE"
grep -q '^ssh .*ForwardX11=no' "$TRACE"
grep -q '^systemctl enable damage.service' "$TRACE"
grep -q '^erm-dm enable --yes' "$TRACE"
grep -q '^systemd-run .*reboot' "$TRACE"
if grep -q '^erm-phone-boot ' "$TRACE"; then exit 1; fi
attempt ok --boot-splash steven@pinephone
grep -q '^pacman -S --needed --noconfirm plymouth' "$TRACE"
grep -q '^erm-phone-boot check' "$TRACE"
grep -q '^erm-phone-boot enable' "$TRACE"
grep -q '^systemd-run .*reboot' "$TRACE"
FAULT=boot-check attempt failed --boot-splash
if grep -q '^erm-phone-boot enable' "$TRACE"; then exit 1; fi
FAULT=boot-enable attempt failed --boot-splash
PRO=1 attempt ok --boot-splash --no-reboot
grep -q '^sudo test -s /boot/boot.scr' "$TRACE"
for path in /etc/mkinitcpio.conf /boot/boot.txt /boot/boot.scr; do
    PRO=1 FAULT=$path attempt failed --boot-splash
    if grep -q '^pacman ' "$TRACE"; then exit 1; fi
done
echo 'ok - splash is optional and any setup failure blocks reboot'
EXPECTED=aaaaaaaaaaaa attempt ok --no-reboot --archive "$old/$archive"
grep -q '^pacman ' "$TRACE"
if grep -q '^systemd-run ' "$TRACE"; then exit 1; fi
echo 'ok - newest release, explicit archive, local preview and optional reboot'
ARCH=x86_64 attempt failed
if grep -q '^sudo ' "$TRACE"; then exit 1; fi
FAULT=transfer attempt failed
if grep -q '^sudo ' "$TRACE"; then exit 1; fi
for fault in scp pacman check enable; do FAULT=$fault attempt failed; done
SELECTED=no attempt failed
echo 'ok - clean staging and no reboot on transfer, architecture, install, preflight or selection failure'
(
    cd "$new"
    tar -rf "$archive" erm-pinephone-dm.pkg.tar.zst
    sha256sum "$archive" > phone-tar.sha256
)
attempt failed
[[ ! -s $TRACE ]]
fixture "$new" b
echo bad >> "$new/$archive"
attempt failed
[[ ! -s $TRACE ]]
echo 'ok - reject duplicate DM or corrupt latest build before SSH without deploying an older one'
fixture _build/pinephone c
touch -d yesterday "$new/$archive"
EXPECTED=cccccccccccc attempt ok --no-reboot
grep -q '^scp .*pinephone:' "$TRACE"
rm _build/pinephone/phone-tar.sha256
attempt failed
[[ ! -s $TRACE ]]
echo 'ok - native build selection, default SSH destination and required checksum file'
attempt ok --splash-only --dry-run
[[ ! -s $TRACE ]]
attempt failed --splash-only --archive "$old/$archive"
attempt failed --splash-only --boot-splash
PRO=1 attempt ok --splash-only steven@pinephone
grep -q '^helper check' "$TRACE"
grep -q '^helper enable' "$TRACE"
grep -q '^systemd-run .*reboot' "$TRACE"
if grep -Eq '^pacman |^erm-dm enable|^scp .*damage-pinephone-aarch64.tar' "$TRACE"; then exit 1; fi
PRO=1 attempt ok --splash-only --no-reboot
if grep -q '^systemd-run ' "$TRACE"; then exit 1; fi
for fault in helper-transfer helper-copy check boot-check boot-enable; do
    PRO=1 FAULT=$fault attempt failed --splash-only
    if grep -q '^pacman ' "$TRACE"; then exit 1; fi
done
SELECTED=no attempt failed --splash-only
if grep -q '^helper ' "$TRACE"; then exit 1; fi
SELECTED=no attempt ok --restore-splash
grep -q '^helper restore' "$TRACE"
if grep -Eq '^pacman |^erm-dm |^systemd-run ' "$TRACE"; then exit 1; fi
echo 'ok - verified standalone splash enable, rollback and no reboot after errors'
