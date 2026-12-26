#!/usr/bin/env bash
# Merge native package directories from the same revision, without recompiling.
set -euo pipefail
umask 022
kit=$(cd "$(dirname "$0")" && pwd -P)
die() { echo "bundle: $*" >&2; exit 1; }
(( $# )) || die 'usage: bundle.sh PACKAGE_DIR [PACKAGE_DIR ...]'
dest="$kit/../../_build/unified"
mkdir -p "$dest"
dest=$(realpath "$dest")
tmp=$(mktemp -d "$dest/bundle.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
dir=$tmp/damagebdd
mkdir "$dir"
cp "$kit/install.sh" "$kit/damagebdd-arch-migrate.py" "$dir/"
for input in "$@"; do
    (
        cd "$input"
        [[ $(cat REVISION) =~ ^[0-9a-f]{40}$ ]] || die 'invalid revision'
        files=(damagebdd-unified-*)
        (( ${#files[@]} == 1 )) || die "expected one package in $input"
        name=${files[0]}
        [[ $name =~ ^damagebdd-unified-(x86_64|aarch64)\.(deb|pkg\.tar\.zst)$ ]] || die 'unsupported package'
        [[ -f $name && ! -L $name && ! -e $dir/$name ]] || die "invalid or duplicate $name"
        sha256sum REVISION "$name" | cmp - SHA256SUMS || die 'damaged build input'
        if [[ -f $dir/REVISION ]]; then
            cmp REVISION "$dir/REVISION" || die 'different source revisions'
        else
            cp REVISION "$dir/"
        fi
        cp --reflink=auto "$name" "$dir/"
    )
done
(cd "$dir" && sha256sum REVISION install.sh damagebdd-arch-migrate.py damagebdd-unified-* > SHA256SUMS)
tar -C "$tmp" -cf "$tmp/bundle.tar" damagebdd
mv -fT "$tmp/bundle.tar" "$dest/damagebdd.tar"
sha256sum "$dest/damagebdd.tar"
