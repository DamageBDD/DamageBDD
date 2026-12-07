#!/usr/bin/env bash
args=(-show drun -show-icons)
if [[ ${1:-0} == 1 ]]; then
    args+=(-font 'Noto Sans 22' -theme-str 'window { width: 82%; height: 74%; } listview { lines: 8; } element { padding: 18px; } element-icon { size: 42px; } inputbar { padding: 18px; }')
else
    args+=(-font 'Noto Sans 14')
fi
exec rofi "${args[@]}"
