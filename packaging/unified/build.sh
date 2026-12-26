#!/usr/bin/env bash
# One invocation per Linux ABI, independent of the attached peripherals.
set -euo pipefail
umask 022
kit=$(cd "$(dirname "$0")" && pwd -P)
# Optional inputs are package directories returned by other ABI workers.
other=()
for path in "$@"; do other+=("$(realpath -e -- "$path")"); done
cd "$kit/../.."
case "$(uname -sm)" in 'Linux x86_64'|'Linux aarch64') ;; *) echo 'Unsupported ABI' >&2; exit 69 ;; esac
for f in rebar.config rebar.lock apps/erm_user/src/erm_user.app.src apps/damage/src/damage.app.src \
        apps/ecai/src/ecai.app.src apps/erm/packaging/userspace/stage-desktop.sh \
        config/erm-user.sys.config config/erm-user.vm.args config/sys.config.sample; do
    [[ -f "$f" ]] || { echo "Full DamageBDD checkout required, missing $f" >&2; exit 66; }
done
commit=$(git rev-parse HEAD)
if ! git diff --quiet HEAD -- || [[ -n $(git ls-files --others --exclude-standard -- packaging/unified) ]]; then
    echo 'Local changes present. Commit them before combining builds from different machines.' >&2
fi
version=$(git rev-list --count HEAD).g${commit:0:12}
export REBAR_BASE_DIR=$PWD/_build/unified
export ERM_USERSPACE_BUILD=1 ERM_USERSPACE_RELEASE=erm_user
export REBAR_CONFIG=$kit/build.config.script
export ERM_NATIVE_VOICE=${ERM_NATIVE_VOICE:-0}
if [[ -n ${ERM_BUILD_OTP_ROOT:-} ]]; then export PATH="$ERM_BUILD_OTP_ROOT/bin:$PATH"; fi
mkdir -p "$REBAR_BASE_DIR"
tmp=$(mktemp -d "$REBAR_BASE_DIR/assemble.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/root" "$tmp/packages"
# The standalone profile hooks are disabled for this dual release.
make -C apps/erm/c_src/apitor check
make -B -C apps/erm/c_src -f Makefile.dm
apps/erm/packaging/userspace/rebar3.sh as prod release --all --output-dir "$tmp/rel"
"$kit/stage.sh" "$tmp/rel" "$tmp/root"
"$kit/pack.sh" "$tmp/root" "$tmp/packages" "$version"
[[ $(git rev-parse HEAD) == "$commit" ]] || { echo 'Revision changed during build' >&2; exit 1; }
printf '%s\n' "$commit" > "$tmp/packages/REVISION"
(cd "$tmp/packages" && sha256sum REVISION damagebdd-unified-* > SHA256SUMS)
files=("$tmp/packages"/damagebdd-unified-*)
case ${files[0]} in *.deb) format=deb ;; *.pkg.tar.zst) format=arch ;; *) exit 65 ;; esac
output=$REBAR_BASE_DIR/$commit/$(uname -m)-$format
# Publish only after both boot graphs and the native payload pass.
mkdir -p "$output"
cp "$tmp/packages/"* "$output/"
printf 'Native package directory %s\n' "$output"
"$kit/bundle.sh" "$output" "${other[@]}"
