#!/usr/bin/env python3
"""Run ERM's reload against a private X11 server when the desktop tools exist."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ASSETS = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm'
TOOLS = ('Xvfb', 'xvfb-run', 'xauth', 'herbstluftwm', 'herbstclient', 'xterm')

# xvfb-run owns the X server and its authority file. Each client exits when the
# private display closes, including on failure.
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
loaded() { [[ -f "$HOME/loads" ]] && [[ $(wc -l < "$HOME/loads") -eq $1 ]]; }
has_window() {
    hc list_clients --tag="$1" --title | awk -v title="$2" '$2 == title {found=1} END {exit !found}'
}
open_window() { xterm -class "$1" -T "$2" -e sleep 120 & }

herbstluftwm --autostart "$HOME/config/autostart" &
wait_for loaded 1
hc use 2
hc unrule -F
open_window spotify existing
open_window term0 renamed-terminal
open_window Unmatched untouched
for title in existing renamed-terminal untouched; do wait_for has_window 2 "$title"; done

# The user override must win over ERM's desktop spotify -> 7 assignment.
echo 'hc rule class=spotify tag=6 monitor=0 switchtag=on focus=on' > "$XDG_CONFIG_HOME/herbstluftwm/local-post.sh"
for generation in 2 3; do
    hc reload
    wait_for loaded "$generation"
    has_window 6 existing
    has_window 4 renamed-terminal
    has_window 2 untouched
    [[ $(hc get_attr tags.focus.name) == 2 ]]
done

open_window spotify fresh
wait_for has_window 6 fresh
[[ $(hc get_attr tags.focus.name) == 6 ]]
'''


@unittest.skipUnless(all(shutil.which(tool) for tool in TOOLS),
                     'requires Xvfb, xvfb-run, xauth, herbstluftwm, herbstclient and xterm')
class RuleReloadX11Tests(unittest.TestCase):
    def test_reload_places_existing_clients_and_restores_new_window_rules(self):
        with tempfile.TemporaryDirectory(prefix='erm-reload-x11-') as tmp:
            root = Path(tmp)
            config = root / 'config'
            shutil.copytree(ASSETS, config)
            (root / '.config/herbstluftwm').mkdir(parents=True)
            for name in ('10-environment', '80-session'):
                (config / 'conf.d' / (name + '.sh')).write_text(':\n')
            (config / 'conf.d/90-services.sh').write_text('echo loaded >> "$HOME/loads"\n')
            (config / 'bin/display-layout').unlink()
            env = {'PATH': os.environ['PATH'], 'HOME': tmp, 'XDG_CONFIG_HOME': str(root / '.config'),
                   'ERM_HLWM_FIX_AUTH': '0', 'ERM_HLWM_PLATFORM': 'desktop', 'LANG': 'C'}
            log = root / 'session.log'
            with log.open('w') as stream:
                result = subprocess.run(['xvfb-run', '-a', 'bash', '-xc', SCENARIO],
                                        env=env, stdout=stream, stderr=subprocess.STDOUT, timeout=65)
            self.assertEqual(result.returncode, 0, log.read_text(errors='replace')[-6000:])


if __name__ == '__main__':
    unittest.main()
