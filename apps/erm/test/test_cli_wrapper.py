"""Hermetic tests for the installed ERM wrapper; no service or VM is started."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


WRAPPER = Path(__file__).resolve().parents[1] / "packaging" / "userspace" / "erm"
RECORDER = r'''#!/usr/bin/env python3
import json, os, pathlib, subprocess, sys
name = pathlib.Path(sys.argv[0]).name
with open(os.environ['TEST_RECORD'], 'a') as out:
    out.write(json.dumps({'name': name, 'argv': sys.argv[1:],
                         'env': dict(os.environ)}) + '\n')
if name == 'timeout':
    args = sys.argv[1:]
    if args[:1] == ['-k']:
        args = args[2:]
    args = args[1:]
    sys.exit(subprocess.call(args))
if name == 'systemctl':
    sys.exit(int(os.environ.get('TEST_SYSTEMCTL_EXIT', '0')))
if name == 'erm-session':
    sys.exit(int(os.environ.get('TEST_SESSION_EXIT', '0')))
sys.exit(int(os.environ.get('TEST_CHILD_EXIT', '0')))
'''


class CLIWrapperTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="erm wrapper ")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        # Parentheses, spaces and a literal dollar sign must survive root
        # discovery and every executable/path argument unchanged.
        self.root = self.base / "release (desktop) $literal"
        self.bin = self.root / "bin"
        self.bin.mkdir(parents=True)
        self.wrapper = self.bin / "erm"
        shutil.copy2(WRAPPER, self.wrapper)
        self.wrapper.chmod(0o755)
        self.release = self.root / "releases" / "1.2.3+test"
        self.release.mkdir(parents=True)
        self.metadata = self.root / "releases" / "start_erl.data"
        self.metadata.write_text("27.3.4 1.2.3+test")  # relx omits a newline
        for name in ("start.boot", "desktop_clean.boot"):
            (self.release / name).write_bytes(b"fake boot")
        self.ertsbin = self.root / "erts-27.3.4" / "bin"
        self.ertsbin.mkdir(parents=True)
        (self.root / "lib" / "erm-1.2.3" / "ebin").mkdir(parents=True)
        self.fakebin = self.base / "test executables"
        self.fakebin.mkdir()
        self.record = self.base / "calls.jsonl"
        for path in (self.ertsbin / "erlexec", self.bin / "erm-user", self.bin / "erm-session",
                     self.bin / "erm-login-manager",
                     self.fakebin / "systemctl", self.fakebin / "timeout"):
            path.write_text(RECORDER)
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.fakebin) + os.pathsep + os.environ["PATH"],
                        TEST_RECORD=str(self.record))
        for name in ("ERL_FLAGS", "ERL_AFLAGS", "ERL_ZFLAGS", "ERL_LIBS",
                     "ERL_EPMD_ADDRESS", "ERL_EPMD_PORT", "ERL_INETRC",
                     "ERL_OTP27_FLAGS", "ERL_OTP28_FLAGS", "ERL_OTP29_FLAGS"):
            self.env[name] = "must not reach a child VM"

    def run_cli(self, *args, entry=None, env=None):
        return subprocess.run([str(entry or self.wrapper), *args], env=env or self.env,
                              capture_output=True, text=True, timeout=5)

    def calls(self):
        if not self.record.exists(): return []
        return [json.loads(line) for line in self.record.read_text().splitlines()]

    def test_help_default_does_not_require_release(self):
        self.metadata.unlink()
        result = self.run_cli()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("erm <app>", result.stdout)
        self.assertIn("shell [--reconnect]", result.stdout)
        self.assertIn("locate status", result.stdout)
        self.assertIn("locate reload", result.stdout)
        self.assertEqual([], self.calls())

    def test_help_options(self):
        for option in ("help", "--help", "-h"):
            with self.subTest(option=option):
                self.assertEqual(0, self.run_cli(option).returncode)
        self.assertEqual([], self.calls())

    def test_offline_apps_uses_bundled_clean_vm(self):
        result = self.run_cli("apps")
        self.assertEqual(0, result.returncode, result.stderr)
        call, = self.calls()
        self.assertEqual("erlexec", call["name"])
        args = call["argv"]
        self.assertEqual(str(self.release / "desktop_clean"), args[args.index("-boot") + 1])
        self.assertEqual(["erm_cli", "main", "-extra", "apps"], args[args.index("-run") + 1:])
        self.assertEqual("false", args[args.index("-start_epmd") + 1])
        self.assertIn("-noshell", args)
        self.assertIn("-noinput", args)
        self.assertNotIn("-eval", args)
        self.assertNotIn("-config", args)
        self.assertNotIn("-args_file", args)
        self.assertNotIn("-name", args)
        self.assertNotIn("-sname", args)
        self.assertEqual(str(self.root), call["env"]["ROOTDIR"])
        self.assertEqual(str(self.ertsbin), call["env"]["BINDIR"])
        self.assertEqual(self.env["PATH"], call["env"]["ERM_USER_DESKTOP_PATH"])
        self.assertEqual("beam", call["env"]["EMU"])
        for name in ("ERL_FLAGS", "ERL_AFLAGS", "ERL_ZFLAGS", "ERL_LIBS",
                     "ERL_EPMD_ADDRESS", "ERL_EPMD_PORT", "ERL_INETRC",
                     "ERL_OTP27_FLAGS", "ERL_OTP28_FLAGS", "ERL_OTP29_FLAGS"):
            self.assertNotIn(name, call["env"])

    def test_version_flags_scrub_is_not_tied_to_current_otp(self):
        env = dict(self.env, ERL_OTP12345_FLAGS="-eval halt().", ERL_OTP29_FLAGS_OTHER="preserve")
        result = self.run_cli("apps", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        call, = self.calls()
        self.assertNotIn("ERL_OTP12345_FLAGS", call["env"])
        self.assertEqual("preserve", call["env"]["ERL_OTP29_FLAGS_OTHER"])

    def test_shorthand_is_normalized_without_service_restart(self):
        result = self.run_cli("lens")
        self.assertEqual(0, result.returncode, result.stderr)
        call, = self.calls()
        self.assertEqual("erlexec", call["name"])
        self.assertEqual(["open", "lens"], call["argv"][call["argv"].index("-extra") + 1:])

    def test_games_action_is_a_fixed_open_request(self):
        for args in (("games",), ("games-ecai",), ("open", "games-ecai")):
            with self.subTest(args=args):
                result = self.run_cli(*args)
                self.assertEqual(0, result.returncode, result.stderr)
                call = self.calls()[-1]
                self.assertEqual(["open", args[-1]], call["argv"][call["argv"].index("-extra") + 1:])
        self.assertEqual(3, len(self.calls()))

    def test_locate_open_and_watcher_commands(self):
        unit = WRAPPER.with_name("erm-user.service").read_text().splitlines()
        self.assertIn("ExecReload=/opt/erm-user/bin/erm locate reload", unit)
        for args, expected in ((["locate"], ["open", "locate"]),
                               (["locate", "status"], ["locate", "status"]),
                               (["locate", "reload"], ["locate", "reload"])):
            with self.subTest(args=args):
                self.record.unlink(missing_ok=True)
                result = self.run_cli(*args)
                self.assertEqual(0, result.returncode, result.stderr)
                call, = self.calls()
                self.assertEqual("erlexec", call["name"])
                self.assertEqual(expected, call["argv"][call["argv"].index("-extra") + 1:])

    def test_explicit_app_argument_remains_literal(self):
        sentinel = self.base / "must-not-exist"
        value = "$(touch '" + str(sentinel) + "'); -eval halt(). `false`"
        result = self.run_cli("open", value)
        self.assertEqual(0, result.returncode, result.stderr)
        call, = self.calls()
        self.assertEqual(["open", value], call["argv"][call["argv"].index("-extra") + 1:])
        self.assertFalse(sentinel.exists())

    def test_option_like_unknown_app_stays_after_extra(self):
        self.assertEqual(0, self.run_cli("-eval").returncode)
        call, = self.calls()
        self.assertEqual(["open", "-eval"], call["argv"][call["argv"].index("-extra") + 1:])

    def test_installed_symlink_resolves_same_release(self):
        link = self.fakebin / "erm"
        link.symlink_to(self.wrapper)
        result = self.run_cli("apps", entry=link)
        self.assertEqual(0, result.returncode, result.stderr)
        call, = self.calls()
        self.assertEqual(str(self.root), call["env"]["ROOTDIR"])

    def test_shell_alias_preserved_before_symlink_resolution(self):
        alias = self.fakebin / "erm-shell"
        alias.symlink_to(self.wrapper)
        result = self.run_cli("--reconnect", entry=alias)
        self.assertEqual(0, result.returncode, result.stderr)
        call, = self.calls()
        self.assertEqual("erm-user", call["name"])
        self.assertEqual(["shell", "--reconnect"], call["argv"])
        self.assertNotIn("ERL_FLAGS", call["env"])
        self.assertNotIn("ERL_OTP27_FLAGS", call["env"])
        self.assertNotIn("ERL_OTP28_FLAGS", call["env"])
        self.assertNotIn("ERL_OTP29_FLAGS", call["env"])

    def test_shell_alias_default_and_help(self):
        alias = self.bin / "erm-shell"
        alias.symlink_to("erm")
        self.assertEqual(0, self.run_cli(entry=alias).returncode)
        call, = self.calls()
        self.assertEqual(["shell"], call["argv"])
        self.record.unlink()
        self.assertEqual(0, self.run_cli("--help", entry=alias).returncode)
        self.assertEqual([], self.calls())

    def test_same_release_helper_commands_and_exit_status(self):
        for args in (("shell",), ("shell", "--reconnect"), ("logs",), ("check",), ("credentials",)):
            with self.subTest(args=args):
                self.record.unlink(missing_ok=True)
                result = self.run_cli(*args, env=dict(self.env, TEST_CHILD_EXIT="17"))
                self.assertEqual(17, result.returncode)
                call, = self.calls()
                self.assertEqual("erm-user", call["name"])
                self.assertEqual(list(args), call["argv"])

    def test_bad_argument_counts_rejected_before_executing(self):
        for args in (("open",), ("open", ""), ("open", "lens", "extra"), ("lens", "extra"),
                     ("locate", "reload", "extra"), ("locate", "status", "extra"),
                     ("locate", "stop"), ("locate", "status\nreload"), ("locate", ""),
                     ("apps", "extra"), ("start", "extra"), ("help", "extra"),
                     ("shell", "--force"), ("shell", "--reconnect", "extra")):
            with self.subTest(args=args):
                self.assertEqual(64, self.run_cli(*args).returncode)
        self.assertEqual([], self.calls())

    def test_metadata_traversal_and_extra_fields_rejected(self):
        for contents in ("27.3.4 ..", ".. 1.2.3+test", "27.3.4 ../outside", "27.3.4 .",
                         "27/other 1.2.3+test", "27.3.4 1.2.3+test injected", "", "27.3.4"):
            with self.subTest(contents=contents):
                self.metadata.write_text(contents)
                result = self.run_cli("apps")
                self.assertEqual(65, result.returncode, result.stderr)
        self.assertEqual([], self.calls())

    def test_missing_metadata_is_actionable(self):
        self.metadata.unlink()
        result = self.run_cli("lens")
        self.assertEqual(66, result.returncode)
        self.assertIn("start_erl.data", result.stderr)
        self.assertEqual([], self.calls())

    def test_missing_clean_boot_fails_closed(self):
        (self.release / "desktop_clean.boot").unlink()
        result = self.run_cli("apps")
        self.assertEqual(66, result.returncode)
        self.assertIn("desktop_clean", result.stderr)
        self.assertEqual([], self.calls())

    def test_missing_bundled_erts_does_not_use_system_erl(self):
        (self.ertsbin / "erlexec").unlink()
        result = self.run_cli("apps")
        self.assertEqual(66, result.returncode)
        self.assertIn("bundled ERTS", result.stderr)
        self.assertEqual([], self.calls())

    def test_status_is_bounded_and_survives_damaged_release(self):
        self.metadata.unlink()
        result = self.run_cli("status", env=dict(self.env, TEST_SYSTEMCTL_EXIT="3"))
        self.assertEqual(3, result.returncode)
        timeout, systemctl = self.calls()
        self.assertEqual(["-k", "2s", "15s", "systemctl"], timeout["argv"][:4])
        self.assertEqual(["--user", "--no-pager", "status", "erm-user.service"], systemctl["argv"])

    def test_stop_is_bounded(self):
        result = self.run_cli("stop")
        self.assertEqual(0, result.returncode, result.stderr)
        timeout, systemctl = self.calls()
        self.assertEqual(["-k", "2s", "15s", "systemctl"], timeout["argv"][:4])
        self.assertEqual(["--user", "stop", "erm-user.service"], systemctl["argv"])

    def test_native_dm_and_session_helpers_do_not_need_release_metadata(self):
        self.metadata.unlink()
        for args, name, expected in (
                (("dm",), "erm-login-manager", []),
                (("dm", "restore", "--yes"), "erm-login-manager", ["restore", "--yes"]),
                (("dm", "check"), "erm-login-manager", ["check"]),
                (("session", "check"), "erm-session", ["check"])):
            self.record.unlink(missing_ok=True)
            result = self.run_cli(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
            call, = self.calls()
            self.assertEqual((call["name"], call["argv"]), (name, expected))
        self.record.unlink()
        result = self.run_cli("session", "tty")
        self.assertEqual(result.returncode, 64)
        self.assertIn("erm-session tty", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_native_session_start_preserves_workbench_dispatch(self):
        for args in (("session",), ("session", "start")):
            self.record.unlink(missing_ok=True)
            self.assertEqual(self.run_cli(*args).returncode, 0)
            session, _, service = self.calls()
            self.assertEqual(session["argv"], ["ensure"])
            self.assertEqual(service["argv"], ["--user", "is-active", "--quiet", "erm-user.service"])
        self.record.unlink()
        self.assertEqual(self.run_cli("work", "--help").returncode, 0)
        call, = self.calls()
        self.assertEqual(call["argv"][-4:], ["erm_work", "main", "-extra", "--help"])

    def test_start_imports_session_and_confirms_running(self):
        result = self.run_cli("start")
        self.assertEqual(0, result.returncode, result.stderr)
        session, timeout, systemctl = self.calls()
        self.assertEqual("erm-session", session["name"])
        self.assertEqual(["ensure"], session["argv"])
        self.assertEqual(["--user", "is-active", "--quiet", "erm-user.service"], systemctl["argv"])
        self.assertIn("running", result.stdout)

    def test_skipped_graphical_start_has_useful_failure(self):
        result = self.run_cli("start", env=dict(self.env, TEST_SYSTEMCTL_EXIT="3"))
        self.assertEqual(69, result.returncode)
        self.assertIn("graphical session", result.stderr)
        self.assertIn("erm check", result.stderr)

    def test_start_preserves_helper_failure(self):
        result = self.run_cli("start", env=dict(self.env, TEST_SESSION_EXIT="73"))
        self.assertEqual(73, result.returncode)
        self.assertIn("erm check", result.stderr)
        session, = self.calls()
        self.assertEqual("erm-session", session["name"])

    def test_missing_helper_is_reported(self):
        (self.bin / "erm-user").unlink()
        result = self.run_cli("shell")
        self.assertEqual(66, result.returncode)
        self.assertIn("same-release erm-user", result.stderr)


if __name__ == "__main__": unittest.main()
