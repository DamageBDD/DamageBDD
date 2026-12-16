#!/bin/sh
set -eu
controls_here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
controls_native=$(CDPATH= cd -- "$controls_here/../../c_src/gtknode4" && pwd)
if ! pkg-config --exists gtk4; then
    echo "GTK4 development files are required for native control tests." >&2
    exit 77
fi
controls_erl_root=${ERL_ROOT:-$("${ERL:-erl}" +S 1:1 -noshell -eval 'io:format("~s", [code:root_dir()]), halt().')}
controls_tmp=$(mktemp -d)
trap 'rm -rf "$controls_tmp"' EXIT HUP INT TERM
# pkg-config supplies compiler flags, intentionally word-split here.
${CC:-cc} -std=gnu11 -O1 -Wall -Wextra \
    $(pkg-config --cflags gtk4) -I"$controls_erl_root/usr/include" \
    "$controls_here/button_test.c" "$controls_native/gtknode4_motion.c" \
    $(pkg-config --libs gtk4) $(pkg-config --silence-errors --libs x11 || true) \
    -L"$controls_erl_root/usr/lib" -lei -pthread -lm -o "$controls_tmp/button-test"
export G_DEBUG=fatal-criticals GTK_A11Y=test
export ERM_CONTROLS_TEST_CSS="$controls_here/../../priv/erm_mpv/themes/listening.css"
if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ] && command -v xvfb-run >/dev/null 2>&1; then
    xvfb-run -a "$controls_tmp/button-test"
else
    "$controls_tmp/button-test"
fi
