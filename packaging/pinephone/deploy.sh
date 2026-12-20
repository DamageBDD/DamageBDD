#!/usr/bin/env bash
# Deploy one verified build. Keep sudo on the phone's SSH terminal.
set -euo pipefail
umask 077
die() { printf 'PinePhone deploy: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'HELP'
Usage: packaging/pinephone/deploy.sh [--dry-run] [--no-reboot] [--shared-xorg | --separate-xorg] [--boot-splash | --splash-only | --restore-splash] [--archive FILE] [[user@]host]
Default: deploy the latest build to $PHONE (or pinephone), enable ERM DM, and reboot.
Package installs preserve the selected Xorg mode unless you choose one below.
  --dry-run    Check the local archive or standalone helper without contacting the phone.
  --no-reboot  Install and select ERM for the next boot, leaving the phone running.
  --shared-xorg    Keep one X server from ERM sign-in to the desktop.
  --separate-xorg  Start a fresh X server after sign-in.
  --boot-splash  Install both packages and enable the splash on extlinux or Manjaro PinePhone Pro.
  --splash-only  Use this checkout's helper with the installed ERM theme. No package transfer.
  --restore-splash  Restore the previous boot settings without reinstalling or rebooting.
  --archive    Select a particular damage-pinephone-aarch64.tar with phone-tar.sha256.
HELP
}

archive='' host='' reboot=yes dry_run=no splash=no operation=install xorg=auto
while (($#)); do
    case $1 in
        --dry-run) dry_run=yes ;;
        --no-reboot) reboot=no ;;
        --shared-xorg|--separate-xorg)
            [[ $xorg == auto ]] || die 'Select one Xorg mode.'
            case $1 in --shared-xorg) xorg=shared ;; --separate-xorg) xorg=separate ;; esac ;;
        --boot-splash|--splash-only|--restore-splash)
            [[ $splash == no ]] || die 'Select one splash option.'
            splash=yes
            case $1 in
                --splash-only) operation=enable ;;
                --restore-splash) operation=restore; reboot=no ;;
            esac ;;
        --archive) [[ -n ${2:-} ]] || die 'Missing archive path.'; archive=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) die "Unknown option: $1" ;;
        *) [[ -z $host ]] || die 'Specify only one SSH destination.'; host=$1 ;;
    esac
    shift
done
host=${host:-${PHONE:-pinephone}}
[[ $host =~ ^([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] ||
    die 'Use a hostname, IPv4 address or SSH config alias, optionally prefixed by user@.'

root=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
bundle=damage-pinephone-aarch64.tar
if [[ $operation != install ]]; then
    [[ -z $archive ]] || die 'Standalone splash operations do not use --archive.'
    [[ $xorg == auto ]] || die 'Xorg mode selection requires a package install.'
    helper=$root/apps/erm/packaging/desktop/pinephone/erm-phone-boot
    [[ -s $helper && -f $helper && ! -L $helper ]] || die "Missing trusted boot helper: $helper"
    bash -n "$helper"
    digest=$(sha256sum < "$helper")
    digest=${digest%% *}
    printf 'Splash only: %s   Destination: %s   Reboot: %s\nHelper SHA-256: %s\n' "$operation" "$host" "$reboot" "$digest"
    transfer=$helper
else
    if [[ -z $archive ]]; then
        for candidate in "$root"/_build/{pinephone-local/{phone,release}.*,pinephone,pkg/arch/damage/nft}/"$bundle"; do
            [[ -f $candidate && ( -z $archive || $candidate -nt $archive ) ]] || continue
            archive=$candidate
        done
    fi
    [[ -s $archive && ${archive##*/} == "$bundle" ]] ||
        die "No $bundle found. Run bash packaging/pinephone/test-cached.sh phone --local-head first."
    archive=$(realpath -e -- "$archive")
    sidecar=${archive%/*}/phone-tar.sha256
    [[ -s $sidecar ]] || die "Missing $sidecar. Refusing to fall back to an older build."
    expected=$(<"$sidecar")
    digest=${expected%% *}
    [[ $digest =~ ^[0-9a-f]{64}$ && $expected == "$digest  $bundle" ]] || die "Invalid $sidecar"
    printf 'Archive: %s\nDestination: %s   Reboot: %s\n' "$archive" "$host" "$reboot"
    printf 'Configure boot splash: %s\n' "$splash"
    printf 'Xorg mode: %s\n' "$xorg"
    transfer=$archive
fi

# Run the same checks in private staging directories on both machines. Stream
# only fixed members to ordinary files, never unpack paths from the archive.
verify_bundle() {
    local file=$1 want=$2 mode=$3 actual name pkg version='' current
    actual=$(sha256sum < "$file")
    [[ ${actual%% *} == "$want" ]] || die 'Archive SHA-256 mismatch.'
    tar -tf "$file" > members
    tar -xOf "$file" SHA256SUMS.pinephone > sums
    for name in damage-pinephone-node erm-pinephone-dm; do
        pkg=$name.pkg.tar.zst
        [[ $(grep -Fxc "$pkg" members) == 1 ]] || die "Expected exactly one $pkg."
        tar -xOf "$file" "$pkg" > "$pkg"
        actual=$(sha256sum "$pkg")
        grep -Fxq "$actual" sums || die "Invalid or missing checksum for $pkg."
        tar -xOf "$pkg" .PKGINFO > info
        grep -Fxq "pkgname = $name" info && grep -Fxq 'arch = aarch64' info ||
            die "Unexpected package name or architecture in $pkg."
        if [[ $mode == shared && $name == erm-pinephone-dm ]]; then
            tar -tf "$pkg" > dm-members
            [[ $(grep -Fxc 'opt/erm-user/bin/erm-phone-display' dm-members) == 1 ]] ||
                die 'Shared Xorg support is missing or ambiguous. Rebuild the phone bundle first.'
        fi
        current=$(sed -n 's/^pkgver = //p' info)
        [[ -n $current && ( -z $version || $current == "$version" ) ]] ||
            die 'Missing or mismatched package versions.'
        version=$current
        printf 'Verified %s %s\n' "$name" "$version"
    done
}

work=$(mktemp -d /tmp/damage-deploy.XXXXXXXX)
opts=(-o ForwardX11=no -o "ControlPath=$work/ssh" -o ControlMaster=auto -o ControlPersist=60s)
stage=''
cleanup() {
    if [[ -n $stage ]]; then
        ssh "${opts[@]}" -o BatchMode=yes -o ConnectTimeout=5 -n "$host" "cd ~ && rm -rf -- $stage" ||
            printf 'Could not clean temporary directory %s:~/%s\n' "$host" "$stage" >&2
    fi
    if [[ -S $work/ssh ]]; then
        ssh "${opts[@]}" -O exit "$host" 2>/dev/null || :
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
cd "$work"
if [[ $operation == install ]]; then verify_bundle "$archive" "$digest" "$xorg"; fi
if [[ $dry_run == yes ]]; then echo 'Dry run passed. No SSH connection made.'; exit 0; fi

# Copy the helper separately so ssh -t keeps stdin available for sudo.
{
    echo 'set -euo pipefail'
    declare -f die verify_bundle
    cat <<'REMOTE'
umask 077
[[ $(uname -m) == aarch64 ]] || die 'Expected an AArch64 phone.'
if [[ $2 == yes ]]; then command -v systemd-run >/dev/null || die 'Missing systemd-run.'; fi
mode=()
case $5 in
    auto) ;;
    shared|separate) mode=("--$5-xorg") ;;
    *) die 'Invalid Xorg mode.' ;;
esac
if [[ $4 == install ]]; then verify_bundle damage-pinephone-aarch64.tar "$1" "$5"; fi
if [[ $3 == yes && $4 != restore ]]; then
    command -v mkinitcpio >/dev/null || die 'Boot splash requires an existing mkinitcpio installation.'
    sudo test -s /etc/mkinitcpio.conf || die 'Missing or empty /etc/mkinitcpio.conf.'
    if ! sudo test -s /boot/extlinux/extlinux.conf; then
        sudo test -s /boot/boot.txt || die 'Missing /boot/extlinux/extlinux.conf and /boot/boot.txt. Check the /boot mount.'
        sudo test -s /boot/boot.scr || die 'Missing /boot/boot.scr for /boot/boot.txt.'
        command -v mkimage >/dev/null || die 'Missing mkimage for the PinePhone Pro boot script.'
    fi
fi
if [[ $4 == install ]]; then
    if [[ $3 == yes ]]; then
        command -v plymouth >/dev/null || sudo pacman -S --needed --noconfirm plymouth
    fi
    sudo pacman -U --noconfirm ./damage-pinephone-node.pkg.tar.zst ./erm-pinephone-dm.pkg.tar.zst
    sudo systemctl daemon-reload
    sudo systemctl enable damage.service
    sudo erm-dm check "${mode[@]}"
    sudo erm-dm enable --yes "${mode[@]}"
    boot_command=(sudo erm-phone-boot)
else
    # Older packages already contain the artwork and greeter. Run only the
    # transferred helper from a root-owned copy, verified before execution.
    actual=$(sha256sum < erm-phone-boot)
    [[ ${actual%% *} == "$1" ]] || die 'Boot helper changed in transit.'
    private=$(sudo mktemp /run/erm-phone-boot.XXXXXXXXXX)
    [[ $private =~ ^/run/erm-phone-boot\.[a-zA-Z0-9]{10}$ ]] || die 'Unexpected root staging path.'
    trap 'sudo rm -f -- "$private"' EXIT
    sudo install -m700 ./erm-phone-boot "$private"
    actual=$(sudo sha256sum "$private")
    [[ ${actual%% *} == "$1" ]] || die 'Boot helper checksum mismatch.'
    boot_command=(sudo /usr/bin/bash -p "$private")
    if [[ $4 == restore ]]; then
        "${boot_command[@]}" restore
        exit 0
    fi
    sudo erm-dm check
fi
selection=$(sudo erm-dm status)
printf '%s\n' "$selection"
grep -Fxq 'ERM login selected for next boot: yes' <<< "$selection" ||
    die 'ERM boot selection was not confirmed. Leaving the phone running.'
if [[ $5 != auto ]]; then
    [[ $(grep '^ERM Xorg mode for next boot: ' <<< "$selection") == "ERM Xorg mode for next boot: $5" ]] ||
        die 'Requested Xorg mode was not confirmed. Leaving the phone running.'
fi
if [[ $3 == yes ]]; then
    "${boot_command[@]}" check
    "${boot_command[@]}" enable
fi
if [[ $2 == yes ]]; then
    # Allow SSH to report the result before the network goes down.
    sudo systemd-run --quiet --on-active=5s /usr/bin/systemctl reboot
    echo 'Reboot scheduled in 5 seconds.'
else
    echo 'ERM DM is selected for the next boot. Reboot skipped.'
fi
REMOTE
} > install.sh
dir=$(ssh "${opts[@]}" -n "$host" 'cd ~ && mktemp -d .damage-pinephone.XXXXXXXXXX')
[[ $dir =~ ^\.damage-pinephone\.[a-zA-Z0-9]{10}$ ]] || die 'Unexpected remote staging directory.'
stage=$dir
scp "${opts[@]}" "$transfer" install.sh "$host:$stage/"
ssh "${opts[@]}" -t "$host" "cd ~/$stage && bash install.sh $digest $reboot $splash $operation $xorg"
