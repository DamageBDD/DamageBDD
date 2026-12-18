#!/usr/bin/env python3
"""Exercise the primary monitor shortcuts on two private herbstluftwm monitors."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ASSETS = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm'
TOOLS = ('Xvfb', 'xvfb-run', 'xauth', 'herbstluftwm', 'herbstclient', 'xmessage', 'xdotool')
AUTOSTART = '''#!/usr/bin/env bash
# Xvfb exposes one output. Substitute two logical monitors for detection.
hc() {
    if [[ $1 == detect_monitors ]]; then herbstclient set_monitors 600x600+0+0 600x600+600+0
    else herbstclient "$@"; fi
}
exists() { [[ $1 == python3 ]]; }
TOUCH_MODE=0
hc set auto_detect_monitors false
hc set swap_monitors_to_get_tag false
source "$HLWM_CONFIG/conf.d/40-tags.sh"
source "$HLWM_CONFIG/conf.d/50-keybindings.sh"
source "$HLWM_CONFIG/conf.d/70-monitors.sh"
touch "$HOME/ready"
'''
SESSION = r'''
set -eu
hc() { herbstclient "$@"; }
wait_for() {
    for ((i=0; i<100; i++)); do
        if "$@"; then return 0; fi
        sleep 0.1
    done
    echo "Timed out waiting for $*" >&2
    return 1
}
window() {
    xmessage -title "$2" "$2" &
    wait_for hc compare clients.focus.title = "$2"
    xdotool set_window --class "$1" "$(hc get_attr clients.focus.winid)"
    wait_for hc compare clients.focus.class = "$1"
}
herbstluftwm --autostart "$HOME/autostart" &
wait_for test -e "$HOME/ready"
hc rule focus=on
'''
F1 = r'''
hc focus_monitor 1
hc use 3
window Firefox elsewhere
xdotool key F1
wait_for hc compare monitors.1.tag = 2
hc compare tags.focus.client_count = 0

# Preserve the second browser when bringing a visible tag to the primary.
hc use 3
hc focus_monitor 0
hc use 2
window Floorp first
window Firefox second
xdotool key F1
wait_for hc compare monitors.1.tag = 2
hc compare monitors.focus.index = 1
hc compare clients.focus.title = second
hc compare monitors.0.tag = 3
hc compare settings.swap_monitors_to_get_tag = false

# Returning to a hidden tag and pressing F1 again must keep its selection,
# even when a non-browser is selected and other browsers exist.
for title in second editor; do
    if [[ $title == editor ]]; then window Emacs editor; fi
    hc use 1
    xdotool key F1 F1
    wait_for hc compare tags.focus.name = 2
    hc compare clients.focus.title = "$title"
done
'''

SHOW_DESKTOP = r'''
press() {
    xdotool key super+ctrl+d
    wait_for hc compare monitors.1.tag = "$1"
    hc compare monitors.focus.index = 1
    hc compare monitors.0.tag = 1
}
hc focus_monitor 1
hc use 7
window Emacs editor
hc focus_monitor 0
press desk
hc compare tags.focus.client_count = 0
hc focus_monitor 0
press 7
hc compare clients.focus.title = editor

# Launching an application from the desktop must not move or hide it
# permanently. Keep it on its own tag and show an empty one next time.
press desk
window Xmessage launched
press 7
hc set swap_monitors_to_get_tag true
press desk-2
hc compare tags.by-name.desk.client_count = 1
hc compare tags.focus.client_count = 0
press 7
hc compare settings.swap_monitors_to_get_tag = true
hc compare clients.focus.title = editor

# If the previous workspace has become visible elsewhere, do not swap it.
press desk-2
hc focus_monitor 0
hc use 7
xdotool key super+ctrl+d
hc compare monitors.0.tag = 7
hc compare monitors.1.tag = desk-2
hc compare settings.swap_monitors_to_get_tag = true
'''


@unittest.skipUnless(all(shutil.which(tool) for tool in TOOLS),
                     'requires ' + ', '.join(TOOLS))
class PrimaryShortcutX11Tests(unittest.TestCase):
    def test_f1_shows_tag_two_with_its_own_selection(self):
        self.run_session(F1)

    def test_desktop_toggle_uses_primary_history_and_preserves_other_monitors(self):
        self.run_session(SHOW_DESKTOP)

    def run_session(self, scenario):
        with tempfile.TemporaryDirectory(prefix='erm-f1-x11-') as tmp:
            root = Path(tmp)
            (root / 'autostart').write_text(AUTOSTART)
            (root / 'autostart').chmod(0o700)
            # Xvfb has one physical output. Give the actual display-layout
            # helper RandR data matching the two logical monitors above.
            (root / 'xrandr').write_text("#!/bin/sh\n"
                                         "echo 'DP-1 connected 600x600+0+0'\n"
                                         "echo 'DP-0 connected primary 600x600+600+0'\n")
            (root / 'xrandr').chmod(0o700)
            env = {'HOME': tmp, 'XDG_RUNTIME_DIR': tmp, 'LANG': 'C',
                   'PATH': tmp + os.pathsep + os.environ['PATH'],
                   'HLWM_CONFIG': str(ASSETS), 'HLWM_BIN': str(ASSETS / 'bin')}
            with (root / 'session.log').open('w+') as log:
                result = subprocess.run(['xvfb-run', '-a', 'bash', '-xc', SESSION + scenario],
                                        stdout=log, stderr=subprocess.STDOUT, env=env, timeout=40)
                log.seek(0)
                self.assertEqual(result.returncode, 0, log.read()[-6000:])


if __name__ == '__main__':
    unittest.main()
