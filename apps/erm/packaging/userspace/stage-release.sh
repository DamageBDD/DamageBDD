#!/bin/sh
# Runs for release, including pkg gen's release dependency.
set -eu
script=$(readlink -f -- "$0")
root=$(CDPATH= cd -- "$(dirname -- "$script")/../../../.." && pwd -P)
sh "$root/apps/erm/packaging/userspace/require-build-context.sh"
case "${ERM_USERSPACE_RELEASE:-}" in erm_user|erm-user) ;; *) echo 'Invalid standalone release name.' >&2; exit 64 ;; esac
build=${REBAR_BUILD_DIR:?Rebar3 3.23 or later must export REBAR_BUILD_DIR to hooks}
case "$build" in /*) ;; *) build="$root/$build" ;; esac
release="$build/rel/$ERM_USERSPACE_RELEASE"
sh "$root/apps/erm/packaging/userspace/stage-desktop.sh" "$release"
if [ "${ERM_USERSPACE_ACTION:-}" = tar ]; then
    archive="$(dirname -- "$release")/erm-user-desktop.tar.gz"
    temporary=$(mktemp "$archive.tmp.XXXXXXXX")
    trap 'rm -f -- "$temporary"' EXIT HUP INT TERM
    tar -C "$release" -czf "$temporary" .
    mv -f -- "$temporary" "$archive"
    trap - EXIT HUP INT TERM
    printf 'Built %s\n' "$archive"
else
    printf 'Built ECAI Desktop release: %s\n' "$release"
fi
