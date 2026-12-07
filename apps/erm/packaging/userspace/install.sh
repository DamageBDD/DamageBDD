#!/bin/sh
# Shared setup for a prepared standalone tar release or native package.
set -eu
script=$(readlink -f -- "$0")
release=$(CDPATH= cd -- "$(dirname -- "$script")/../.." && pwd -P)
setup=$release/bin/erm-setup
if [ ! -x "$setup" ]; then
    # Also retain the source-tree invocation with an explicit release path.
    setup=$(dirname -- "$script")/../desktop/erm-setup
fi
exec "$setup" install "$@"
