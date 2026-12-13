#!/usr/bin/env bash
# Run the canonical /install script with a local NFT response and Arch archive.
set -euo pipefail
cd "$(dirname "$0")/../.."
installer="$PWD/priv/scripts/install.sh"
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/files"
# GNU tar supports the two read-only inspection commands used from bsdtar here.
if ! command -v bsdtar >/dev/null; then ln -s "$(command -v tar)" "$fixture/bin/bsdtar"; fi
export PATH="$fixture/bin:$PATH"

target=erm-user-archlinux-x86_64
asset=erm-user.pkg.tar.zst
version=1.2.3-rc1
native_version=1.2.3_rc1-1.2
cid=babcdefghijklmnopqrstuvwxyz234567
contract=ct_$(printf '%045d' 1 | tr '0' '1')
unit=opt/erm-user/share/erm-user/systemd/user/erm-user.service
boot=opt/erm-user/releases/start_erl.data
members=(opt/erm-user/erts-16/bin/beam.smp opt/erm-user/bin/erm-user opt/erm-user/bin/erm-desktop
    opt/erm-user/bin/erm-setup "$unit" opt/erm-user/share/erm-desktop/erm_greeter
    opt/erm-user/lib/erm-0.1/priv/erm_greetd_auth "$boot")
for member in "${members[@]}"; do
    mkdir -p "$fixture/files/$(dirname "$member")"
    touch "$fixture/files/$member"
done
printf '16 %s\n' "$version" > "$fixture/files/$boot"

package() {
    printf 'pkgname = %s\npkgver = %s\narch = %s\n' "$1" "$2" "$3" > "$fixture/files/.PKGINFO"
    shift 3
    tar --zstd -cf "$fixture/archive" -C "$fixture/files" .PKGINFO "$@"
}
manifest() {
    local digest
    digest=$(sha256sum "$fixture/archive")
    printf '%s\n' damagebdd-install-v2 ae_mainnet "$contract" 7 "$version" \
        "$1" '' "$cid" "$cid" "$2" "${3:-${digest%% *}}" > "$fixture/manifest"
}
run_installer() (
    # Isolate the existing detection, privilege, logging and transport boundaries.
    unset "${!DAMAGEBDD_@}"
    source "$installer"
    detect_platform() { classify_platform Linux arch '' '' '' '' x86_64; }
    need_privileges() { :; }
    setup_logging() { LOG_FILE="$fixture/install.log"; }
    curl() {
        local url="${!#}" dest='' args=( "$@" )
        while [ "$#" -gt 1 ]; do
            if [ "$1" = --output ]; then dest=$2; break; fi
            shift
        done
        case "$url" in
            "$RELEASE_API/latest")
                printf '%s\n' "${args[@]}" >> "$fixture/discovery"
                cp "$fixture/manifest" "$dest" ;;
            "$IPFS_GATEWAY$cid/$asset") cp "$fixture/archive" "$dest" ;;
            *) return 22 ;;
        esac
    }
    pacman() {
        printf '%s\n' "$*" >> "$fixture/transactions"
        case "$1" in
            -Syu|-U) ;;
            -Q) printf '%s %s\n' "$2" "$native_version" ;;
            *) return 2 ;;
        esac
    }
    ensure_tor() { echo 'Unexpected Tor setup' >&2; exit 10; }
    start_package_service() { echo 'Unexpected system service setup' >&2; exit 10; }
    main "$@"
)
reject() {
    rm -f "$fixture/transactions"
    # Execute in a new shell to retain the installer's errexit behavior.
    if bash -c 'run_installer --package erm-user --yes' > "$fixture/error" 2>&1; then
        echo "Unexpected install success: $1" >&2; exit 1
    fi
    grep -Fq -- "$1" "$fixture/error" || { cat "$fixture/error" >&2; exit 1; }
    test ! -e "$fixture/transactions"
}
export -f run_installer
export installer fixture target asset version native_version cid

package erm-user "$native_version" x86_64 "${members[@]}"
manifest "$target" "$asset"
run_installer --package erm-user --check
test ! -e "$fixture/transactions"
test "$(grep -Fxc "platform=$target" "$fixture/discovery")" = 1
run_installer --package erm-user --yes
grep -Fxq -- '-Q erm-user' "$fixture/transactions"
grep -Eq -- '^-U --needed --noconfirm .+/erm-user\.pkg\.tar\.zst$' "$fixture/transactions"
test "$(wc -l < "$fixture/transactions")" -eq 3
manifest archlinux-x86_64 "$asset"; reject 'Release platform does not match'
manifest "$target" damage.pkg.tar.zst; reject 'unexpected package path'
manifest "$target" "$asset" "$(printf '%064d' 0)"; reject 'SHA-256 mismatch'
package damage "$native_version" x86_64 "${members[@]}"
manifest "$target" "$asset"; reject 'Expected Arch package erm-user'
package erm-user "$native_version" aarch64 "${members[@]}"
manifest "$target" "$asset"; reject 'Expected Arch package erm-user'
package erm-user 1.3.0-1 x86_64 "${members[@]}"
manifest "$target" "$asset"; reject 'does not match its OTP release'
package erm-user "$native_version" x86_64 "${members[0]}" "$boot"
manifest "$target" "$asset"; reject 'Missing or duplicate ERM desktop file'
package erm-user "$native_version" x86_64 "${members[@]}"
version=old; manifest "$target" "$asset"; reject 'does not match NFT release'
version=1.2.3-rc1

# Run the publisher with FPM's ./ member names, then feed its exact archived
# bytes and manifest fields through check-only discovery/inspection.
mkdir "$fixture/build"
tar -czf "$fixture/build/desktop.pkg.tar.gz" -C "$fixture/files" .
bash ../erm/packaging/userspace/stage-arch-nft.sh "$fixture/build" "$fixture/nft" "$(printf '%040d' 1)"
python3 - "$fixture/nft/installation.json" "$contract" "$cid" > "$fixture/manifest" <<'PYTHON'
import json, sys
with open(sys.argv[1]) as published:
    m = json.load(published)
print("damagebdd-install-v2", "ae_mainnet", sys.argv[2], "7", m["release"],
      m["platform"], m["git_sha"], sys.argv[3], sys.argv[3], m["asset_path"], m["sha256"], sep="\n")
PYTHON
cp "$fixture/nft/$asset" "$fixture/archive"
run_installer --package erm-user --check

test "$(run_installer --print-platform)" = archlinux-x86_64
test "$(run_installer --package erm-user --print-platform)" = "$target"
asset=damage.pkg.tar.zst
package damage 2.0-1 x86_64 opt/erm-user/erts-16/bin/beam.smp
manifest archlinux-x86_64 "$asset"
run_installer --check
printf '%s\n' 'ERM and Damage installer checks passed.'
