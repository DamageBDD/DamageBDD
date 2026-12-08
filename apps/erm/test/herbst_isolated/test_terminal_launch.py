#!/usr/bin/env python3
"""Exercise terminal children and recovery without an X server or real tmux."""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2]
HELPER = APP / 'priv' / 'herbstluftwm' / 'bin' / 'term.sh'


class TerminalLaunchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='erm-terminal-')
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'commands'
        self.bin.mkdir()
        self.helper = self.root / 'bundle with spaces' / 'bin' / 'term.sh'
        self.helper.parent.mkdir(parents=True)
        shutil.copy2(HELPER, self.helper)
        for name in ('focus-tag.sh', 'focus-term.sh'):
            shutil.copy2(HELPER.parent / name, self.helper.parent / name)
        self.log = self.root / 'commands.jsonl'
        for name in ('bash', 'dirname'):
            (self.bin / name).symlink_to(shutil.which(name))
        self.env = {
            'PATH': str(self.bin), 'HOME': str(self.root),
            'ERM_MANAGED_SESSION': '1', 'ERM_TEST_LOG': str(self.log),
            'SHELL': str(self.bin / 'test-shell'),
            'TMUX': '/stale/inner.sock,1,0', 'TMUX_PANE': '%44',
        }
        self.program('herbstclient', '''
values = json.loads(os.environ.get('ERM_TEST_WM', '{}'))
if sys.argv[1:2] == ['focus_monitor']:
    sys.exit(int(os.environ.get('ERM_TEST_MONITOR_STATUS', '0')))
elif sys.argv[1:2] == ['use']:
    sys.exit(int(os.environ.get('ERM_TEST_TAG_STATUS', '0')))
elif sys.argv[1:2] == ['list_clients']:
    print(os.environ.get('ERM_TEST_CLIENTS', ''), end='')
elif sys.argv[1:2] == ['jumpto']:
    sys.exit(int(os.environ.get('ERM_TEST_JUMP_STATUS', '0')))
elif len(sys.argv) == 3 and sys.argv[1] == 'getenv' and sys.argv[2] in values:
    print(values[sys.argv[2]])
else:
    sys.exit(1)
''')
        self.program('xterm', '''
if '-e' in sys.argv:
    command = sys.argv[sys.argv.index('-e') + 1:]
    os.execvpe(command[0], command, os.environ)
''')
        self.program('test-shell', "print('ERM_TEST_SHELL_OPEN')\n")
        self.tmux_program('tmux')

    def tearDown(self):
        self.tmp.cleanup()

    def program(self, name, source):
        path = self.bin / name
        path.write_text('#!' + sys.executable + '\n' + '''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps({'command': os.path.basename(sys.argv[0]),
                        'args': sys.argv[1:], 'TMUX': os.environ.get('TMUX'),
                        'TMUX_PANE': os.environ.get('TMUX_PANE')}) + '\\n')
''' + source)
        path.chmod(0o755)
        return path

    def tmux_program(self, name):
        return self.program(name, '''
if 'has-session' in sys.argv:
    sys.exit(int(os.environ.get('ERM_TEST_HAS_STATUS', '0')))
if 'attach-session' in sys.argv:
    sys.exit(int(os.environ.get('ERM_TEST_ATTACH_STATUS', '0')))
''')

    def endpoint(self, name='outer.sock'):
        path = self.root / name
        # The filesystem identity is real; the tmux command protocol is recorded.
        # No Unix socket bind, user service or existing server is involved.
        os.mknod(path, stat.S_IFSOCK | 0o600)
        return path

    def run_helper(self, *args):
        return subprocess.run([str(self.helper), *args], env=self.env,
                              input='', capture_output=True, text=True, timeout=5)

    def events(self, command=None):
        rows = [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []
        return [row for row in rows if row['command'] == command] if command else rows

    def run_focus(self, monitor='0', tag='1', name='term1'):
        return subprocess.run([str(self.helper.parent / 'focus-term.sh'), monitor, tag, name],
                              env=self.env, input='', capture_output=True, text=True, timeout=5)

    def assert_exact_attachment(self, socket, name='term1'):
        self.assertEqual([r['args'] for r in self.events('tmux')], [
            ['-N', '-S', str(socket), 'has-session', '-t', '=' + name],
            ['-N', '-S', str(socket), 'attach-session', '-E', '-t', '=' + name],
        ])
        self.assertEqual(len(self.events('xterm')), 1)
        terminal, = self.events('xterm')
        self.assertEqual(terminal['args'][terminal['args'].index('-tn') + 1], 'xterm-256color')

    def test_missing_focus_tag_still_opens_exact_managed_workspace(self):
        socket = self.endpoint()
        self.env.update(ERM_TMUX_OUTER_SOCKET=str(socket), ERM_TEST_TAG_STATUS='1')
        result = self.run_focus(tag='removed-tag')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('could not select the terminal monitor/tag', result.stderr)
        self.assert_exact_attachment(socket)
        self.assertEqual(self.events('test-shell'), [])

    def test_existing_window_closes_before_jump_and_terminal_is_reopened(self):
        socket = self.endpoint()
        self.env.update(ERM_TMUX_OUTER_SOCKET=str(socket), ERM_TEST_JUMP_STATUS='1',
                        ERM_TEST_CLIENTS='0x123\tterm10\n0x456\tterm1\n')
        result = self.run_focus()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('could not focus the existing terminal', result.stderr)
        jumps = [row['args'] for row in self.events('herbstclient') if row['args'][:1] == ['jumpto']]
        self.assertEqual(jumps, [['jumpto', '0x456']])
        self.assert_exact_attachment(socket)
        self.assertEqual(self.events('test-shell'), [])

    def assert_recovery(self, result, explanation):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('ERM_TEST_SHELL_OPEN', result.stdout)
        self.assertIn(explanation, result.stdout)
        self.assertIn('systemctl --user status erm-user.service', result.stdout)
        self.assertIn('journalctl --user -u erm-user.service', result.stdout)
        self.assertIn('--attach term1', result.stdout)
        shell, = self.events('test-shell')
        self.assertEqual(shell['args'], ['-i'])
        self.assertIsNone(shell['TMUX'])
        self.assertIsNone(shell['TMUX_PANE'])
        for row in self.events('tmux'):
            self.assertNotIn('new-session', row['args'])
            self.assertNotIn('-L', row['args'])

    def test_missing_endpoint_opens_terminal_before_recovery_shell(self):
        result = self.run_helper('term1')
        self.assert_recovery(result, 'has not published its outer tmux endpoint')
        self.assertEqual(self.events()[0]['command'], 'xterm')
        self.assertEqual(self.events('tmux'), [])

    def test_regular_file_endpoint_rejected_in_visible_terminal(self):
        path = self.root / 'not-a-socket'
        path.write_text('')
        self.env['ERM_TMUX_OUTER_SOCKET'] = str(path)
        self.assert_recovery(self.run_helper('term1'), 'endpoint is unavailable')
        self.assertEqual(self.events('tmux'), [])

    def test_symlink_endpoint_rejected_in_visible_terminal(self):
        link = self.root / 'socket-link'
        link.symlink_to(self.endpoint())
        self.env['ERM_TMUX_OUTER_SOCKET'] = str(link)
        self.assert_recovery(self.run_helper('term1'), 'endpoint is unavailable')
        self.assertEqual(self.events('tmux'), [])

    def test_missing_workspace_leaves_shell_without_creating_another_server(self):
        socket = self.endpoint()
        self.env.update(ERM_TMUX_OUTER_SOCKET=str(socket), ERM_TEST_HAS_STATUS='1')
        self.assert_recovery(self.run_helper('term1'), 'requested workspace is not ready')
        self.assertEqual([r['args'] for r in self.events('tmux')],
                         [['-N', '-S', str(socket), 'has-session', '-t', '=term1']])

    def test_attach_failure_after_successful_probe_leaves_shell(self):
        self.env.update(ERM_TMUX_OUTER_SOCKET=str(self.endpoint()), ERM_TEST_ATTACH_STATUS='1')
        self.assert_recovery(self.run_helper('term1'), 'Attaching to the outer tmux workspace failed')
        self.assertEqual(len(self.events('tmux')), 2)

    def test_normal_detach_exits_without_recovery(self):
        socket = self.endpoint()
        self.env['ERM_TMUX_OUTER_SOCKET'] = str(socket)
        result = self.run_helper('term1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events('test-shell'), [])
        self.assertNotIn('not available', result.stdout)
        self.assertEqual([r['args'] for r in self.events('tmux')], [
            ['-N', '-S', str(socket), 'has-session', '-t', '=term1'],
            ['-N', '-S', str(socket), 'attach-session', '-E', '-t', '=term1'],
        ])
        for row in self.events('tmux'):
            self.assertIsNone(row['TMUX'])
            self.assertIsNone(row['TMUX_PANE'])

    def test_retry_from_old_shell_uses_current_wm_endpoint_and_executable(self):
        socket = self.endpoint('new outer.sock')
        tmux = self.tmux_program('new tmux')
        self.env.update(ERM_TMUX_OUTER_SOCKET='/stale/outer.sock', ERM_TMUX_PATH='/stale/tmux',
                        ERM_TEST_WM=json.dumps({'ERM_TMUX_OUTER_SOCKET': str(socket),
                                               'ERM_TMUX_PATH': str(tmux)}))
        self.env.pop('ERM_MANAGED_SESSION')
        result = self.run_helper('--attach', 'term1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events('xterm'), [])
        self.assertEqual(self.events('test-shell'), [])
        self.assertEqual(self.events('tmux'), [])
        self.assertEqual([r['args'] for r in self.events('new tmux')], [
            ['-N', '-S', str(socket), 'has-session', '-t', '=term1'],
            ['-N', '-S', str(socket), 'attach-session', '-E', '-t', '=term1'],
        ])

    def test_missing_configured_tmux_executable_leaves_shell(self):
        self.env.update(ERM_TMUX_OUTER_SOCKET=str(self.endpoint()), ERM_TMUX_PATH='/missing/tmux')
        self.assert_recovery(self.run_helper('term1'), 'configured tmux executable is unavailable')
        self.assertEqual(self.events('tmux'), [])

    def test_named_workspace_without_managed_marker_never_creates_default_server(self):
        self.env.pop('ERM_MANAGED_SESSION')
        result = self.run_helper('term1')
        self.assert_recovery(result, 'has not published its outer tmux endpoint')
        self.assertEqual(self.events('tmux'), [])
        self.assertEqual(self.events()[0]['command'], 'xterm')

    def test_old_shell_without_markers_uses_endpoint_published_in_wm(self):
        self.env.pop('ERM_MANAGED_SESSION')
        socket = self.endpoint('current outer.sock')
        self.env['ERM_TEST_WM'] = json.dumps({'ERM_TMUX_OUTER_SOCKET': str(socket)})
        result = self.run_helper('term1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_exact_attachment(socket)
        self.assertEqual(self.events('test-shell'), [])
        for row in self.events('tmux'):
            self.assertIsNone(row['TMUX'])
            self.assertIsNone(row['TMUX_PANE'])

    def test_plain_terminal_remains_available_without_runtime(self):
        self.env.pop('ERM_MANAGED_SESSION')
        result = self.run_helper('--plain')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events('tmux'), [])
        self.assertEqual(self.events('herbstclient'), [])
        terminal, = self.events('xterm')
        self.assertNotIn('-e', terminal['args'])
        self.assertIn('xterm-256color', terminal['args'])

    def test_invalid_session_name_does_not_execute_commands(self):
        result = self.run_helper('--attach', 'term1;echo unexpected')
        self.assertEqual(result.returncode, 2)
        self.assertIn('Invalid terminal name', result.stderr)
        self.assertEqual(self.events(), [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
