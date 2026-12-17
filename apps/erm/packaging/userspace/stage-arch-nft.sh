#!/usr/bin/env bash
# Stage one FPM-built desktop package and its manifest for release discovery.
set -euo pipefail
export LC_ALL=C
fail() { printf 'ERM publication: %s\n' "$*" >&2; exit 1; }
[[ $# == 3 ]] || fail "usage: stage-arch-nft.sh PACKAGE_DIRECTORY NEW_NFT_DIRECTORY GIT_SHA"
package_dir=$1
out=$2
git_sha=$3
[[ $git_sha =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || fail "invalid Git commit"
[[ ! -e $out ]] || fail "output already exists: $out"
shopt -s nullglob
packages=("$package_dir"/*.pkg.tar "$package_dir"/*.pkg.tar.{gz,bz2,xz,zst})
[[ ${#packages[@]} == 1 ]] || fail "expected exactly one package from the standalone ERM build"
package=${packages[0]}
stage=$(mktemp -d -- "$out.tmp.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
asset=erm-user.pkg.tar.zst
# FPM versions or local configuration can select gzip or xz. Transcode the
# compression envelope only, retaining pacman metadata, hooks and tar entries.
case $package in
    *.zst) cp -- "$package" "$stage/$asset" ;;
    *.tar) zstd -q -c -- "$package" > "$stage/$asset" ;;
    *.gz) gzip -dc -- "$package" | zstd -q -c > "$stage/$asset" ;;
    *.bz2) bzip2 -dc -- "$package" | zstd -q -c > "$stage/$asset" ;;
    *.xz) xz -dc -- "$package" | zstd -q -c > "$stage/$asset" ;;
esac
archive="$stage/$asset"
listing=$(tar --zstd -tf "$archive")
# FPM and makepkg may emit different leading './' conventions.
member() {
    awk -v path="$1" '{ raw=$0; sub(/^\.\//,""); if ($0==path) { print raw; ++seen } }
        END { exit seen != 1 }' <<< "$listing"
}
pkginfo=$(member .PKGINFO) || fail "missing or duplicate .PKGINFO"
info=$(tar --zstd -xOf "$archive" "$pkginfo")
field() { awk -F ' = ' -v key="$1" '$1==key {print $2}' <<< "$info"; }
[[ $(field pkgname) == erm-user ]] || fail "package name must be erm-user"
[[ $(field arch) == x86_64 ]] || fail "package architecture must be x86_64"
boot=$(member opt/erm-user/releases/start_erl.data) || fail "missing packaged OTP release"
versions=$(tar --zstd -xOf "$archive" "$boot")
[[ $versions =~ ^([0-9][0-9A-Za-z.+_-]*)[[:space:]]+([0-9A-Za-z][A-Za-z0-9._+-]{0,159})[[:space:]]*$ ]] ||
    fail "invalid packaged OTP release"
erts=${BASH_REMATCH[1]}
release=${BASH_REMATCH[2]}
[[ $release != latest ]] || fail "reserved OTP release version"
pkgver=$(field pkgver)
[[ ${pkgver%-*} == "${release//-/_}" && $pkgver =~ -[0-9]+([.][0-9]+)*$ ]] ||
    fail "Arch package version $pkgver does not match the OTP release $release"
for path in "opt/erm-user/erts-$erts/bin/beam.smp" \
            opt/erm-user/bin/erm-user opt/erm-user/bin/erm-desktop opt/erm-user/bin/erm-setup \
            opt/erm-user/share/erm-user/systemd/user/erm-user.service \
            opt/erm-user/share/erm-user/systemd/user/erm-panel.service \
            opt/erm-user/share/erm-desktop/erm_greeter; do
    member "$path" >/dev/null || fail "missing desktop payload: $path"
done
awk '{sub(/^\.\//,"")} /^opt\/erm-user\/lib\/erm-[^/]+\/priv\/erm_greetd_auth$/ {++n}
    END {exit n != 1}' <<< "$listing" || fail "missing native greeter"
(cd "$stage" && sha256sum "$asset" > SHA256SUMS)
read -r digest _ < "$stage/SHA256SUMS"
cat > "$stage/installation.json" <<JSON
{
  "schema_version": 1,
  "release": "$release",
  "platform": "erm-user-archlinux-x86_64",
  "package_format": "pkg.tar.zst",
  "architecture": "x86_64",
  "asset_path": "$asset",
  "sha256": "$digest",
  "git_sha": "$git_sha"
}
JSON
chmod 0755 "$stage"
mv -T -- "$stage" "$out"
