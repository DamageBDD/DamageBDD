#!/usr/bin/env python3
"""Compile and exercise erm_display managed-session pinning without an X server."""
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
ERL = os.environ.get('ERL', 'erl')
ERLC = os.environ.get('ERLC', 'erlc')

EVALUATE = r'''
Config = [{environment_fallback, true}, {x11, [
    {socket_dir, os:getenv("ERM_TEST_SOCKETS")},
    {authority_paths, [os:getenv("ERM_TEST_OTHER_AUTH")]},
    {probe_commands, [os:getenv("ERM_TEST_PROBE")]},
    {probe_timeout_ms, 1000}]}],
application:set_env(erm, display, Config),
Mode = case os:getenv("ERM_TEST_DM_MODE") of
    "greeter" -> greeter;
    "session_host" -> session_host;
    _ -> disabled
end,
application:set_env(erm, display_manager, #{mode => Mode}),
Result = erm_display:ensure(),
Expected = os:getenv("ERM_TEST_EXPECT"),
case {Expected, Result} of
    {"error", {error, _}} -> io:format("expected_error~n"), halt(0);
    {"ok", {ok, Session}} ->
        ":77" = proplists:get_value(display, Session),
        Authority = os:getenv("ERM_TEST_EXPECT_AUTH"),
        Authority = proplists:get_value(xauthority, Session),
        ":77" = os:getenv("DISPLAY"),
        Authority = os:getenv("XAUTHORITY"),
        {ok, ChildEnv} = erm_display:child_env(),
        ":77" = proplists:get_value("DISPLAY", ChildEnv),
        Authority = proplists:get_value("XAUTHORITY", ChildEnv),
        io:format("managed_ok~n"), halt(0);
    {"legacy", {ok, Session}} ->
        ":2" = proplists:get_value(display, Session),
        Other = os:getenv("ERM_TEST_OTHER_AUTH"),
        Other = proplists:get_value(xauthority, Session),
        io:format("legacy_ok~n"), halt(0);
    _ -> io:format("unexpected: ~p~n", [Result]), halt(2)
end.
'''


class ManagedDisplayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not shutil.which(ERL) or not shutil.which(ERLC):
            raise unittest.SkipTest('Erlang required; set ERL and ERLC or add them to PATH')
        cls.build = tempfile.TemporaryDirectory(prefix='erm-display-ebin-')
        env = dict(os.environ, ERL_FLAGS='+S 1:1 +A 1')
        subprocess.run([ERLC, '-Werror', '-o', cls.build.name, str(APP / 'src' / 'erm_display.erl')],
                       env=env, check=True, capture_output=True, text=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='erm-display-test-')
        self.root = Path(self.tmp.name)
        self.auth = self.root / 'Xauthority'
        self.auth.write_text('test-managed-cookie-placeholder')
        self.auth.chmod(0o600)
        self.other = self.root / 'other-authority'
        self.other.write_text('test-other-cookie-placeholder')
        self.other.chmod(0o600)
        self.sockets = self.root / 'sockets'
        self.sockets.mkdir()
        # A discoverable alternate display exists, but must never be adopted
        # during a managed login. The recorder accepts it without real X IPC.
        os.mknod(self.sockets / 'X2', stat.S_IFSOCK | 0o600)
        self.log = self.root / 'probes.jsonl'
        self.probe = self.root / 'probe'
        self.probe.write_text('#!' + sys.executable + '\n' + r'''
import json, os, sys
with open(os.environ['ERM_TEST_LOG'], 'a') as f:
    f.write(json.dumps([os.environ.get('DISPLAY'), os.environ.get('XAUTHORITY')]) + '\n')
if os.environ.get('ERM_TEST_FAIL_MANAGED') == '1' and os.environ.get('DISPLAY') == ':77':
    sys.exit(1)
'''.lstrip())
        self.probe.chmod(0o755)
        self.env = dict(os.environ, HOME=str(self.root), DISPLAY=':77', XAUTHORITY=str(self.auth),
                        XDG_RUNTIME_DIR=str(self.root), ERM_MANAGED_SESSION='1',
                        ERM_TEST_EXPECT_AUTH=str(self.auth), ERM_TEST_OTHER_AUTH=str(self.other),
                        ERM_TEST_SOCKETS=str(self.sockets), ERM_TEST_PROBE=str(self.probe),
                        ERM_TEST_LOG=str(self.log), ERM_TEST_EXPECT='ok')
        for key in ('ERL_FLAGS', 'ERL_AFLAGS', 'ERL_ZFLAGS', 'ERM_TEST_DM_MODE', 'ERM_TEST_FAIL_MANAGED'):
            self.env.pop(key, None)

    def tearDown(self):
        self.tmp.cleanup()

    def run_detection(self, expected='ok'):
        self.env['ERM_TEST_EXPECT'] = expected
        result = subprocess.run([ERL, '+S', '1:1', '+A', '1', '-noshell', '-noinput',
                                 '-pa', self.build.name, '-eval', EVALUATE],
                                env=self.env, cwd=self.root, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_managed_pair_remains_installed_and_is_only_probe(self):
        self.assertEqual(self.run_detection(), [[':77', str(self.auth)]])

    def test_failed_managed_pair_never_uses_working_alternate(self):
        self.env['ERM_TEST_FAIL_MANAGED'] = '1'
        self.assertEqual(self.run_detection('error'), [[':77', str(self.auth)]])

    def test_legacy_discovery_control_uses_alternate(self):
        self.env.pop('ERM_MANAGED_SESSION')
        self.assertEqual(self.run_detection('legacy'), [[':2', str(self.other)]])

    def test_greeter_mode_pins_without_managed_flag(self):
        self.env.pop('ERM_MANAGED_SESSION')
        self.env['ERM_TEST_DM_MODE'] = 'greeter'
        self.assertEqual(self.run_detection(), [[':77', str(self.auth)]])

    def test_session_host_mode_pins_without_managed_flag(self):
        self.env.pop('ERM_MANAGED_SESSION')
        self.env['ERM_TEST_DM_MODE'] = 'session_host'
        self.assertEqual(self.run_detection(), [[':77', str(self.auth)]])

    def test_missing_authority_fails_before_probe(self):
        self.env.pop('XAUTHORITY')
        self.assertEqual(self.run_detection('error'), [])

    def test_public_authority_fails_before_probe(self):
        self.auth.chmod(0o644)
        self.assertEqual(self.run_detection('error'), [])

    def test_symlink_authority_fails_before_probe(self):
        link = self.root / 'authority-link'
        link.symlink_to(self.auth)
        self.env['XAUTHORITY'] = str(link)
        self.assertEqual(self.run_detection('error'), [])

    def test_public_runtime_fails_before_probe(self):
        self.root.chmod(0o755)
        self.assertEqual(self.run_detection('error'), [])

    def test_remote_display_fails_before_probe(self):
        self.env['DISPLAY'] = 'remote:77'
        self.assertEqual(self.run_detection('error'), [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
