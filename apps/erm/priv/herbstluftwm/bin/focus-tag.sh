#!/usr/bin/env bash
# Fall back safely when a portable device has fewer monitors.
herbstclient focus_monitor "${1:-0}" 2>/dev/null || herbstclient focus_monitor 0 || exit 1
exec herbstclient use "${2:-1}"
