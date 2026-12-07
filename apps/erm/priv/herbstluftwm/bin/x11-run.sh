#!/usr/bin/env bash
# Launch a command from an old terminal/tmux pane with validated credentials.
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
exec "$HERE/x11-env" run -- "$@"
