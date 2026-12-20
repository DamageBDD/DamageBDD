#!/usr/bin/env bash
# Seal a staged release whose native boot test already succeeded.
set -euo pipefail
umask 077
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
release=$(realpath "$1")
output=$(realpath -m "$2")
[[ ${release##*/} == erm-phone && ! -e $output && ! -L $output ]] || exit 65
for mod in erm_phone_dashboard erm_phone_session erm_phone_bridge; do
    files=("$release"/lib/erm-*/ebin/"$mod.beam")
    [[ ${#files[@]} == 1 && -s ${files[0]} ]] ||
        { echo "Missing or ambiguous ERM module $mod" >&2; exit 65; }
done
grep -Fq 'open dashboard' "$release/erm-phone" || exit 65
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
# Read back the self-extracting archive itself. A stale installer must not
# pass simply because the node package was rebuilt.
line=$(awk '/^__PHONE_ARCHIVE__$/ {print NR+1; exit}' "$temp/installer")
[[ $line =~ ^[0-9]+$ ]]
tail -n +"$line" "$temp/installer" | zstd -dq | tar -xOf - erm-phone/MANIFEST.sha256 |
    cmp - "$release/MANIFEST.sha256"
chmod 700 "$temp/installer"
ln "$temp/installer" "$output"
sha256sum "$output"
