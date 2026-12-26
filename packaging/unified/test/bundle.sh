#!/usr/bin/env bash
# The selector is exercised without root or contacting the package manager.
set -euo pipefail
kit=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p packaging/unified
cp "$kit"/{install,bundle}.sh packaging/unified/
# The four inputs are dummy files. Do not query the host package database.
sed -i 's@/usr/bin/pacman -Qq erm-user@false@g' packaging/unified/install.sh
cp "$kit/damagebdd-arch-migrate.py" packaging/unified/
bundle=packaging/unified/bundle.sh
input() {
    local path=$1 arch=$2 suffix=$3 revision=$4
    mkdir -p "$path"
    (cd "$path"
     printf '%040d\n' "$revision" > REVISION
     printf 'fixture\n' > "damagebdd-unified-$arch.$suffix"
     sha256sum REVISION damagebdd-unified-* > SHA256SUMS)
}
input a x86_64 deb 123
input b aarch64 deb 123
input c x86_64 pkg.tar.zst 123
input d aarch64 pkg.tar.zst 123
"$bundle" a b c d
tar -xf _build/unified/damagebdd.tar
damagebdd/install.sh --check | grep -F "damagebdd-unified-$(uname -m)."
cmp "$kit/damagebdd-arch-migrate.py" damagebdd/damagebdd-arch-migrate.py
echo corruption >> damagebdd/damagebdd-arch-migrate.py
if damagebdd/install.sh --check >/dev/null 2>&1; then exit 1; fi
cp "$kit/damagebdd-arch-migrate.py" damagebdd/
if "$bundle" a a >/dev/null 2>&1; then exit 1; fi
input b aarch64 deb 124
if "$bundle" a b >/dev/null 2>&1; then exit 1; fi
echo corruption >> a/damagebdd-unified-x86_64.deb
if "$bundle" a >/dev/null 2>&1; then exit 1; fi
echo corruption >> damagebdd/damagebdd-unified-aarch64.pkg.tar.zst
if damagebdd/install.sh --check >/dev/null 2>&1; then exit 1; fi
echo 'Bundle selection, duplicate, mixed-revision and corruption checks passed.'
