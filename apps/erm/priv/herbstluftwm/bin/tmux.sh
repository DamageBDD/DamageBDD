#!/usr/bin/env bash
# Legacy entry point delegates to the same endpoint-aware terminal helper.
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
exec "$HERE/term.sh" "${1:-term1}"
