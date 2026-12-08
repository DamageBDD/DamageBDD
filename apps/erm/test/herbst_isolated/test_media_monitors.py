#!/usr/bin/env python3
"""Exercise media role selection through the shipped sourced WM modules."""
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


APP = Path(__file__).resolve().parents[2]
ASSETS = (APP / 'priv/herbstluftwm', APP.parents[1] / 'herbstluftwm')
RECTANGLE = '1920x1080+5560+0'
ROLE = RECTANGLE + ':0:5'


class MediaMonitorTests(unittest.TestCase):
    def run_modules(self, assets, *, rectangle=RECTANGLE, previous='', touch=0,
                    enabled='1', fail_rule=False):
        with tempfile.TemporaryDirectory(prefix='erm-media-monitors-') as tmp:
            root = Path(tmp)
            commands = root / 'commands.jsonl'
            for name in ('python3',):
                (root / name).symlink_to(sys.executable)
            fixture = '''
import json, os, sys
name = os.path.basename(sys.argv[0])
args = sys.argv[1:]
with open(os.environ['ERM_TEST_LOG'], 'a') as stream:
    stream.write(json.dumps([name] + args) + '\\n')
if name == 'display-layout':
    if args == ['apply']:
        with open(os.environ['ERM_TEST_LOG'], 'a') as stream:
            stream.write(json.dumps(['helper-env', os.environ.get('ERM_HLWM_DISPLAY_PROFILE'),
                                    os.environ.get('ERM_HOTLOTUS_OUTPUT')]) + '\\n')
    elif args == ['status', '--rectangle']:
        if os.environ['ERM_TEST_RECTANGLE']:
            print(os.environ['ERM_TEST_RECTANGLE'])
        else:
            sys.exit(1)
elif name == 'herbstclient':
    if args == ['list_monitors']:
        # Deliberately place Hotlotus first, not at the old hardcoded index 3.
        print('0: 1920x1080+5560+0 with tag "4"')
        print('1: 2560x1440+1920+0 with tag "1" [FOCUS]')
        print('2: 1920x1080+0+0 with tag "2"')
        print('3: 1080x1920+4480+0 with tag "3"')
    elif args == ['get_attr', 'my_erm_media_role']:
        if os.environ['ERM_TEST_PREVIOUS']:
            print(os.environ['ERM_TEST_PREVIOUS'])
        else:
            sys.exit(1)
    elif (args[:2] == ['rule', 'label=erm-media'] and 'monitor=0' in args
          and os.environ['ERM_TEST_FAIL_RULE'] == '1'):
        sys.exit(1)
'''
            for name in ('herbstclient', 'display-layout', 'xrandr'):
                path = root / name
                path.write_text('#!' + sys.executable + '\n' + fixture)
                path.chmod(0o755)
            script = '\n'.join([
                'source "$1/lib/common.sh"',
                'ERM_HLWM_DISPLAY_PROFILE=keep',
                'ERM_HOTLOTUS_OUTPUT=HDMI-0',
                'ERM_MEDIA_ON_HOTLOTUS=' + shlex.quote(enabled),
                'sync_wm_environment',
                'tag_names=(1 2 3 4 5 6 7 8 9)',
                'Mod=Mod4',
                'source "$1/conf.d/60-rules.sh"',
                'source "$1/conf.d/70-monitors.sh"',
            ])
            result = subprocess.run(
                [shutil.which('bash'), '-c', script, 'erm-media-test', str(assets)],
                env={'PATH': str(root), 'HLWM_BIN': str(root), 'TOUCH_MODE': str(touch),
                     'ERM_TEST_LOG': str(commands), 'ERM_TEST_RECTANGLE': rectangle,
                     'ERM_TEST_PREVIOUS': previous, 'ERM_TEST_FAIL_RULE': str(int(fail_rule))},
                text=True, capture_output=True, timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            return [json.loads(line) for line in commands.read_text().splitlines()]

    def test_matches_output_rectangle_after_detect_and_recovers_existing_window(self):
        for assets in ASSETS:
            with self.subTest(assets=str(assets)):
                rows = self.run_modules(assets)
                rule = ['class=erm_mpv', 'tag=5', 'monitor=0', 'focus=on', 'switchtag=on']
                self.assertIn(['herbstclient', 'rule', 'label=erm-media', *rule], rows)
                self.assertIn(['herbstclient', 'apply_tmp_rule', '--all', *rule], rows)
                self.assertLess(rows.index(['display-layout', 'apply']),
                                rows.index(['herbstclient', 'detect_monitors']))
                self.assertLess(rows.index(['herbstclient', 'detect_monitors']),
                                rows.index(['display-layout', 'status', '--rectangle']))
                self.assertIn(['herbstclient', 'set_attr', 'my_erm_media_role', ROLE], rows)
                self.assertFalse(any('class=erm_mpv' in row and 'monitor=3' in row for row in rows))

    def test_identical_reload_does_not_refocus_existing_window(self):
        rows = self.run_modules(ASSETS[0], previous=ROLE)
        self.assertFalse(any(row[:2] == ['herbstclient', 'apply_tmp_rule'] for row in rows))
        self.assertTrue(any(row[:3] == ['herbstclient', 'rule', 'label=erm-media']
                            and 'monitor=0' in row for row in rows))

    def test_missing_or_unmatched_output_keeps_generic_visible_rule(self):
        for rectangle in ('', '1920x1080+9999+0'):
            with self.subTest(rectangle=rectangle):
                rows = self.run_modules(ASSETS[0], rectangle=rectangle)
                rules = [row for row in rows if row[:3] == ['herbstclient', 'rule', 'label=erm-media']]
                self.assertEqual(rules, [['herbstclient', 'rule', 'label=erm-media',
                                         'class=erm_mpv', 'focus=on', 'switchtag=on']])
                self.assertIn(['herbstclient', 'remove_attr', 'my_erm_media_role'], rows)

    def test_role_optout_keeps_layout_apply_and_does_not_route_media(self):
        rows = self.run_modules(ASSETS[0], enabled='0')
        self.assertIn(['display-layout', 'apply'], rows)
        self.assertNotIn(['display-layout', 'status', '--rectangle'], rows)
        self.assertFalse(any(row[:2] == ['herbstclient', 'apply_tmp_rule'] for row in rows))

    def test_touch_uses_named_media_tag(self):
        rows = self.run_modules(ASSETS[0], touch=1)
        self.assertIn(['herbstclient', 'rule', 'label=erm-media', 'class=erm_mpv',
                       'tag=media', 'monitor=0', 'focus=on', 'switchtag=on'], rows)

    def test_rejected_monitor_rule_restores_visible_default(self):
        rows = self.run_modules(ASSETS[0], fail_rule=True)
        rules = [row for row in rows if row[:3] == ['herbstclient', 'rule', 'label=erm-media']]
        self.assertEqual(rules[-1], ['herbstclient', 'rule', 'label=erm-media',
                                    'class=erm_mpv', 'focus=on', 'switchtag=on'])
        self.assertFalse(any(row[:2] == ['herbstclient', 'apply_tmp_rule'] for row in rows))

    def test_local_options_reach_helper_and_wm_environment(self):
        for assets in ASSETS:
            with self.subTest(assets=str(assets)):
                rows = self.run_modules(assets)
                self.assertIn(['helper-env', 'keep', 'HDMI-0'], rows)
                self.assertIn(['herbstclient', 'setenv', 'ERM_HLWM_DISPLAY_PROFILE', 'keep'], rows)
                self.assertIn(['herbstclient', 'setenv', 'ERM_HOTLOTUS_OUTPUT', 'HDMI-0'], rows)
                self.assertIn(['herbstclient', 'unsetenv', 'ERM_HOTLOTUS_ACCEL_SPEED'], rows)


if __name__ == '__main__':
    unittest.main()
