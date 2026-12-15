#!/usr/bin/env python3
"""Exercise real X11 terminal placement and shortcuts on two private WM monitors."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ASSETS = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm'
TOOLS = ('Xvfb', 'xvfb-run', 'xauth', 'herbstluftwm', 'herbstclient', 'xterm')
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
loaded() { [[ -f $HOME/loads ]] && [[ $(wc -l < "$HOME/loads") -eq $1 ]]; }
has_window() { hc list_clients --tag="$1" --title | awk -v t="$2" '$2 == t {seen=1} END {exit !seen}'; }
shortcut() {
    local -a binding
    IFS=$'\t' read -r -a binding < <(hc list_keybinds | awk -F '\t' -v k="$1" '$1 == k {print}')
    [[ ${binding[0]} == "$1" && ${binding[1]} == spawn ]]
    hc "${binding[@]:1}"
}
herbstluftwm --autostart "$HOME/config/autostart" &
wait_for loaded 1
# Launch from a third tag, with both the older named instance and current class.
hc focus_monitor 0
hc use 7
xterm -class XTerm -name term0 -T system -e sleep 120 &
wait_for has_window 4 system
hc compare monitors.0.tag = 4
hc focus_monitor 1
hc use 8
xterm -class term1 -name term1 -T dev -e sleep 120 &
wait_for has_window 1 dev
hc compare monitors.1.tag = 1

hc use 2
xterm -class Floorp -T browser -e sleep 120 &
wait_for has_window 2 browser
hc reload
wait_for loaded 2
hc compare monitors.1.tag = 2
hc compare monitors.0.tag = 4
shortcut F11
wait_for hc compare clients.focus.title = system
hc compare monitors.focus.index = 0
shortcut F12
wait_for hc compare clients.focus.title = dev
hc compare monitors.focus.index = 1
hc compare monitors.1.tag = 1
hc compare monitors.0.tag = 4
'''


@unittest.skipUnless(all(shutil.which(tool) for tool in TOOLS), 'requires Xvfb, herbstluftwm, and xterm')
class TerminalX11Tests(unittest.TestCase):
    def test_reload_and_role_shortcuts_on_two_monitors(self):
        with tempfile.TemporaryDirectory(prefix='erm-terminal-roles-') as tmp:
            root = Path(tmp)
            config = root / 'config'
            shutil.copytree(ASSETS, config)
            for name in ('10-environment', '80-session'):
                (config / 'conf.d' / (name + '.sh')).write_text(':\n')
            (config / 'conf.d/90-services.sh').write_text('echo loaded >> "$HOME/loads"\n')
            # Xvfb exposes one output. Substitute hardware discovery only.
            (root / 'xrandr').write_text("#!/bin/sh\necho 'DP-5 connected 600x600+0+0'\n"
                                         "echo 'DP-0 connected primary 600x600+600+0'\n")
            (root / 'herbstclient').write_text(
                '#!/bin/sh\nif [ "$1" = detect_monitors ]; then\n'
                '    "$REAL_HC" compare monitors.count = 2 && exit 0\n'
                '    exec "$REAL_HC" set_monitors 600x600+0+0 600x600+600+0\n'
                'fi\nexec "$REAL_HC" "$@"\n')
            for name in ('xrandr', 'herbstclient'):
                (root / name).chmod(0o700)
            env = {'HOME': tmp, 'XDG_RUNTIME_DIR': tmp, 'LANG': 'C',
                   'REAL_HC': shutil.which('herbstclient'), 'PATH': tmp + os.pathsep + os.environ['PATH'],
                   'ERM_HLWM_FIX_AUTH': '0', 'ERM_HLWM_PLATFORM': 'desktop', 'ERM_MEDIA_ON_HOTLOTUS': '0',
                   'ERM_HLWM_DISPLAY_PROFILE': 'keep'}
            with (root / 'session.log').open('w+') as log:
                result = subprocess.run(['xvfb-run', '-a', 'bash', '-xc', SCENARIO],
                                        stdout=log, stderr=subprocess.STDOUT, env=env, timeout=65)
                log.seek(0)
                self.assertEqual(result.returncode, 0, log.read()[-6000:])


if __name__ == '__main__':
    unittest.main()
