#!/usr/bin/env bash
# Seal a staged release whose native boot test already succeeded.
set -euo pipefail
umask 077
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
release=$(realpath "$1")
output=$(realpath -m "$2")
[[ ${release##*/} == erm-phone && ! -e $output && ! -L $output ]] || exit 65
temp=$(mktemp -d "$(dirname "$output")/.phone-pack.XXXXXXXX")
trap 'rm -rf -- "$temp"' EXIT
(
    cd "$release"
    find . -type f ! -path ./MANIFEST.sha256 -print0 | LC_ALL=C sort -z |
        xargs -0 -r sha256sum > MANIFEST.sha256
    sha256sum --check --quiet MANIFEST.sha256
)
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - \
    -C "$(dirname -- "$release")" erm-phone | zstd -q -T1 -4 -o "$temp/payload"
digest=$(sha256sum "$temp/payload" | cut -d' ' -f1)
sed "s/@DIGEST@/$digest/" "$kit/run-header.sh" > "$temp/installer"
cat "$temp/payload" >> "$temp/installer"
chmod 700 "$temp/installer"
ln "$temp/installer" "$output"
sha256sum "$output"
