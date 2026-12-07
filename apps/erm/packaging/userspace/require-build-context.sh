#!/bin/sh
set -eu
if [ "${1:-}" = reject-tar ]; then
    echo 'Use apps/erm/packaging/userspace/build.sh tar so desktop staging runs before archiving.' >&2
    exit 1
fi
if [ "${ERM_USERSPACE_BUILD:-}" != 1 ] || [ "${ERM_USERSPACE_CONFIG_READY:-}" != 1 ]; then
    echo 'ERM standalone builds must use apps/erm/packaging/userspace/build.sh [release|tar|pkg --target arch|deb|rpm]' >&2
    exit 1
fi
