#!/usr/bin/env bash
# Compatibility with eval "$(fix-x11-auth-env.sh)". Only exports go to stdout.
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
exec "$HERE/x11-env" apply --shell "$@"
