#!/usr/bin/env bash
# Re-run only the display manager packaging stage for a trusted local phone archive.
# The runtime and renderer come from the archived revision; use this checkout's build.sh.
set -euo pipefail
umask 077
die() { printf 'ERM PinePhone DM: %s\n' "$*" >&2; exit 1; }
[[ $# == 2 && $2 =~ ^[0-9a-f]{64}$ ]] ||
    die 'Usage: IMAGE=local-builder bash repackage.sh ARCHIVE EXPECTED_SHA256'
archive=$(realpath -- "$1")
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
repo=$(git -C "$kit" rev-parse --show-toplevel)
cd "$repo"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
dist=$tmp/dist
mkdir "$dist" "$tmp/source"
# Verify the exact bytes used below, even if another build replaces the input.
cp --reflink=auto -- "$archive" "$tmp/phone.tar"
(cd "$tmp" && printf '%s  phone.tar\n' "$2" | sha256sum --check --quiet -)
node=damage-pinephone-node.pkg.tar.zst
pkg=erm-pinephone-dm.pkg.tar.zst
tar --no-same-owner -xf "$tmp/phone.tar" -C "$dist" \
    SHA256SUMS.pinephone pinephone.json PINEPHONE.md "$node" erm-phone-aarch64.run
(cd "$dist" && sha256sum --check --strict SHA256SUMS.pinephone) >&2
revision=$(awk -F'"' '$2 == "git_sha" {print $4}' "$dist/pinephone.json")
[[ $revision =~ ^[0-9a-f]{40}$ ]] || die 'Invalid source revision in pinephone.json.'
git cat-file -e "$revision^{commit}" || die 'The runtime revision is missing from this clone.'
info=$(docker image inspect --format '{{.Os}}/{{.Architecture}} {{.Id}}' \
    "${IMAGE:-damagebdd/manjaro-arm-builder:aarch64-v5}") || die 'Specify a locally cached builder with IMAGE.'
read -r platform image <<< "$info"
[[ $platform == linux/arm64 && $image =~ ^sha256:[0-9a-f]{64}$ ]] || die 'Expected a Linux ARM64 builder.'
printf 'Reusing runtime %s and local image %s\n' "$revision" "$image" >&2

# Never mix unrelated changes from a newer checkout into the signed-off runtime.
git archive "$revision" -- apps/erm/{c_src,src,packaging/desktop,packaging/greetd,packaging/sysconfig} |
    tar --no-same-owner -xf - -C "$tmp/source"
builder=apps/erm/packaging/desktop/pinephone/build.sh
install -m644 "$kit/build.sh" "$tmp/source/$builder"
tar -cf - -C "$tmp/source" apps -C "$dist" erm-phone-aarch64.run |
    docker run --rm -i --pull=never --platform linux/arm64 --network=none \
        --user damage --cap-drop=ALL --security-opt=no-new-privileges:true \
        --entrypoint /bin/bash "$image" -euc '
            set -o pipefail
            cd "$(mktemp -d)"
            tar --no-same-owner -xf -
            bash apps/erm/packaging/desktop/build.sh pinephone "$PWD/erm-phone-aarch64.run" >&2
            set -- erm-pinephone-dm-*-aarch64.pkg.tar.zst
            [[ $# == 1 && -s $1 ]]
            cat -- "$1"
        ' > "$dist/$pkg"

# The two packages must agree on the Arch version, including the Git suffix.
for file in "$node" "$pkg"; do
    tar --zstd -xOf "$dist/$file" .PKGINFO > "$tmp/$file.info"
    grep -Fxq "pkgname = ${file%.pkg.tar.zst}" "$tmp/$file.info" || die "Unexpected package name for $file."
    grep -Fxq 'arch = aarch64' "$tmp/$file.info" || die "Wrong architecture for $file."
done
version=$(sed -n 's/^pkgver = //p' "$tmp/$node.info")
[[ -n $version && $version == "$(sed -n 's/^pkgver = //p' "$tmp/$pkg.info")" ]] ||
    die 'DM and node package versions differ.'
tar --zstd -tf "$dist/$pkg" > "$tmp/files"
for path in .INSTALL usr/bin/erm-dm etc/greetd/erm.toml opt/erm-user/bin/phone-autostart; do
    grep -Fxq "$path" "$tmp/files" || die "Missing DM package member $path."
done
grep -Eq '^opt/erm-user/lib/erm-[^/]+/ebin/erm_virtual_keyboard\.beam$' "$tmp/files" ||
    die 'Missing virtual keyboard.'
(cd "$dist" && sha256sum "$pkg" > SHA256SUMS.dm)
printf 'phone=%s\nimage=%s\narchive_sha256=%s\nbuilder_sha256=%s\n' \
    "$revision" "$image" "$2" "$(sha256sum < "$tmp/source/$builder" | cut -d' ' -f1)" > "$dist/build-commits.txt"
mkdir -p "$repo/_build/pinephone-local"
out=$(mktemp -d "$repo/_build/pinephone-local/dm.XXXXXXXX")
mv "$dist/"* "$out/"
printf 'Verified erm-pinephone-dm %s in %s\n' "$version" "$out" >&2
printf '%s\n' "$out"
