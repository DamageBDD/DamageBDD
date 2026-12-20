#!/usr/bin/env bash
# Real GTKGS first-frame callbacks and the packaged cover on a private X server.
set -euo pipefail
here=$(cd -- "$(dirname "$0")" && pwd -P)
erm=$(cd -- "$here/../.." && pwd -P)
src=$erm/packaging/desktop/pinephone/splash
bash "$here/console.sh"
lab=$(mktemp -d)
trap 'rm -rf -- "$lab"' EXIT
cd "$lab"
otp=$(erl -boot no_dot_erlang -noshell -eval 'io:format("~ts", [code:root_dir()]), halt().')
cc -std=c11 -Wall -Wextra -Werror "$src/artwork.c" -o artwork $(pkg-config --cflags --libs cairo)
./artwork
cc -std=c11 -Wall -Wextra -Werror '-DERM_LOGO="logo.png"' -DERM_COVER_MS=3000 \
    "$src/cover.c" -o cover $(pkg-config --cflags --libs cairo-xlib x11 xcb-composite x11-xcb xcb-screensaver)
# Link just the renderer paths used by this test, without running a BEAM node.
cc -Wall -Wextra -Werror -Wno-deprecated-declarations -ffunction-sections -fdata-sections \
    -Wl,--gc-sections -I"$erm/c_src/gtknode4" -I"$otp/usr/include" "$here/paint.c" \
    -o paint $(pkg-config --cflags --libs gtk4 x11 x11-xcb xcb-screensaver) -lm
GTK_A11Y=none GDK_BACKEND=x11 GSK_RENDERER=cairo GSETTINGS_BACKEND=memory \
    xvfb-run -a -s '-screen 0 720x1440x24 -nolisten tcp' ./paint
