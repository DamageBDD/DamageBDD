#!/bin/sh
# Compatibility entry; every standalone ERM build now includes desktop assets.
set -eu
script=$(readlink -f -- "$0")
if [ "${1:-}" = pinephone ]; then
    shift
    exec bash "$(dirname -- "$script")/pinephone/build.sh" "$@"
fi
root=$(CDPATH= cd -- "$(dirname -- "$script")/../../../.." && pwd -P)
exec "$root/apps/erm/packaging/userspace/build.sh" "$@"
