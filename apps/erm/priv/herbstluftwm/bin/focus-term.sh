#!/usr/bin/env bash
MON=${1:-0}; TAG=${2:-1}; NAME=${3:-term}
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
# The shared launcher searches every tag by stable WM_CLASS identity and
# serializes the lookup/launch with runtime requests for the same workspace.
exec "$HERE/term.sh" --focus "$MON" "$TAG" "$NAME"
