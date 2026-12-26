"""Opt in with ERM_MENU_TEST_X11=1 after building ERM and gtknode4."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


APP = Path(__file__).resolve().parents[2]
BUILD = APP.parents[1] / "_build/default/lib/erm"
TOOLS = ("Xvfb", "xvfb-run", "xauth", "herbstluftwm", "herbstclient", "xmessage", "xdotool",
         "xclip", "cksum", "erl", "epmd", "xprop")
SCENARIO = r'''
set -eu
hc() { herbstclient "$@"; }
exists() { [[ $1 == xclip || $1 == xdotool ]]; }
wait_for() {
    for ((i=0; i<100; i++)); do
        if "$@" 2>/dev/null; then return 0; fi
        sleep .05
    done
    echo "Timed out waiting for $*" >&2
    return 1
}
picker() {
    xdotool key "$1"
    wait_for hc compare clients.focus.class = erm_menu
    hc compare clients.focus.floating = true
    test "$(hc get_attr "clients.$beta.content_geometry")" = "$geometry"
    if [[ -n ${owner:-} ]]; then
        [[ $(hc get_attr clients.focus.instance) == "erm-menu-$owner-"* ]]
    fi
}
ready() { [[ $(hc get_attr my_erm_menu) =~ ^[0-9]+$ ]]; }

herbstluftwm -c /bin/true &
wait_for hc version
TOUCH_MODE=0 ERM_TERM_FONT=fixture
source "$HLWM_BIN/../conf.d/40-tags.sh"
source "$HLWM_BIN/../conf.d/50-keybindings.sh"
source "$HLWM_BIN/../conf.d/60-rules.sh" || exit 1
# Simulate stale rules and start with a tiled client. A delayed correction
# would resize it and potentially send the first keys into the wrong client.
hc unrule -F
hc rule focus=on
hc rule class=erm_menu floating=off focus=off
xmessage -title Alpha Alpha &
wait_for hc compare clients.focus.title = Alpha
xmessage -title Beta Beta &
wait_for hc compare clients.focus.title = Beta
hc compare clients.focus.floating = false
beta=$(hc get_attr clients.focus.winid)
geometry=$(hc get_attr clients.focus.content_geometry)

# The display keyboard has its own X11 window. It must never steal keyboard
# focus from the picker, which cancels on a genuine focus change.
keyboard_ready() {
    local picker dock_owner
    hc compare clients.focus.class = erm_menu || return 1
    picker=$(hc get_attr clients.focus.winid)
    keyboard=$(xdotool search --onlyvisible --name '^ERM Keyboard$') || return 1
    [[ $keyboard =~ ^[0-9]+$ ]] || return 1
    dock_owner=$(xprop -id "$keyboard" _ERM_VIRTUAL_KEYBOARD | awk '/\(WINDOW\)/ {print $NF}')
    [[ $dock_owner =~ ^0x[0-9a-fA-F]+$ ]] || return 1
    (( dock_owner == picker )) || return 1
    read -r kb_width kb_height < <(xdotool getwindowgeometry --shell "$keyboard" |
        awk -F= '/^WIDTH=/ {w=$2} /^HEIGHT=/ {h=$2} END {print w,h}')
    (( kb_width == screen_width && kb_height >= 150 ))
}

read -r screen_width screen_height < <(xdotool getdisplaygeometry)
ERM_VIRTUAL_KEYBOARD=1 "$HLWM_BIN/erm-menu" apps &
menu_pid=$!
wait_for keyboard_ready
xdotool key Escape
wait "$menu_pid" || test $? = 1
wait_for hc compare clients.focus.title = Beta

# Select the second item with a virtual q and the bottom-row Enter key.
# Both keys must go through the focused GTK entry. No synthetic key event
# or physical Return is sent to the picker in this case.
printf '%s\0meta\037\037detail\037Editor\n' Other Query > "$HOME/picker-rows"
ERM_VIRTUAL_KEYBOARD=1 ERM_LAYOUT_PROFILE=pinephone "$HLWM_BIN/erm-menu" windows \
    < "$HOME/picker-rows" > "$HOME/selected" &
menu_pid=$!
wait_for keyboard_ready
xdotool mousemove --window "$keyboard" "$((kb_width / 20))" "$((kb_height * 37 / 100))" click 1
hc compare clients.focus.class = erm_menu
xdotool mousemove --window "$keyboard" "$((kb_width * 3 / 4))" "$((kb_height * 9 / 10))" click 1
wait "$menu_pid"
test "$(cat "$HOME/selected")" = 1
wait_for hc compare clients.focus.title = Beta

# Exercise server keycode lookup, passive grabs and the native Shift mask.
printf '%s\n' zero one two three four five > "$HOME/rows"
"$HLWM_BIN/erm-menu" index < "$HOME/rows" > "$HOME/selected" &
menu_pid=$!
wait_for hc compare clients.focus.class = erm_menu
hc compare clients.focus.floating = true
test "$(hc get_attr "clients.$beta.content_geometry")" = "$geometry"
xdotool key --delay 55 Down Down Tab Shift+Tab Shift+Tab Return
wait "$menu_pid"
test "$(cat "$HOME/selected")" = 1
wait_for hc compare clients.focus.title = Beta

# The provider can have another tag first. Arrow keys skip the separator
# and Return still selects the original provider index.
printf '%s\0meta\037\037detail\037Editor\037tag\037%s\n' \
    Remote 2 Local 1 Another 1 > "$HOME/windows"
"$HLWM_BIN/erm-menu" windows < "$HOME/windows" > "$HOME/selected" &
menu_pid=$!
wait_for hc compare clients.focus.class = erm_menu
xdotool key --delay 55 Down Down Return
wait "$menu_pid"
test "$(cat "$HOME/selected")" = 0
wait_for hc compare clients.focus.title = Beta

"$HLWM_BIN/erm-menu" start
wait_for ready
owner=$(hc get_attr my_erm_menu)

# The actual MRU protocol contains a Unicode em dash and a NUL metadata separator.
picker Super_L+Escape
xdotool type alpha
xdotool key Return
wait_for hc compare clients.focus.title = Alpha
picker Super_L+Control_L+Escape
xdotool key Escape
wait_for hc compare clients.focus.title = Alpha

mkdir -m 700 "$PASSWORD_STORE_DIR"
touch "$PASSWORD_STORE_DIR/demo.gpg"
picker Super_L+Shift_L+p
before=$(hc get_attr clients.focus.winid)
xdotool key Super_L+Shift_L+p
test "$(hc get_attr clients.focus.winid)" = "$before"
xdotool key Escape
wait_for hc compare clients.focus.title = Alpha

cache="$CM_DIR/clipmenu.6.$USER"
mkdir -m 700 "$cache"
clip="$cache/$(printf 'test clip\n' | cksum)"
printf 'test clip\nmore lines\n' > "$clip"
printf '1760000000000000000 test clip\n' > "$cache/line_cache"
picker Super_L+Control_L+v
xdotool key Return
restored() { xclip -selection clipboard -o > "$HOME/output" && cmp -s "$HOME/output" "$clip"; }
wait_for restored
wait_for hc compare clients.focus.title = Alpha

# A reload retires the old process. Shortcuts still work without a listener.
hc emit_hook reload
wait_for hc compare my_erm_menu = off
owner=
picker Super_L+Escape
xdotool key Escape
wait_for hc compare clients.focus.title = Alpha
"$HLWM_BIN/erm-menu" start
wait_for ready
owner=$(hc get_attr my_erm_menu)
picker Super_L+Delete
hc emit_hook reload
wait_for hc compare my_erm_menu = off
wait_for hc compare clients.focus.title = Alpha
'''


@unittest.skipUnless(os.environ.get("ERM_MENU_TEST_X11") == "1", "requires ERM_MENU_TEST_X11=1")
@unittest.skipUnless(all(shutil.which(tool) for tool in TOOLS), "requires " + ", ".join(TOOLS))
class MenuX11Tests(unittest.TestCase):
    def test_registered_keys_restore_focus_and_clipboard_in_private_display(self):
        self.assertTrue((BUILD / "ebin/erm_menu.beam").is_file(), "compile the default profile first")
        self.assertTrue(os.access(BUILD / "priv/bin/gtknode4", os.X_OK), "build the GTKGS renderer first")
        with tempfile.TemporaryDirectory(prefix="erm-menu-x11-") as tmp:
            env = {"PATH": os.environ["PATH"], "HOME": tmp, "XDG_RUNTIME_DIR": tmp,
                   "CM_DIR": tmp, "USER": "fixture", "PASSWORD_STORE_DIR": tmp + "/store",
                   "LANG": "C.UTF-8", "HLWM_BIN": str(APP / "priv/herbstluftwm/bin"),
                   "GDK_BACKEND": "x11", "GSK_RENDERER": "cairo", "GTK_A11Y": "none",
                   "ERM_VIRTUAL_KEYBOARD": "0"}
            if "LD_LIBRARY_PATH" in os.environ:
                env["LD_LIBRARY_PATH"] = os.environ["LD_LIBRARY_PATH"]
            with (Path(tmp) / "wm.log").open("w+") as log:
                result = subprocess.run(["xvfb-run", "-a", "bash", "-c", SCENARIO], env=env,
                                        stdout=log, stderr=subprocess.STDOUT, timeout=50)
                log.seek(0)
                self.assertEqual(result.returncode, 0, log.read()[-4000:])


if __name__ == "__main__":
    unittest.main()
