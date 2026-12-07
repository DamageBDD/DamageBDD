#!/usr/bin/env bash
if command -v flameshot >/dev/null 2>&1; then exec flameshot gui; fi
pictures=${XDG_PICTURES_DIR:-$HOME/Pictures}
mkdir -p -- "$pictures" || exit 1
exec maim -s "$pictures/screenshot-$(date +%F-%H%M%S).png"
