#!/usr/bin/env bash
case ${1:-0} in
    primary|secondary)
        HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
        exec "$HERE/window-index" focus-terminal-tag "$@"
        ;;
esac
# Fall back safely when a portable device has fewer monitors.
herbstclient focus_monitor "${1:-0}" 2>/dev/null || herbstclient focus_monitor 0 || exit 1
exec herbstclient use "${2:-1}"
