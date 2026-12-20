#!/usr/bin/env bash
# Called inside the pinned Manjaro builder with the shared volume lock held.
# "prepare" starts with a new _build. "record" follows the feature's package
# checks, before any per-run data (phone artifacts or manifests) is created.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
case ${1:-} in prepare|record) ;; *) fail 'Expected prepare or record.' ;; esac
commit=$(git rev-parse --verify HEAD)
[[ $commit == "${2:-}" ]] || fail 'System release checkout changed.'
git diff --exit-code HEAD -- rebar.lock
pkg=_build/pkg/arch/damage
cache=${PHONE_CACHE_DIR:-}
if [[ -n $cache ]]; then
    source packaging/pinephone/cache.sh
    phone_cache_validate
    git_key=$(phone_cache_git_key)
    # The standard build has different native flags, plugins and hooks.
    # Keep its compiled dependencies separate from the phone profile.
    dep_key=$({
        printf '%s\0' "$PHONE_CACHE_IMAGE" "${CC:-}" "${CXX:-}" "${CFLAGS:-}" "${CXXFLAGS:-}" \
            "${ERM_NATIVE_VOICE:-}" "${ERM_SHARE_BRIDGE:-}"
        git ls-files --stage -z -- 'rebar.*' 'apps/*/rebar.*' packaging/pinephone/system-release.sh
    } | sha256sum | cut -d' ' -f1)
    system_key=$(printf '%s\0' "$dep_key" "$commit" "$git_key" | sha256sum | cut -d' ' -f1)
fi

if [[ $1 == record ]]; then
    [[ -n $cache && -f _build/system-cache-miss ]] || exit 0
    name=${3#./}
    [[ $name == *.pkg.tar.zst && $name != */* && -s "$pkg/$name" ]] || fail 'Bad package name.'
    rel=(_build/prod/rel/damage/releases/*/damage.rel)
    [[ ${#rel[@]} == 1 && -s ${rel[0]} && -s $pkg/PKGBUILD && -s $pkg/.SRCINFO ]] ||
        fail 'Incomplete Arch package metadata.'
    phone_cache_save system "$system_key" "$PWD" "${rel[0]}" "$pkg/$name" "$pkg/PKGBUILD" "$pkg/.SRCINFO"
    exit 0
fi

[[ ! -e _build && ! -L _build ]] || fail 'The system build needs a clean _build directory.'
if [[ -n $cache ]] && phone_cache_hit system "$system_key"; then
    phone_cache_unpack system "$PWD"
    exit 0
fi
mkdir _build
save_deps=false
if [[ -n $cache ]]; then
    echo 'PinePhone cache miss: system. Building the standard Damage package.'
    touch _build/system-cache-miss
    if phone_cache_hit system-deps "$dep_key"; then
        phone_cache_unpack system-deps "$PWD"
    else
        save_deps=true
    fi
fi
rebar3 as prod release
git diff --exit-code HEAD -- rebar.lock
# pkg gen can invoke compile and release itself. Skip both commands on hits.
rebar3 as prod pkg gen -t arch --fpm=false
git diff --exit-code HEAD -- rebar.lock
if [[ $save_deps == true && -d _build/default ]]; then
    phone_cache_save system-deps "$dep_key" "$PWD" _build/default
fi
cd "$pkg"
sed -Ei "s/^arch=.*/arch=('aarch64')/" PKGBUILD
grep -Fx "arch=('aarch64')" PKGBUILD
makepkg
makepkg --printsrcinfo > .SRCINFO
