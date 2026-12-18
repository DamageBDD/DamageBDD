#!/usr/bin/env python3
"""Isolated tests for managed HLWM startup; no X server or user services touched."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

APP = Path(__file__).resolve().parents[2]
ASSETS = APP / 'priv' / 'herbstluftwm'


def load_resolver():
    loader = importlib.machinery.SourceFileLoader('erm_hlwm_test_resolver', str(ASSETS / 'bin' / 'x11-env'))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


class ManagedResolverTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='erm-hlwm-resolver-')
        self.root = Path(self.tmp.name)
        self.auth = self.root / 'Xauthority'
        self.auth.write_text('not-a-real-cookie')
        self.auth.chmod(0o600)
        self.env = {'ERM_MANAGED_SESSION': '1', 'DISPLAY': ':77', 'XAUTHORITY': str(self.auth),
                    'XDG_RUNTIME_DIR': str(self.root), 'HOME': str(self.root)}
        self.mod = load_resolver()

    def tearDown(self):
        self.tmp.cleanup()

    def resolver(self):
        r = self.mod.Resolver(environ=self.env)
        def forbidden(*args):
            self.fail('Managed session attempted session discovery')
        r.ancestor_environment = forbidden
        r.systemd_environment = forbidden
        return r

    def test_managed_exact_pair_without_discovery(self):
        r = self.resolver()
        probes = []
        r.probe = lambda display, auth: probes.append((display, auth)) or True
        result = r.resolve()
        self.assertEqual(probes, [(':77', str(self.auth))])
        self.assertEqual(result['DISPLAY'], ':77')
        self.assertEqual(result['XAUTHORITY'], str(self.auth))

    def test_failed_managed_pair_does_not_fallback(self):
        r = self.resolver()
        probes = []
        r.probe = lambda display, auth: probes.append((display, auth)) or False
        with self.assertRaises(RuntimeError):
            r.resolve()
        self.assertEqual(probes, [(':77', str(self.auth))])

    def test_missing_managed_pair_does_not_fallback(self):
        self.env['XAUTHORITY'] = str(self.root / 'missing')
        with self.assertRaises(RuntimeError):
            self.resolver().resolve()

    def test_symlink_authority_rejected(self):
        link = self.root / 'authority-link'
        link.symlink_to(self.auth)
        self.env['XAUTHORITY'] = str(link)
        with self.assertRaises(RuntimeError):
            self.resolver().resolve()


class ManagedDesktopTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='erm-hlwm-launch-')
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.log = self.root / 'commands.jsonl'
        self.config = self.root / 'bundled config'
        shutil.copytree(ASSETS, self.config)
        self.home = self.root / 'home'
        self.home.mkdir()
        for name in ('bash', 'dirname', 'tr', 'uname', 'hostname', 'env'):
            (self.bin / name).symlink_to(shutil.which(name))
        self.write_program(self.bin / 'herbstclient', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(sys.argv[1:]) + '\\n')
if sys.argv[1:2] == ['list_monitors']:
    print('0: 1920x1080+0+0 with tag "1"')
if sys.argv[1:] == ['get_attr', 'my_erm_session_ready']:
    print(os.environ.get('ERM_TEST_PRIOR_TOKEN', ''))
clients = json.loads(os.environ.get('ERM_TEST_CLIENTS', '{}'))
if sys.argv[1:2] == ['foreach']:
    for wid in clients:
        print('clients.' + wid)
if sys.argv[1:2] == ['get_attr'] and sys.argv[2].startswith('clients.'):
    _, wid, field = sys.argv[2].split('.', 2)
    if wid not in clients or field not in clients[wid]:
        sys.exit(1)
    print(clients[wid][field])
if sys.argv[1:2] == ['getenv']:
    values = {'ERM_TMUX_OUTER_SOCKET': os.environ.get('ERM_TEST_SOCKET', ''),
              'ERM_TMUX_PATH': os.environ.get('ERM_TEST_TMUX_PATH', '')}
    value = values.get(sys.argv[2], '')
    if value:
        print(value)
    else:
        sys.exit(1)
''')
        self.env = {'PATH': str(self.bin), 'HOME': str(self.home),
                    'DISPLAY': ':77', 'XAUTHORITY': str(self.root / 'Xauthority'),
                    'ERM_MANAGED_SESSION': '1', 'ERM_HLWM_SESSION_TOKEN': 'login-token-1',
                    'ERM_HLWM_PLATFORM': 'desktop', 'ERM_TEST_LOG': str(self.log),
                    'ERM_HLWM_FIX_AUTH': '1'}
        self.write_program(self.config / 'bin' / 'x11-env', '''
import json, os, shlex, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['x11', sys.argv[1]]) + '\\n')
if sys.argv[1] == 'resolve':
    for key in ('DISPLAY', 'XAUTHORITY'):
        print('export %s=%s' % (key, shlex.quote(os.environ[key])))
''')
        self.write_program(self.bin / 'setxkbmap', '''
import json, os, sys
from pathlib import Path
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['setxkbmap'] + sys.argv[1:]) + '\\n')
state = Path(os.environ['ERM_TEST_LOG']).with_name('xkb-options')
if sys.argv[1:] == ['-query']:
    if os.environ.get('ERM_TEST_XKB_QUERY_FAIL') == '1':
        sys.exit(1)
    options = state.read_text() if state.exists() else os.environ.get('ERM_TEST_XKB_OPTIONS', '')
    print('rules:      evdev\\nmodel:      pc105\\nlayout:     us,ru\\nvariant:    ,phonetic\\noptions:    ' + options)
else:
    if os.environ.get('ERM_TEST_XKB_APPLY_FAIL') == '1':
        sys.exit(1)
    assert sys.argv[1:3] == ['-option', '']
    assert all(arg == '-option' for arg in sys.argv[3::2])
    state.write_text(','.join(sys.argv[4::2]))
''')
        for name in ('80-session', '90-services'):
            (self.config / 'conf.d' / (name + '.sh')).write_text('hc emit_hook test_optional_services\n')

    def tearDown(self):
        self.tmp.cleanup()

    def write_program(self, path, source):
        path.write_text('#!' + sys.executable + '\n' + source.lstrip())
        path.chmod(0o755)

    def commands(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def run_autostart(self):
        return subprocess.run([str(self.config / 'autostart')], env=self.env, capture_output=True,
                              text=True, timeout=15)

    def invoke_binding(self, key, runtime_tools=()):
        result = self.run_autostart()
        self.assertEqual(result.returncode, 0, result.stderr)
        binding = next(row for row in self.commands() if row[:2] == ['keybind', key])
        self.assertEqual(binding[2], 'spawn')
        for name in runtime_tools:
            (self.bin / name).symlink_to(shutil.which(name))
        # Execute the argv registered with the WM. Testing term.sh directly
        # missed that Mod-Return bypassed it and still hardcoded missing st.
        return subprocess.run(binding[3:], env=self.env, capture_output=True,
                              text=True, timeout=5)

    def record_program(self, name, execute_child=False):
        source = '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps([os.path.basename(sys.argv[0])] + sys.argv[1:]) + '\\n')
'''
        if execute_child:
            # Follow the command that the real terminal would run, so checks
            # inside the visible terminal are covered as well as its launch.
            source += '''
child = sys.argv[sys.argv.index('-e') + 1:]
os.execvpe(child[0], child, os.environ)
'''
        self.write_program(self.bin / name, source)

    def assert_managed_attachment(self, terminal_name, endpoint, session):
        rows = self.commands()
        terminal = next(row for row in rows if row[0] == terminal_name)
        tmux_rows = [row for row in rows if row[0] == 'tmux']
        self.assertEqual(tmux_rows, [
            ['tmux', '-N', '-S', str(endpoint), 'has-session', '-t', '=' + session],
            ['tmux', '-N', '-S', str(endpoint), 'attach-session', '-E', '-t', '=' + session],
        ])
        # Readiness failures must occur in a visible terminal, not disappear
        # before the terminal can present a recovery shell and instructions.
        self.assertLess(rows.index(terminal), rows.index(tmux_rows[0]))
        return terminal

    def test_locate_shortcut_opens_the_desktop_client(self):
        self.record_program('erm')
        result = self.invoke_binding('Mod4-Control-f')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(['erm', 'locate'], self.commands())

    def test_registered_plain_terminal_key_works_with_only_xterm(self):
        self.record_program('xterm')
        result = self.invoke_binding('Mod4-Return')
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        terminal = next(row for row in rows if row[0] == 'xterm')
        self.assertEqual(terminal[terminal.index('-tn') + 1], 'xterm-256color')
        self.assertNotIn('tmux', terminal)
        self.assertFalse(any(row[:1] == ['tmux'] for row in rows))
        self.assertFalse(any(row[:2] == ['getenv', 'ERM_TMUX_OUTER_SOCKET'] for row in rows))

    def test_registered_quit_keys_execute_session_menu(self):
        self.write_program(self.config / 'bin' / 'session-menu', '''
import json, os
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['session-menu']) + '\\n')
''')
        for key in ('Mod4-Shift-q', 'Control-Mod1-BackSpace'):
            with self.subTest(key=key):
                result = self.invoke_binding(key)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(['keybind', key, 'spawn', str(self.config / 'bin' / 'session-menu')], self.commands())
        rows = self.commands()
        self.assertEqual(2, rows.count(['session-menu']))
        self.assertFalse(any(row == ['quit'] or row[:3] == ['keybind', 'Mod4-Shift-q', 'quit'] for row in rows))

    def test_quit_key_removes_only_server_termination_option_once(self):
        self.env['ERM_TEST_XKB_OPTIONS'] = 'caps:escape, terminate:ctrl_alt_bksp,grp:alt_shift_toggle,compose:ralt'
        for _ in range(2):
            result = self.run_autostart()
            self.assertEqual(result.returncode, 0, result.stderr)
        calls = [row for row in self.commands() if row[:1] == ['setxkbmap']]
        self.assertEqual(calls, [
            ['setxkbmap', '-query'],
            ['setxkbmap', '-option', '', '-option', 'caps:escape',
             '-option', 'grp:alt_shift_toggle', '-option', 'compose:ralt'],
            ['setxkbmap', '-query'],
        ])
        self.assertEqual('caps:escape,grp:alt_shift_toggle,compose:ralt',
                         (self.root / 'xkb-options').read_text())

    def test_quit_key_without_server_termination_does_not_rewrite_keymap(self):
        self.env['ERM_TEST_XKB_OPTIONS'] = 'caps:escape,grp:alt_shift_toggle'
        result = self.run_autostart()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([['setxkbmap', '-query']],
                         [row for row in self.commands() if row[:1] == ['setxkbmap']])

    def test_quit_key_with_only_server_termination_clears_that_option(self):
        self.env['ERM_TEST_XKB_OPTIONS'] = 'terminate:ctrl_alt_bksp'
        result = self.run_autostart()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([['setxkbmap', '-query'], ['setxkbmap', '-option', '']],
                         [row for row in self.commands() if row[:1] == ['setxkbmap']])

    def test_quit_key_setup_failures_leave_super_quit_and_desktop_available(self):
        for failure in ('query', 'apply', 'missing'):
            with self.subTest(failure=failure):
                self.log.unlink(missing_ok=True)
                self.env.pop('ERM_TEST_XKB_QUERY_FAIL', None)
                self.env.pop('ERM_TEST_XKB_APPLY_FAIL', None)
                self.env['ERM_TEST_XKB_OPTIONS'] = 'terminate:ctrl_alt_bksp'
                if failure == 'missing':
                    (self.bin / 'setxkbmap').unlink()
                else:
                    self.env['ERM_TEST_XKB_' + failure.upper() + '_FAIL'] = '1'
                result = self.run_autostart()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn('could not prepare Ctrl+Alt+Backspace', result.stderr)
                rows = self.commands()
                self.assertIn(['keybind', 'Mod4-Shift-q', 'spawn', str(self.config / 'bin' / 'session-menu')], rows)
                self.assertFalse(any(row[:2] == ['keybind', 'Control-Mod1-BackSpace'] for row in rows))
                self.assertIn(['set_attr', 'my_erm_session_ready', 'login-token-1'], rows)

    def test_registered_plain_terminal_key_retains_st_preference(self):
        self.record_program('st')
        self.record_program('xterm')
        result = self.invoke_binding('Mod4-Return')
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        self.assertTrue(any(row[:1] == ['st'] for row in rows))
        self.assertFalse(any(row[:1] == ['xterm'] for row in rows))

    def test_frameless_defaults_on_each_platform(self):
        for platform in ('desktop', 'surface', 'pinephone'):
            with self.subTest(platform=platform):
                self.log.unlink(missing_ok=True)
                self.env['ERM_HLWM_PLATFORM'] = platform
                result = self.run_autostart()
                self.assertEqual(result.returncode, 0, result.stderr)
                values = {row[1]: row[2] for row in self.commands()
                          if len(row) == 3 and row[0] in ('attr', 'set', 'set_attr')}
                self.assertEqual(values['theme.title_when'], 'never')
                self.assertEqual(values['show_frame_decorations'], 'none')
                for key in ('frame_border_width', 'frame_gap', 'frame_padding', 'window_gap',
                            'theme.border_width', 'theme.padding_left', 'theme.padding_right',
                            'theme.padding_top', 'theme.padding_bottom'):
                    self.assertEqual(values[key], '0', key)
                for mode in ('tiling', 'floating'):
                    self.assertEqual(values.get(f'theme.{mode}.border_width', values['theme.border_width']), '0')

    def test_named_terminal_rules_follow_shortcut_tags_on_each_platform(self):
        for platform, expected in [('desktop', ['4', '1', '3']),
                                   ('pinephone', ['code', 'main', 'term'])]:
            with self.subTest(platform=platform):
                self.log.unlink(missing_ok=True)
                self.env['ERM_HLWM_PLATFORM'] = platform
                result = self.run_autostart()
                self.assertEqual(result.returncode, 0, result.stderr)
                rows = self.commands()
                rules = [row for row in rows if row[0] == 'rule']
                for i, tag in enumerate(expected):
                    name = 'term' + str(i)
                    shortcut, = [row for row in rows if row[0] == 'keybind' and row[-1] == name]
                    self.assertEqual(shortcut[-2], tag)
                    self.assertIn(['rule', 'class=' + name, 'tag=' + tag], rules)
                    legacy, = [row for row in rules if 'instance=' + name in row]
                    self.assertEqual(legacy[-1], 'tag=' + tag)
                    regex, = [arg[6:] for arg in legacy if arg.startswith('class~')]
                    for cls in ('st', 'XTerm', 'UXTerm'):
                        self.assertIsNotNone(re.fullmatch(regex, cls))
                    self.assertIsNone(re.fullmatch(regex, 'Firefox'))
                    if platform == 'pinephone':
                        generic, = [row for row in rules if 'tag=term' in row
                                    and any('Alacritty' in arg for arg in row)]
                        self.assertLess(rules.index(generic), rules.index(legacy))

    def test_registered_f11_uses_single_monitor_and_exact_tmux_session(self):
        endpoint = self.root / 'outer.sock'
        os.mknod(endpoint, stat.S_IFSOCK | 0o600)
        self.env.update(ERM_TMUX_OUTER_SOCKET=str(endpoint), XDG_RUNTIME_DIR=str(self.root))
        self.record_program('tmux')
        self.record_program('xterm', execute_child=True)
        result = self.invoke_binding('F11', ('python3', 'flock', 'sha256sum', 'mkdir', 'chmod', 'sleep'))
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        binding, = [row for row in rows if row[:2] == ['keybind', 'F11']]
        self.assertEqual(binding[-3:], ['secondary', '4', 'term0'])
        select, = [row for row in rows if row[:2] == ['-n', 'and'] and 'use' in row]
        self.assertEqual(select[select.index('focus_monitor') + 1], '0')
        self.assertEqual(select[select.index('use') + 1], '4')
        self.assert_managed_attachment('xterm', endpoint, 'term0')

    def test_registered_f12_focuses_existing_exact_workspace(self):
        self.env['ERM_TEST_CLIENTS'] = json.dumps({
            '0x456': {'class': 'term10', 'title': 'term1', 'tag': '1'},
            '0x123': {'class': 'term1', 'title': 'editor', 'tag': 'dev'},
        })
        result = self.invoke_binding('F12', ('python3',))
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        binding, = [row for row in rows if row[:2] == ['keybind', 'F12']]
        self.assertEqual(binding[-3:], ['primary', '1', 'term1'])
        select, = [row for row in rows if row[:2] == ['-n', 'and'] and 'jumpto' in row]
        self.assertEqual(select[-2:], ['jumpto', '0x123'])
        self.assertIn('clients.0x123.tag', select)
        self.assertFalse(any(row[:1] in (['tmux'], ['st'], ['xterm']) for row in rows))

    def test_readiness_after_rules_unlock_and_environment(self):
        result = self.run_autostart()
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        ready = rows.index(['set_attr', 'my_erm_session_ready', 'login-token-1'])
        self.assertLess(rows.index(['set_attr', 'my_erm_session_ready', '']), ready)
        self.assertLess(rows.index(['unlock']), ready)
        self.assertLess(rows.index(['x11', 'apply']), ready)
        self.assertTrue(all(i < ready for i, row in enumerate(rows) if row[0] == 'rule'))
        self.assertGreater(rows.index(['emit_hook', 'test_optional_services']), ready)
        self.assertFalse(any('tmux' in row[0] for row in rows))

    def test_linked_autostart_uses_the_bundled_config(self):
        (self.bin / 'readlink').symlink_to(shutil.which('readlink'))
        entry = self.home / '.config/herbstluftwm/autostart'
        entry.parent.mkdir(parents=True)
        entry.symlink_to(self.config / 'autostart')
        result = subprocess.run([entry], env=self.env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(['setenv', 'HLWM_CONFIG', str(self.config)], self.commands())

    def test_reload_keeps_same_token_without_launching_erm_or_tmux(self):
        self.assertEqual(self.run_autostart().returncode, 0)
        self.assertEqual(self.run_autostart().returncode, 0)
        rows = self.commands()
        self.assertEqual(rows.count(['set_attr', 'my_erm_session_ready', 'login-token-1']), 2)
        self.assertFalse(any(row[:1] == ['spawn'] for row in rows))

    def test_panel_settings_and_owner_follow_managed_login_and_reload(self):
        shutil.copyfile(ASSETS / 'conf.d/80-session.sh', self.config / 'conf.d/80-session.sh')
        self.write_program(self.config / 'bin/erm-desk', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['erm-desk', *sys.argv[1:]]) + '\\n')
''')
        self.write_program(self.bin / 'systemctl', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['systemctl', *sys.argv[1:]]) + '\\n')
''')
        local = self.home / '.config/herbstluftwm/local.sh'
        local.parent.mkdir(parents=True)
        local.write_text('ERM_PANEL=off\nERM_PANEL_HEIGHT=52\n')
        self.assertEqual(self.run_autostart().returncode, 0)
        rows = self.commands()
        ready = rows.index(['set_attr', 'my_erm_session_ready', 'login-token-1'])
        self.assertLess(ready, rows.index(['erm-desk', 'start']))
        self.assertIn(['setenv', 'ERM_DESK_POLICY', 'on'], rows)
        self.assertNotIn(['setenv', 'ERM_DESK_ACTIVE', '1'], rows)
        self.assertLess(rows.index(['setenv', 'ERM_PANEL_CONFIG_POLICY', 'off']), ready)
        self.assertLess(rows.index(['setenv', 'ERM_PANEL_CONFIG_HEIGHT', '52']), ready)
        self.assertFalse(any(row[0] == 'systemctl' for row in rows))

        local.unlink()
        self.log.unlink()
        self.env.update(ERM_TEST_PRIOR_TOKEN='login-token-1', ERM_PANEL_CONFIG_POLICY='off',
                        ERM_PANEL_CONFIG_HEIGHT='52')
        self.assertEqual(self.run_autostart().returncode, 0)
        rows = self.commands()
        self.assertIn(['setenv', 'ERM_PANEL_CONFIG_POLICY', 'auto'], rows)
        self.assertIn(['unsetenv', 'ERM_PANEL_CONFIG_HEIGHT'], rows)
        self.assertIn(['systemctl', '--user', '--no-block', 'restart', 'erm-panel.service'], rows)
        self.assertNotIn(['emit_hook', 'quit_panel'], rows)

    def test_user_overrides_preserved_and_loaded(self):
        config = self.home / '.config' / 'herbstluftwm'
        config.mkdir(parents=True)
        (config / 'local.sh').write_text('ERM_HLWM_DPI=144\n')
        post = config / 'local-post.sh'
        post.write_text('hc rule class=spotify tag=6\n')
        original = post.read_bytes()
        result = self.run_autostart()
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        self.assertIn(['setenv', 'XFT_DPI', '144'], rows)
        replay, = [row for row in rows if 'apply_rules' in row]
        self.assertLess(rows.index(['rule', 'class=spotify', 'tag=6']), rows.index(replay))
        self.assertLess(rows.index(replay), rows.index(['unlock']))
        self.assertEqual(post.read_bytes(), original)

    def test_incomplete_environment_does_not_publish_ready(self):
        self.env.pop('ERM_HLWM_SESSION_TOKEN')
        result = self.run_autostart()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(row[:2] == ['set_attr', 'my_erm_session_ready'] for row in self.commands()))

    def test_missing_module_does_not_publish_ready(self):
        (self.config / 'conf.d' / '60-rules.sh').unlink()
        result = self.run_autostart()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(['set_attr', 'my_erm_session_ready', 'login-token-1'], self.commands())

    def setup_terminal_lock(self):
        self.env['XDG_RUNTIME_DIR'] = str(self.root)
        for tool in ('flock', 'sha256sum', 'mkdir', 'chmod', 'sleep'):
            (self.bin / tool).symlink_to(shutil.which(tool))

    def test_hotkey_attaches_exact_outer_socket(self):
        self.setup_terminal_lock()
        endpoint = self.root / 'outer.sock'
        # Only the endpoint's filesystem identity is under test; command IPC
        # is exercised through the recorder below (no real tmux/server needed).
        os.mknod(endpoint, stat.S_IFSOCK | 0o600)
        self.env['ERM_TMUX_OUTER_SOCKET'] = str(endpoint)
        self.record_program('tmux')
        self.record_program('st', execute_child=True)
        result = subprocess.run([str(self.config / 'bin' / 'term.sh'), 'term1'], env=self.env,
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_managed_attachment('st', endpoint, 'term1')

    def test_hotkey_uses_xterm_when_st_is_not_installed(self):
        self.setup_terminal_lock()
        endpoint = self.root / 'outer.sock'
        os.mknod(endpoint, stat.S_IFSOCK | 0o600)
        self.env['ERM_TMUX_OUTER_SOCKET'] = str(endpoint)
        self.record_program('tmux')
        self.record_program('xterm', execute_child=True)
        result = subprocess.run([str(self.config / 'bin' / 'term.sh'), 'term2'], env=self.env,
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        terminal = self.assert_managed_attachment('xterm', endpoint, 'term2')
        self.assertEqual(terminal[1:11], ['-fa', 'Hack', '-fs', '12', '-T', 'term2',
                                          '-name', 'term2', '-class', 'term2'])
        self.assertEqual(terminal[terminal.index('-tn') + 1], 'xterm-256color')

    def test_hotkey_missing_endpoint_does_not_create_other_server(self):
        result = subprocess.run([str(self.config / 'bin' / 'term.sh'), 'term1'], env=self.env,
                                capture_output=True, text=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(row[0] in ('tmux', 'st') for row in self.commands()))


class DesktopServiceScopeTests(unittest.TestCase):
    """Run the real service config without an X server or systemd manager."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='erm-hlwm-services-')
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.log = self.root / 'commands.jsonl'
        for name in ('mkdir', 'id'):
            (self.bin / name).symlink_to(shutil.which(name))
        for name in ('pgrep', 'clipmenud', 'systemctl'):
            command = self.bin / name
            command.write_text('#!' + sys.executable + '''
import json, os, sys
name = os.path.basename(sys.argv[0])
with open(os.environ['ERM_TEST_LOG'], 'a') as stream:
    stream.write(json.dumps([name] + sys.argv[1:]) + '\\n')
if name == 'pgrep':
    sys.exit(0 if os.environ.get('ERM_TEST_CLIPMENU_RUNNING') == '1' else 1)
''')
            command.chmod(0o755)
        self.env = {'PATH': str(self.bin), 'HOME': str(self.root),
                    'XDG_RUNTIME_DIR': str(self.root), 'DISPLAY': ':77',
                    'HLWM_BIN': str(self.bin), 'HLWM_CONFIG': str(self.root),
                    'ERM_MANAGED_SESSION': '1', 'ERM_HLWM_FIX_AUTH': '0',
                    'TOUCH_MODE': '0', 'ERM_TEST_LOG': str(self.log),
                    'ERM_TEST_COMMON': str(ASSETS / 'lib/common.sh'),
                    'ERM_TEST_SERVICES': str(ASSETS / 'conf.d/90-services.sh')}

    def tearDown(self):
        self.tmp.cleanup()

    def service_commands(self):
        result = subprocess.run([shutil.which('bash'), '-c',
                                 '. "$ERM_TEST_COMMON"; . "$ERM_TEST_SERVICES"; wait'],
                                env=self.env, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_desk_respects_local_options_on_managed_and_standalone_sessions(self):
        command = self.bin / 'erm-desk'
        command.write_text("""#!/bin/sh
printf '%s\\n' "$1" "$PLATFORM" "$TOUCH_MODE" "$ERM_PANEL" "$ERM_PANEL_EDGE" \\
    "$ERM_PANEL_HEIGHT" "$ERM_PANEL_PRIMARY" "$ERM_DESKTOP_RELEASE"
""")
        command.chmod(0o755)
        script = '''
            source "$ERM_TEST_COMMON"
            hc() { [[ "$1" == getenv ]] && echo "$prior"; return 0; }
            PLATFORM=pinephone TOUCH_MODE=1 terminal_primary=2
            ERM_PANEL=off ERM_PANEL_EDGE=bottom ERM_PANEL_HEIGHT=60
            ERM_DESKTOP_RELEASE="/opt/custom path"
            source "$1"
            wait
        '''
        for managed in ('1', '0'):
            for desk, prior, mode in [('on', '0', 'start'), ('off', '0', None), ('off', '1', 'stop')]:
                with self.subTest(managed=managed, desk=desk, prior=prior):
                    log = self.root / 'herbstluftwm-services-_77/desk.log'
                    log.unlink(missing_ok=True)
                    env = dict(self.env, ERM_MANAGED_SESSION=managed, ERM_DESK=desk, prior=prior)
                    result = subprocess.run([shutil.which('bash'), '-c', script, 'test',
                                             ASSETS / 'conf.d/80-session.sh'],
                                            env=env, check=True, capture_output=True, text=True, timeout=5)
                    settings = ['pinephone', '1', 'off', 'bottom', '60', '2', '/opt/custom path']
                    self.assertEqual(result.stdout, '')
                    if mode:
                        self.assertEqual(log.read_text().splitlines(), [mode, *settings])
                        self.assertEqual(stat.S_IMODE(log.stat().st_mode), 0o600)
                    else:
                        self.assertFalse(log.exists())

    def test_missing_private_launcher_falls_back_and_records_errors(self):
        tool = self.bin / 'erm-desk'
        tool.write_text('#!/bin/sh\necho "failed $1" >&2\nexit 1\n')
        tool.chmod(0o755)
        env = dict(self.env, HLWM_BIN=str(self.root / 'absent'))
        script = '''
            source "$ERM_TEST_COMMON"
            hc() { echo "$@"; }
            source "$1"
            wait
        '''
        result = subprocess.run([shutil.which('bash'), '-c', script, 'test',
                                 ASSETS / 'conf.d/80-session.sh'], env=env, check=True,
                                capture_output=True, text=True, timeout=5)
        self.assertNotIn('setenv ERM_DESK_ACTIVE 1', result.stdout)
        self.assertIn('setenv ERM_DESK_POLICY on', result.stdout)
        log = self.root / 'herbstluftwm-services-_77/desk.log'
        self.assertEqual(log.read_text(), 'failed start\n')

    def test_hourwall_stays_idle_when_the_desktop_supplies_the_background(self):
        (self.bin / 'flock').symlink_to(shutil.which('flock'))
        tool = self.root / '.local/bin/hourwall'
        tool.parent.mkdir(parents=True)
        tool.symlink_to(self.bin / 'clipmenud')
        self.env['desk_mode'] = 'start'
        self.assertNotIn(['hourwall', 'daemon'], self.service_commands())
        self.env['desk_mode'] = 'stop'
        self.assertIn(['hourwall', 'daemon'], self.service_commands())

    def test_native_device_widget_can_run_without_the_extra_indicator(self):
        for tool in ('kdeconnectd', 'kdeconnect-indicator'):
            (self.bin / tool).symlink_to(self.bin / 'clipmenud')
        (self.bin / 'flock').symlink_to(shutil.which('flock'))
        self.env['ERM_KDECONNECT_INDICATOR'] = '0'
        commands = self.service_commands()
        self.assertIn(['kdeconnectd'], commands)
        self.assertNotIn(['kdeconnect-indicator'], commands)
        self.log.unlink()
        del self.env['ERM_KDECONNECT_INDICATOR']
        self.assertIn(['kdeconnect-indicator'], self.service_commands())

    def test_managed_clipboard_stays_in_login_scope(self):
        commands = self.service_commands()
        self.assertIn(['clipmenud'], commands)
        self.assertFalse(any(row[0] == 'systemctl' for row in commands))

    def test_managed_clipboard_does_not_adopt_existing_daemon(self):
        self.env['ERM_TEST_CLIPMENU_RUNNING'] = '1'
        commands = self.service_commands()
        self.assertFalse(any(row[0] in ('clipmenud', 'systemctl') for row in commands))

    def test_unmanaged_desktop_retains_service_start(self):
        self.env['ERM_MANAGED_SESSION'] = '0'
        commands = self.service_commands()
        self.assertEqual(commands, [['systemctl', '--user', 'start', 'clipmenud.service']])


if __name__ == '__main__':
    unittest.main(verbosity=2)
