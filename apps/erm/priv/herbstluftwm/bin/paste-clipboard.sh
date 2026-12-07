#!/usr/bin/env bash
# -- protects clipboard text beginning with '-' from option parsing.
clip=$(xclip -selection clipboard -o 2>/dev/null) || exit 1
[[ -n $clip ]] || exit 0
exec xdotool type --clearmodifiers -- "$clip"
