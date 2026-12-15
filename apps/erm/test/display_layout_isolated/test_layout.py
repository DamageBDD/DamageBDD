#!/usr/bin/env python3
"""Run the shipped layout helper against captured hardware and recorded commands."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1]
ASSETS = APP / 'priv/herbstluftwm'
HELPER = ASSETS / 'bin/display-layout'


class DisplayLayoutTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='erm-layout-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        (self.bin / 'python3').symlink_to(sys.executable)
        for name in ('xrandr', 'xinput', 'herbstclient'):
            path = self.bin / name
            shutil.copy2(HERE / 'command.py.fixture', path)
            path.chmod(0o755)
        before = (HERE / 'host-xrandr.txt.fixture').read_text()
        after = before.replace('current 5560 x 1920', 'current 7480 x 1920').replace(
            'HDMI-0 connected (', 'HDMI-0 connected 1920x1080+5560+0 (', 1).replace(
            '1920x1080     60.00 +', '1920x1080     60.00*+', 1)
        self.state = {'randr': before, 'randr_after': after,
                      'devices': (HERE / 'host-xinput.txt.fixture').read_text(),
                      'details': {'14': 'Class originated from: 14. Type: XIValuatorClass\nMode: absolute\n',
                                  '15': 'Class originated from: 15. Type: XIValuatorClass\nMode: relative\n'},
                      'properties': {
                          '14': "Device 'hotlotus normal':\n\tCoordinate Transformation Matrix (146): 1, 0, 0, 0, 1, 0, 0, 0, 1\n",
                          '15': "Device 'hotlotus normal   Mouse':\n\tCoordinate Transformation Matrix (146): 1, 0, 0, 0, 1, 0, 0, 0, 1\n\tlibinput Accel Speed (300): 0\n"}}
        self.state_file = self.root / 'state.json'
        self.log = self.root / 'commands.jsonl'
        self.env = {'PATH': str(self.bin), 'HOME': str(self.root), 'DISPLAY': ':7',
                    'XDG_SESSION_TYPE': 'x11', 'ERM_LAYOUT_TEST_STATE': str(self.state_file),
                    'ERM_LAYOUT_TEST_LOG': str(self.log)}
        self.save()

    def save(self):
        self.state_file.write_text(json.dumps(self.state))

    def run_helper(self, *args):
        result = subprocess.run([str(HELPER), *args], env=self.env, text=True,
                                capture_output=True, timeout=16)
        self.state = json.loads(self.state_file.read_text())
        return result

    def commands(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def mutations(self):
        return [row for row in self.commands() if row[:2] in (
            ['xrandr', '--output'], ['xinput', 'set-prop'], ['xinput', 'reattach'])]

    def test_captured_host_enables_hdmi_and_preserves_other_geometry_and_refresh(self):
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report['layout'], 'applied')
        self.assertEqual(report['screen'], {'width': 7480, 'height': 1920})
        self.assertEqual([device['id'] for device in report['hotlotus']['devices']], [14, 15])
        self.assertEqual(report['hotlotus']['geometry']['x'], 5560)
        layout, matrix = self.mutations()
        self.assertEqual(layout[:6], ['xrandr', '--output', 'HDMI-0', '--mode', '1920x1080', '--pos'])
        self.assertIn('5560x0', layout)
        dp0 = layout[layout.index('DP-0'):layout.index('DP-3') - 1]
        self.assertIn('--primary', dp0)
        self.assertEqual(dp0[dp0.index('--rate') + 1], '59.95')
        self.assertNotIn('165.00', layout)
        self.assertNotIn('--off', layout)  # Disconnected outputs need no mutation.
        self.assertEqual(matrix[:5], ['xinput', 'set-prop', '--type=float', '14', 'Coordinate Transformation Matrix'])
        actual = list(map(float, matrix[5:]))
        expected = [1920 / 7480, 0, 5560 / 7480, 0, 1080 / 1920, 0, 0, 0, 1]
        for first, second in zip(actual, expected):
            self.assertAlmostEqual(first, second, places=8)
        self.assertFalse(any(row[:2] == ['xinput', 'reattach'] for row in self.commands()))

    def test_status_is_read_only_and_rectangle_appears_after_enable(self):
        result = self.run_helper('status')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['layout'], 'available')
        self.assertIsNone(json.loads(result.stdout)['hotlotus']['geometry'])
        self.assertEqual(self.mutations(), [])
        self.assertEqual(self.run_helper('status', '--rectangle').returncode, 1)
        self.run_helper('apply')
        result = self.run_helper('status', '--rectangle')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), '1920x1080+5560+0')

    def test_reload_is_idempotent(self):
        first = self.run_helper('apply')
        self.assertEqual(first.returncode, 0, first.stderr)
        initial = self.mutations()
        second = self.run_helper('apply')
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(json.loads(second.stdout)['layout'], 'unchanged')
        self.assertEqual(self.mutations(), initial)

    def test_primary_rectangle_uses_current_randr_geometry_only(self):
        self.state['randr'] = self.state['randr'].replace('2560x1440+1920+0', '2560x1440+-1920-40')
        self.save()
        result = self.run_helper('primary-rectangle')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, '2560x1440-1920-40\n')
        self.assertEqual(self.commands(), [['xrandr', '--current']])

    def test_primary_rectangle_requires_an_active_primary(self):
        for query in ('DP-0 connected 2560x1440+0+0', 'DP-0 connected primary',
                      'DP-0 disconnected primary 2560x1440+0+0'):
            with self.subTest(query=query):
                self.state['randr'] = query
                self.save()
                result = self.run_helper('primary-rectangle')
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, '')

    def test_terminal_roles_follow_connectors_after_wm_renumbering(self):
        self.state['randr'] = self.state['randr_after']
        self.state['monitors'] = ('0: 1920x1080+5560+0\n1: 1080x1920+4480+0\n'
                                  '2: 2560x1440+1920+0\n3: 1920x1080+0+0')
        self.save()
        for selected, roles in [('', '2 3'), ('DP-3', '2 1'), ('HDMI-0', '2 0'),
                                ('DP-0', '2 3'), ('DP-404', '2 3')]:
            with self.subTest(output=selected):
                self.env['ERM_HLWM_SECONDARY_OUTPUT'] = selected
                result = self.run_helper('terminal-monitors')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, roles + '\n')
        self.assertEqual(self.commands(), [['herbstclient', 'list_monitors'], ['xrandr', '--current']] * 5)

    def test_terminal_roles_without_randr_and_after_undocking(self):
        (self.bin / 'xrandr').unlink()
        for monitors, roles in [('0: 1920x1080+0+0\n1: 800x600+1920+0', '0 1'),
                                ('0: 1920x1080+0+0', '0 0')]:
            with self.subTest(monitors=monitors):
                self.state['monitors'] = monitors
                self.save()
                result = self.run_helper('terminal-monitors')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, roles + '\n')

    def test_terminal_roles_need_a_logical_monitor(self):
        self.state['monitors'] = ''
        self.save()
        result = self.run_helper('terminal-monitors')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')
        self.assertEqual(self.commands(), [['herbstclient', 'list_monitors']])

    def test_absent_hotlotus_leaves_auto_layout_intact(self):
        self.state['devices'] = self.state['devices'].replace('hotlotus', 'other')
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['reason'], 'hotlotus_not_detected')
        self.assertEqual(self.mutations(), [])

    def test_partial_topology_or_missing_mode_leaves_layout_intact(self):
        original = self.state['randr']
        for changed in (original.replace('DP-5 connected', 'DP-5 disconnected'),
                        original.replace('2560x1440     59.95*+', '2560x1441     59.95*+')):
            with self.subTest(changed=changed[:30]):
                self.state['randr'] = changed
                self.save()
                result = self.run_helper('apply')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)['reason'], 'cerebrus_outputs_or_modes_unavailable')
                self.assertEqual(self.mutations(), [])

    def test_additional_active_output_is_preserved(self):
        self.state['randr'] += 'eDP-1 connected 1920x1080+0+0 (normal left inverted right x axis y axis)\n   1920x1080 60.00*+\n'
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['reason'], 'additional_active_output')
        self.assertEqual(self.mutations(), [])

    def test_explicit_profile_works_without_usb_input(self):
        self.env['ERM_HLWM_DISPLAY_PROFILE'] = 'cerebrus'
        self.state['devices'] = ''
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['layout'], 'applied')
        self.assertEqual(len(self.mutations()), 1)

    def test_keep_profile_maps_active_input_without_changing_display(self):
        self.env['ERM_HLWM_DISPLAY_PROFILE'] = 'keep'
        self.state['randr'] = self.state['randr_after']
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        mutation, = self.mutations()
        self.assertEqual(mutation[:2], ['xinput', 'set-prop'])

    def test_floating_pointer_reattaches_to_real_master_and_keyboard_is_ignored(self):
        self.state['devices'] = self.state['devices'].replace('id=14   [slave  pointer  (2)]', 'id=14 [floating slave]')
        self.state['devices'] += '    ↳ hotlotus keyboard id=99 [slave keyboard (3)]\n'
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(['xinput', 'reattach', '14', '2'], self.commands())
        self.assertNotIn(['xinput', 'reattach', '14', '15'], self.commands())
        self.assertFalse(any('99' in row[1:] for row in self.commands()))

    def test_slave_pointer_cannot_be_selected_as_a_master(self):
        self.env['ERM_HOTLOTUS_MASTER'] = '15'
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('does not identify one existing master pointer', result.stderr)
        self.assertFalse(any(row[:2] == ['xinput', 'reattach'] for row in self.commands()))

    def test_relative_speed_is_a_separate_opt_in(self):
        self.env['ERM_HOTLOTUS_ACCEL_SPEED'] = '-0.5'
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(['xinput', 'set-prop', '--type=float', '15', 'libinput Accel Speed', '-0.5'], self.commands())
        self.assertFalse(any(row[:5] == ['xinput', 'set-prop', '--type=float', '15', 'Coordinate Transformation Matrix'] for row in self.commands()))

    def test_failed_dryrun_does_not_attempt_modeset(self):
        self.state['dryrun_status'] = 1
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(json.loads(result.stdout)['layout'], 'failed')
        self.assertEqual(self.mutations(), [])

    def test_hot_unplug_during_modeset_prevents_stale_input_mapping(self):
        self.state['mode_status'] = 1
        self.state['randr_after'] = self.state['randr'].replace('HDMI-0 connected', 'HDMI-0 disconnected')
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 1)
        report = json.loads(result.stdout)
        self.assertEqual(report['layout'], 'failed')
        self.assertIsNone(report['hotlotus']['geometry'])
        self.assertEqual(len(self.mutations()), 1)

    def test_reused_device_id_is_not_modified(self):
        self.state['properties']['14'] = self.state['properties']['14'].replace("Device 'hotlotus normal'", "Device 'different touchscreen'")
        self.save()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('changed identity', result.stderr)
        self.assertEqual(len(self.mutations()), 1)

    def test_missing_optional_xinput_and_headless_session_are_safe(self):
        (self.bin / 'xinput').unlink()
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.mutations(), [])
        self.log.unlink()
        self.env.pop('DISPLAY')
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['reason'], 'no_x11_session')
        self.assertEqual(self.commands(), [])

    def test_invalid_configuration_is_rejected_before_changes(self):
        self.env['ERM_HOTLOTUS_ACCEL_SPEED'] = 'nan'
        result = self.run_helper('apply')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.commands(), [])

    def test_monitor_detection_follows_physical_layout(self):
        env = dict(self.env, HLWM_BIN=str(ASSETS / 'bin'), TOUCH_MODE='0', Mod='Mod4',
                   ERM_TEST_MONITORS=str(ASSETS / 'conf.d/70-monitors.sh'))
        result = subprocess.run(['/bin/bash', '-c', 'hc() { herbstclient "$@"; }; exists() { command -v "$1" >/dev/null 2>&1; }; source "$ERM_TEST_MONITORS"'],
                                env=env, text=True, capture_output=True, timeout=16)
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        mutation = next(i for i, row in enumerate(rows) if row[:2] == ['xrandr', '--output'])
        self.assertLess(mutation, rows.index(['herbstclient', 'detect_monitors']))


class TransformTests(unittest.TestCase):
    def test_rotation_maps_corners_inside_the_target_rectangle(self):
        loader = importlib.machinery.SourceFileLoader('erm_display_layout', str(HELPER))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        module = importlib.util.module_from_spec(spec)
        loader.exec_module(module)
        # A left-rotated panel: original top-left becomes its top-right, while
        # its bottom-right becomes its bottom-left in the global rectangle.
        matrix = module.input_matrix((7480, 1920), {'width': 1080, 'height': 1920,
            'x': 4480, 'y': 0, 'rotation': 'left', 'reflected': False})
        self.assertAlmostEqual(matrix[2], 5560 / 7480)
        self.assertAlmostEqual(matrix[5], 0)
        self.assertAlmostEqual(sum(matrix[:3]), 4480 / 7480)
        self.assertAlmostEqual(sum(matrix[3:6]), 1)


if __name__ == '__main__':
    unittest.main(verbosity=2)
