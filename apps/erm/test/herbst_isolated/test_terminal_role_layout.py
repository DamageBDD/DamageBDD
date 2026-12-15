"""Check role-specific tag visibility at login, reload and terminal launch."""
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ASSETS = Path(__file__).resolve().parents[2] / 'priv/herbstluftwm'
loader = SourceFileLoader('erm_role_window_index', str(ASSETS / 'bin/window-index'))
index = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(index)


class TerminalLayoutTests(unittest.TestCase):
    def setUp(self):
        self.tags = {'0': 'media', '1': 'web', '2': 'chat'}
        self.focus = '0'
        self.stamp = ''
        self.shown = []
        self.windows = []
        self.locked = None

    def hc(self, *args):
        if args == ('list_monitors',):
            return '\n'.join(f'{m}: 800x600+{int(m)*800}+0 with tag "{t}"'
                             for m, t in self.tags.items())
        if args[:1] == ('focus_monitor',):
            self.focus = args[1]
            return ''
        if args == ('get_attr', 'monitors.focus.index'):
            return self.focus
        if args[0] == 'get_attr' and args[1].endswith('.tag'):
            return self.tags[args[1].split('.')[1]]
        if args == ('try', 'get_attr', 'my_erm_terminal_roles'):
            return self.stamp
        if args[-2:] == ('string', 'my_erm_terminal_roles'):
            return ''
        if 'set_attr' in args and args[-2] == 'my_erm_terminal_roles':
            self.stamp = args[-1]
            return ''
        raise AssertionError(f'unexpected command {args!r}')

    def show(self, monitor, tag):
        self.focus = monitor
        if monitor == self.locked:
            raise RuntimeError('monitor locked')
        other = next((m for m, visible in self.tags.items() if visible == tag), None)
        if other is not None:
            self.tags[other] = self.tags[monitor]
        self.tags[monitor] = tag
        self.shown.append((monitor, tag))

    def restore(self, primary='1', secondary='2'):
        with patch.object(index, 'hc', side_effect=self.hc), \
                patch.object(index, 'show_tag_on_monitor', side_effect=self.show), \
                patch.object(index, 'snapshot', return_value={'windows': self.windows}):
            index.restore_terminal_tags(primary, '1', secondary, '4')

    def test_first_reload_places_system_and_dev_then_restores_monitor_focus(self):
        self.restore()
        self.assertEqual(self.tags, {'0': 'media', '1': '1', '2': '4'})
        self.assertEqual(self.focus, '0')
        self.assertTrue(self.stamp)

    def test_unchanged_reload_keeps_browser_and_repairs_displaced_system(self):
        self.restore()
        self.tags['1'] = 'web'
        self.tags['0'], self.tags['2'] = self.tags['2'], self.tags['0']
        self.shown.clear()
        self.restore()
        self.assertEqual(self.tags, {'0': 'media', '1': 'web', '2': '4'})
        self.assertEqual(self.shown, [('2', '4')])
        self.assertEqual(self.focus, '0')

    def test_monitor_role_change_reassigns_hidden_workspaces(self):
        self.restore()
        self.tags = {'0': 'media', '1': 'web', '2': 'chat'}
        self.restore(primary='2', secondary='0')
        self.assertEqual(self.tags, {'0': '4', '1': 'web', '2': '1'})

    def test_live_terminal_tags_from_personal_rules_take_precedence(self):
        self.windows = [
            {'class': 'term1', 'instance': 'term1', 'tag': 'my dev', 'id': '0x11'},
            {'class': 'XTerm', 'instance': 'term0', 'tag': 'ops', 'id': '0x12'},
        ]
        self.restore()
        self.assertEqual(self.tags, {'0': 'media', '1': 'my dev', '2': 'ops'})

    def test_single_monitor_prefers_dev_and_preserves_browser_afterwards(self):
        self.tags = {'0': 'web'}
        self.restore(primary='0', secondary='0')
        self.assertEqual(self.tags, {'0': '1'})
        self.assertNotIn(('0', '4'), self.shown)
        self.tags['0'] = 'web'
        self.restore(primary='0', secondary='0')
        self.assertEqual(self.tags, {'0': 'web'})

    def test_role_is_retried_after_monitor_unlock(self):
        self.locked = '2'
        with self.assertRaises(RuntimeError):
            self.restore()
        self.assertFalse(self.stamp)
        self.assertEqual(self.focus, '0')
        self.locked = None
        self.restore()
        self.assertEqual(self.tags, {'0': 'media', '1': '1', '2': '4'})
        self.assertTrue(self.stamp)


class TerminalFocusTests(unittest.TestCase):
    def test_focus_resolves_the_role_at_keypress_including_single_screen(self):
        for monitors, role, tag, wid, expected in [
            ('3 1', 'primary', '1', '0x12', '3'),
            ('3 1', 'secondary', '4', None, '1'),
            ('0 0', 'secondary', 'code', '0xa0', '0'),
        ]:
            with self.subTest(monitors=monitors, role=role), \
                    patch.object(index.subprocess, 'run', return_value=subprocess.CompletedProcess(
                        [], 0, stdout=monitors + '\n')) as probe, \
                    patch.object(index, 'show_tag_on_monitor') as show:
                index.focus_terminal_tag(role, tag, wid)
                self.assertEqual(probe.call_args.args[0], [ASSETS / 'bin/display-layout', 'terminal-monitors'])
                show.assert_called_once_with(expected, tag, wid)


class TerminalRuleTests(unittest.TestCase):
    def rules(self, monitors, primary, secondary):
        script = r'''
            hc() {
                case $1 in
                    list_monitors) printf '%s\n' "$MONITORS" ;;
                    rule) printf '%s\t' "$@"; printf '\n' ;;
                esac
            }
            exists() { [[ $1 == python3 || $1 == xrandr ]]; }
            source "$1/conf.d/40-tags.sh"
            source "$1/conf.d/50-keybindings.sh"
            source "$1/conf.d/60-rules.sh"
            source "$1/conf.d/70-monitors.sh"
        '''
        with tempfile.TemporaryDirectory() as tmp:
            probe = Path(tmp) / 'display-layout'
            probe.write_text('#!/bin/sh\n[ "$1" != terminal-monitors ] || echo "$ROLES"\n')
            probe.chmod(0o755)
            listing = '\n'.join(f'{m}: 800x600+{int(m)*800}+0 with tag "{m}"' for m in monitors)
            env = dict(os.environ, HLWM_BIN=tmp, MONITORS=listing, ROLES=f'{primary} {secondary}',
                       TOUCH_MODE='0', ERM_MEDIA_ON_HOTLOTUS='0')
            out = subprocess.run(['bash', '-c', script, 'rules-test', str(ASSETS)], env=env,
                                 capture_output=True, text=True, check=True)
        return [line.rstrip('\t').split('\t') for line in out.stdout.splitlines()]

    def test_startup_rules_route_current_and_legacy_clients_to_monitor_roles(self):
        rules = self.rules(('0', '1', '2'), '1', '2')
        for terminal, monitor, tag in [('term0', '2', '4'), ('term1', '1', '1')]:
            for condition in ['class=' + terminal, 'instance=' + terminal]:
                matching = [rule for rule in rules if condition in rule]
                consequences = {arg for rule in matching for arg in rule}
                self.assertTrue({'tag=' + tag, 'monitor=' + monitor, 'switchtag=on', 'focus=off'}
                                <= consequences, matching)
        term2 = [rule for rule in rules if 'class=term2' in rule]
        self.assertTrue(any('tag=3' in r for r in term2))
        self.assertFalse(any(arg.startswith('monitor=') for r in term2 for arg in r))

    def test_single_monitor_keeps_individual_terminal_tag_rules(self):
        rules = self.rules(('0',), '0', '0')
        for term, tag in [('term0', '4'), ('term1', '1')]:
            matches = [rule for rule in rules if 'class=' + term in rule]
            self.assertTrue(any('tag=' + tag in r for r in matches))
            self.assertFalse(any('switchtag=on' in r for r in matches))


if __name__ == '__main__':
    unittest.main()
