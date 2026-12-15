#!/usr/bin/env python3
"""Exercise the registered F1 command on two private herbstluftwm monitors."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ASSETS = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm'
TOOLS = ('Xvfb', 'xvfb-run', 'xauth', 'herbstluftwm', 'herbstclient', 'xterm')
AUTOSTART = '''#!/usr/bin/env bash
hc() { herbstclient "$@"; }
exists() { return 1; }
TOUCH_MODE=0
source "$HLWM_CONFIG/conf.d/40-tags.sh"
source "$HLWM_CONFIG/conf.d/50-keybindings.sh"
touch "$HOME/ready"
'''
SCENARIO = r'''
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
herbstluftwm --autostart "$HOME/autostart" &
wait_for test -e "$HOME/ready"
hc set auto_detect_monitors false
hc set_monitors 600x600+0+0 600x600+600+0
hc set swap_monitors_to_get_tag false
hc add 'Browser work'
hc focus_monitor 0
hc use 'Browser work'
hc rule class=Floorp tag='Browser work' focus=on
xterm -class Floorp -T browser -e sleep 120 &
wait_for hc compare clients.focus.title = browser
hc focus_monitor 1
hc use 3
hc focus_monitor 0

# Read the binding from the running WM and invoke the exact spawn argv.
IFS=$'\t' read -r -a binding < <(hc list_keybinds | awk -F '\t' '$1 == "F1" {print}')
[[ ${binding[0]} == F1 && ${binding[1]} == spawn ]]
hc "${binding[@]:1}"
wait_for hc compare monitors.1.tag = 'Browser work'
hc compare monitors.focus.index = 1
hc compare clients.focus.title = browser
hc compare monitors.0.tag = 3
hc compare settings.swap_monitors_to_get_tag = false
'''


@unittest.skipUnless(all(shutil.which(tool) for tool in TOOLS),
                     'requires Xvfb, xvfb-run, xauth, herbstluftwm, herbstclient and xterm')
class BrowserF1X11Tests(unittest.TestCase):
    def test_f1_brings_secondary_browser_tag_to_primary(self):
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
                result = subprocess.run(['xvfb-run', '-a', 'bash', '-xc', SCENARIO],
                                        stdout=log, stderr=subprocess.STDOUT, env=env, timeout=40)
                log.seek(0)
                self.assertEqual(result.returncode, 0, log.read()[-6000:])


if __name__ == '__main__':
    unittest.main()
