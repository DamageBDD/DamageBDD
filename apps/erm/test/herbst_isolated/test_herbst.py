#!/usr/bin/env python3
"""Isolated tests for managed HLWM startup; no X server or user services touched."""
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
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
        for name in ('bash', 'dirname', 'tr', 'uname', 'hostname'):
            (self.bin / name).symlink_to(shutil.which(name))
        self.write_program(self.bin / 'herbstclient', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(sys.argv[1:]) + '\\n')
if sys.argv[1:2] == ['list_monitors']:
    print('0: 1920x1080+0+0 with tag "1"')
if sys.argv[1:2] == ['getenv']:
    value = os.environ.get('ERM_TEST_SOCKET', '')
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

    def test_reload_keeps_same_token_without_launching_erm_or_tmux(self):
        self.assertEqual(self.run_autostart().returncode, 0)
        self.assertEqual(self.run_autostart().returncode, 0)
        rows = self.commands()
        self.assertEqual(rows.count(['set_attr', 'my_erm_session_ready', 'login-token-1']), 2)
        self.assertFalse(any(row[:1] == ['spawn'] for row in rows))

    def test_user_overrides_preserved_and_loaded(self):
        config = self.home / '.config' / 'herbstluftwm'
        config.mkdir(parents=True)
        (config / 'local.sh').write_text('ERM_HLWM_DPI=144\n')
        post = config / 'local-post.sh'
        post.write_text('hc set_attr my_user_override loaded\n')
        original = post.read_bytes()
        result = self.run_autostart()
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        self.assertIn(['setenv', 'XFT_DPI', '144'], rows)
        self.assertLess(rows.index(['set_attr', 'my_user_override', 'loaded']), rows.index(['unlock']))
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

    def test_hotkey_attaches_exact_outer_socket(self):
        endpoint = self.root / 'outer.sock'
        # Only the endpoint's filesystem identity is under test; command IPC
        # is exercised through the recorder below (no real tmux/server needed).
        os.mknod(endpoint, stat.S_IFSOCK | 0o600)
        self.env['ERM_TMUX_OUTER_SOCKET'] = str(endpoint)
        self.write_program(self.bin / 'tmux', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['tmux'] + sys.argv[1:]) + '\\n')
''')
        self.write_program(self.bin / 'st', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['st'] + sys.argv[1:]) + '\\n')
''')
        result = subprocess.run([str(self.config / 'bin' / 'term.sh'), 'term1'], env=self.env,
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.commands()
        self.assertIn(['tmux', '-N', '-S', str(endpoint), 'has-session', '-t', '=term1'], rows)
        terminal = next(row for row in rows if row[0] == 'st')
        self.assertEqual(terminal[terminal.index('-e') + 1:],
                         ['env', '-u', 'TMUX', '-u', 'TMUX_PANE', 'tmux', '-N', '-S', str(endpoint),
                          'attach-session', '-E', '-t', '=term1'])
        self.assertNotIn('new-session', terminal)
        self.assertNotIn('-L', terminal)

    def test_hotkey_uses_xterm_when_st_is_not_installed(self):
        endpoint = self.root / 'outer.sock'
        os.mknod(endpoint, stat.S_IFSOCK | 0o600)
        self.env['ERM_TMUX_OUTER_SOCKET'] = str(endpoint)
        self.write_program(self.bin / 'tmux', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['tmux'] + sys.argv[1:]) + '\\n')
''')
        self.write_program(self.bin / 'xterm', '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps(['xterm'] + sys.argv[1:]) + '\\n')
''')
        result = subprocess.run([str(self.config / 'bin' / 'term.sh'), 'term2'], env=self.env,
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        terminal = next(row for row in self.commands() if row[0] == 'xterm')
        self.assertEqual(terminal[1:11], ['-fa', 'Hack', '-fs', '12', '-T', 'term2',
                                          '-name', 'term2', '-class', 'term2'])
        self.assertEqual(terminal[-4:], ['attach-session', '-E', '-t', '=term2'])
        self.assertNotIn('new-session', terminal)

    def test_hotkey_missing_endpoint_does_not_create_other_server(self):
        result = subprocess.run([str(self.config / 'bin' / 'term.sh'), 'term1'], env=self.env,
                                capture_output=True, text=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(row[0] in ('tmux', 'st') for row in self.commands()))


if __name__ == '__main__':
    unittest.main(verbosity=2)
