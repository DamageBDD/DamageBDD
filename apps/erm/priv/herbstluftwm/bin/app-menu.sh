#!/usr/bin/env bash
# Compatibility entry point for existing launchers and user bindings.
export ERM_MENU_TOUCH=${1:-${ERM_MENU_TOUCH:-0}}
exec "$(dirname -- "$0")/erm-menu" apps
