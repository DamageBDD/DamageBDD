#!/bin/sh
# Exercise GTK directly, without creating a real greetd or PAM session.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT HUP INT TERM
${CC:-cc} -std=gnu11 -Wall -Wextra -Werror "$here/detection.c" -o "$tmp/detection"
"$tmp/detection"
echo 'DM keyboard detection and policy passed.'
${CC:-cc} -std=gnu11 -Wall -Wextra -Werror "$here/layout.c" -o "$tmp/layout"
"$tmp/layout"
echo 'DM fullscreen geometry and slide checks passed.'
${CC:-cc} -std=c17 -O2 -Wall -Wextra -Werror "$here/area.c" -o "$tmp/area"
"$tmp/area"
echo 'Application keyboard monitor and viewport checks passed.'
if ! command -v erlc >/dev/null; then
    echo 'Install Erlang development files first.' >&2
    exit 77
fi
root=$(erl +S 1:1 -noshell -eval 'io:format("~s",[code:root_dir()]),halt().')
erlc -Werror -o "$tmp" "$app/src/erm_virtual_keyboard.erl"
erl +S 1:1 -noshell -pa "$tmp" -eval '
    M = erm_virtual_keyboard,
    false = M:enabled(),
    [{input_purpose,digits}] = M:options(numeric),
    [{secret,true},{input_purpose,pin}] = M:options(pin),
    {error,keyboard_unavailable} = M:set_mode(unavailable, symbols),
    [] = M:port_env([]),
    ok = application:set_env(erm,virtual_keyboard,true),
    [{"ERM_VIRTUAL_KEYBOARD","1"}] = M:port_env([]),
    Off = [{"ERM_VIRTUAL_KEYBOARD","0"}],
    Off = M:port_env(Off),
    ok = application:set_env(erm,virtual_keyboard,false),
    Off = M:port_env([]),
    halt().'
if ! pkg-config --exists gtk4; then
    echo 'Install GTK4 development files to run the native UI tests.' >&2
    exit 77
fi
# Include the production translation units, including the real event handlers.
${CC:-cc} -std=gnu11 -Wall -Wextra -Werror -Wno-deprecated-declarations \
    $(pkg-config --cflags gtk4) -I"$root/usr/include" "$here/keyboard.c" \
    "$app/c_src/gtknode4/gtknode4_motion.c" $(pkg-config --libs gtk4) \
    $(pkg-config --silence-errors --libs x11 || true) -L"$root/usr/lib" -lei -pthread -lm \
    -o "$tmp/keyboard"
${CC:-cc} -std=gnu11 -Wall -Wextra -Werror $(pkg-config --cflags gtk4) \
    "$here/prompt.c" $(pkg-config --libs gtk4) -o "$tmp/prompt"
export GTK_A11Y=none GSK_RENDERER=cairo GSETTINGS_BACKEND=memory G_DEBUG=fatal-criticals
export ERM_VIRTUAL_KEYBOARD=1 GDK_SCALE=1
export ERM_TEST_INPUT="$tmp/input"
mkdir -p "$ERM_TEST_INPUT/event0/device/capabilities" "$ERM_TEST_INPUT/event0/device/id"
printf 'fffffffffffffffe\n' > "$ERM_TEST_INPUT/event0/device/capabilities/key"
printf '0003\n' > "$ERM_TEST_INPUT/event0/device/id/bustype"
if command -v xvfb-run >/dev/null; then
    export GDK_BACKEND=x11 ERM_TEST_BARE_X=1
    xvfb-run -a -s '-screen 0 360x640x24' sh -ec '"$1" && "$2"' sh "$tmp/keyboard" "$tmp/prompt"
    xvfb-run -a -s '-screen 0 360x640x24' "$tmp/keyboard" --controls
    xvfb-run -a -s '-screen 0 360x640x24' "$tmp/keyboard" --hardware
    for size in 640x360 800x1280 1366x768; do
        xvfb-run -a -s "-screen 0 ${size}x24" sh -ec \
            '"$1" --dock-only && "$2" --layout-only' sh "$tmp/keyboard" "$tmp/prompt"
    done
    GDK_SCALE=2 xvfb-run -a -s '-screen 0 720x1440x24' sh -ec \
        '"$1" --dock-only && "$2" --layout-only' sh "$tmp/keyboard" "$tmp/prompt"
elif [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
    "$tmp/keyboard"
    "$tmp/prompt"
else
    echo 'A display or xvfb-run is required.' >&2
    exit 77
fi
echo 'GTKGS and private prompt tests passed.'
