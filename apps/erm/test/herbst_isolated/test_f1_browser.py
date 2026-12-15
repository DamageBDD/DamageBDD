#!/usr/bin/env python3
"""Check ERM's F1 binding and browser routing without a desktop session."""
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ASSETS = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm'
INDEX = ASSETS / 'bin/window-index'
loader = SourceFileLoader('erm_f1_window_index', str(INDEX))
index = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(index)


class BrowserShortcutTests(unittest.TestCase):
    def test_registered_binding_invokes_browser_lookup_on_desktop_and_touch(self):
        script = r'''
            hc() { if [[ $1 == keybind && $2 == F1 ]]; then printf '%s\0' "$@"; fi; }
            exists() { return 1; }
            source "$1/conf.d/40-tags.sh"
            source "$1/conf.d/50-keybindings.sh"
        '''
        for touch, fallback in [('0', '2'), ('1', 'web')]:
            with self.subTest(touch=touch):
                env = dict(os.environ, TOUCH_MODE=touch, HLWM_BIN=str(INDEX.parent))
                result = subprocess.run(['bash', '-c', script, 'f1-test', str(ASSETS)],
                                        env=env, check=True, capture_output=True, text=True)
                self.assertEqual(result.stdout.split('\0')[:-1],
                                 ['keybind', 'F1', 'spawn', str(INDEX), 'focus-browser', fallback])

    def test_primary_monitor_matches_geometry_and_falls_back_to_zero(self):
        monitors = ('0: 1920x1080+0+0 with tag "2" [FOCUS]\n'
                    '1: 2560x1440+1920+0 with tag "work"\n')
        with tempfile.TemporaryDirectory() as tmp:
            xrandr = Path(tmp) / 'xrandr'
            xrandr.write_text('#!/bin/sh\nprintf "%s\\n" "$TEST_RANDR"\n')
            xrandr.chmod(0o755)
            for output, layout, expected in [
                ('DP-0 connected primary 2560x1440+1920+0', monitors, '1'),
                ('DP-0 connected primary 800x600+0+0', monitors.splitlines()[0], '0'),
                ('DP-0 connected 2560x1440+1920+0', monitors, '0'),
            ]:
                with self.subTest(output=output), patch.dict(os.environ, {
                        'DISPLAY': ':94', 'XDG_SESSION_TYPE': 'x11', 'TEST_RANDR': output,
                        'PATH': tmp + os.pathsep + os.environ['PATH'],
                }), patch.object(index, 'hc', return_value=layout):
                    self.assertEqual(index.primary_monitor(), expected)

    def choose(self, windows, *, current='', visible='work', fallback='2', after_close=None):
        states = [{'windows': windows, 'current': current}]
        if after_close is not None:
            states.append({'windows': after_close, 'current': ''})
        def attr(*args):
            return visible if args == ('get_attr', 'monitors.1.tag') else ''
        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(index, 'runtime_dir', return_value=Path(tmp)), \
                patch.object(index, 'primary_monitor', return_value='1'), \
                patch.object(index, 'hc', side_effect=attr), \
                patch.object(index, 'snapshot', side_effect=states) as snapshot, \
                patch.object(index, 'show_tag_on_monitor') as show:
            if after_close is not None:
                show.side_effect = [RuntimeError('client closed'), None]
            index.focus_browser(fallback)
        self.assertEqual(snapshot.call_count, len(states))
        self.assertEqual(show.call_count, len(states))
        return show.call_args.args

    def test_hidden_browser_found_without_tab_extension(self):
        windows = [
            {'id': '0x21', 'class': 'Zenity', 'tag': 'work', 'rank': 9},
            {'id': '0x32', 'class': 'Floorp', 'tag': 'personal web', 'rank': 3},
        ]
        self.assertEqual(self.choose(windows, current='0x21'), ('1', '2', '0x32'))

    def test_prefers_visible_primary_browser_then_browser_tag_then_mru(self):
        windows = [
            {'id': '0x1', 'class': 'Firefox', 'tag': 'work', 'rank': 1},
            {'id': '0x2', 'class': 'Chromium', 'tag': '2', 'rank': 2},
            {'id': '0x3', 'class': 'Brave-browser', 'tag': 'misc', 'rank': 3},
            {'id': '0x4', 'class': 'Vivaldi', 'tag': 'dev', 'rank': 4},
        ]
        self.assertEqual(self.choose(windows)[2], '0x1')
        self.assertEqual(self.choose(windows[1:])[2], '0x2')
        self.assertEqual(self.choose(windows[2:])[2], '0x4')

    def test_nonbrowser_dialog_leaves_touch_shortcut_as_web_tag(self):
        windows = [{'id': '0xa', 'class': 'Zenity', 'title': 'Firefox',
                    'tag': 'files', 'rank': 10}]
        result = self.choose(windows, current='0xa', fallback='web')
        self.assertEqual(result, ('1', 'web', None))

    def test_closed_browser_is_replaced_from_fresh_window_list(self):
        closed = {'id': '0x1', 'class': 'Chromium', 'tag': 'work', 'rank': 3}
        other = {'id': '0x2', 'class': 'Floorp', 'tag': 'reading', 'rank': 2}
        self.assertEqual(self.choose([closed, other], after_close=[other]), ('1', '2', '0x2'))

    def test_visible_tag_swap_uses_live_client_tag_and_restores_native_setting(self):
        with patch.object(index, 'hc') as wm:
            index.show_tag_on_monitor('1', 'web', '0x32')
        wm.assert_called_once()
        args = wm.call_args.args
        self.assertNotIn('web', args)
        swap = 'settings.swap_monitors_to_get_tag'
        old = args[args.index(swap) - 1]
        enable = args.index('set_attr')
        restore = args.index('set_attr', enable + 1)
        self.assertEqual(args[enable:enable + 3], ('set_attr', swap, 'true'))
        self.assertEqual(args[restore:restore + 3], ('set_attr', swap, old))
        self.assertIn('clients.0x32.tag', args[enable:args.index('use')])
        self.assertLess(args.index('use'), restore)
        self.assertIn('monitors.focus.tag', args[restore:args.index('jumpto')])
        self.assertEqual(args[-2:], ('jumpto', '0x32'))


if __name__ == '__main__':
    unittest.main()
