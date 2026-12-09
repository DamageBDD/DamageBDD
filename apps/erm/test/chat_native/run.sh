#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
native=$(CDPATH= cd -- "$here/../../c_src/gtknode4" && pwd)
if ! pkg-config --exists gtk4; then
    echo "GTK4 development files are required for native chat tests." >&2
    exit 77
fi
if ! command -v erl >/dev/null 2>&1; then
    echo "Erlang and its ei development library are required." >&2
    exit 77
fi
chat_erl_root=$(erl +S 1:1 -noshell -eval 'io:format("~s", [code:root_dir()]), halt().')
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
# pkg-config returns compiler flags, intentionally word-split here.
${CC:-cc} -std=gnu11 -O1 -Wall -Wextra \
    $(pkg-config --cflags gtk4) -I"$chat_erl_root/usr/include" \
    "$here/chat_widgets_test.c" "$native/gtknode4_motion.c" \
    $(pkg-config --libs gtk4) $(pkg-config --silence-errors --libs x11 || true) \
    -L"$chat_erl_root/usr/lib" -lei -pthread -lm -o "$tmp/chat-widgets-test"
export G_DEBUG=fatal-criticals
export GTK_A11Y=none
export ERM_CHAT_TEST_CSS="$here/../../priv/chat/chat.css"
if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ] && command -v xvfb-run >/dev/null 2>&1; then
    xvfb-run -a "$tmp/chat-widgets-test"
else
    "$tmp/chat-widgets-test"
fi
