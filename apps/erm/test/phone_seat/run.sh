#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
phone=$here/../../packaging/desktop/pinephone
bash "$here/peer.sh"
bash "$here/display.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
bash "$phone/splash/build.sh" "$tmp/pkg"
cp "$tmp/pkg/usr/share/plymouth/themes/erm-pinephone/logo.png" logo.png
cc -std=c11 -O2 -Wall -Wextra -Werror '-DERM_LOGO="logo.png"' \
    "$phone/splash/cover.c" -o cover $(pkg-config --cflags --libs cairo-xlib x11 xcb-composite x11-xcb xcb-screensaver)
cc -std=c11 -O2 -Wall -Wextra -Werror -I"$phone/seat" "$here/handoff.c" \
    -o handoff $(pkg-config --cflags --libs xext cairo-xlib x11)
xvfb-run -a -s '-screen 0 720x1440x24 -nolisten tcp -noreset' ./handoff
