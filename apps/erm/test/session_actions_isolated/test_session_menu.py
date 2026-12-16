#!/usr/bin/env python3
"""Exercise session choices with command fixtures and real PTY input."""
import hashlib
import ctypes
from ctypes.util import find_library
import json
import os
from pathlib import Path
import pty
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import time
import unittest


SOURCE = Path(__file__).resolve().parents[2] / "priv/herbstluftwm/bin/session-menu"
FIXTURE = r'''
import json, os, pathlib, sys, time
name = pathlib.Path(sys.argv[0]).name
with open(os.environ['ERM_MENU_TEST_LOG'], 'a') as stream:
    stream.write(json.dumps([name, *sys.argv[1:]]) + '\n')
if name == 'erm-desktop':
    if sys.argv[1:] == ['switch-targets']:
        print(os.environ.get('ERM_MENU_TEST_TARGETS', ''))
        raise SystemExit(int(os.environ.get('ERM_MENU_TEST_LIST_EXIT', '0')))
    if sys.argv[1] == 'switch-user':
        print('Switch failed because the source session could not be locked.', file=sys.stderr)
        raise SystemExit(int(os.environ.get('ERM_MENU_TEST_ACTION_EXIT', '0')))
    raise SystemExit(64)
if name == 'erm-menu':
    pathlib.Path(os.environ['ERM_MENU_TEST_STDIN']).write_text(sys.stdin.read())
    marker = os.environ.get('ERM_MENU_TEST_WAIT')
    if marker:
        pathlib.Path(marker + '.ready').write_text('ready')
        deadline = time.monotonic() + 10
        while not pathlib.Path(marker).exists():
            if time.monotonic() > deadline:
                raise SystemExit(1)
            time.sleep(.01)
    print(os.environ.get('ERM_MENU_TEST_CHOICE', '0'))
    raise SystemExit(int(os.environ.get('ERM_MENU_TEST_DIALOG_EXIT', '0')))
if name == 'xmessage':
    raise SystemExit(int(os.environ.get('ERM_MENU_TEST_DIALOG_EXIT', '0')))
if name == 'xterm':
    if '--tty-prompt' in sys.argv:
        path = pathlib.Path(sys.argv[sys.argv.index('--tty-prompt') + 1])
        # The parent created this private result channel before launch.
        assert path.stat().st_mode & 0o777 == 0o600
        assert path.parent.stat().st_mode & 0o777 == 0o700
        path.write_text(os.environ.get('ERM_MENU_TEST_TTY_RESULT', 'cancel\n'))
    raise SystemExit(int(os.environ.get('ERM_MENU_TEST_DIALOG_EXIT', '0')))
if name in ('systemctl', 'herbstclient'):
    raise SystemExit(int(os.environ.get('ERM_MENU_TEST_ACTION_EXIT', '0')))
if name == 'notify-send':
    raise SystemExit(int(os.environ.get('ERM_MENU_TEST_NOTIFY_EXIT', '0')))
'''


class SessionMenuTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm-session-menu-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / "commands with spaces"
        self.bin.mkdir()
        self.menu = self.bin / "erm-session-menu"
        shutil.copyfile(SOURCE, self.menu)
        self.command("erm-desktop")
        self.runtime = self.root / "runtime"
        self.runtime.mkdir(mode=0o700)
        self.log = self.root / "commands.jsonl"
        self.stdin = self.root / "dialog-stdin"
        self.env = {"PATH": str(self.bin), "DISPLAY": ":77", "XDG_RUNTIME_DIR": str(self.runtime),
                    "HOME": str(self.root), "ERM_HLWM_SESSION_TOKEN": "session-one",
                    "ERM_MENU_TEST_LOG": str(self.log), "ERM_MENU_TEST_STDIN": str(self.stdin)}
        for name in ("systemctl", "herbstclient", "notify-send"):
            self.command(name)

    def command(self, name):
        path = self.bin / name
        path.write_text("#!" + sys.executable + "\n" + FIXTURE)
        path.chmod(0o755)

    def run_menu(self, *args):
        return subprocess.run([sys.executable, str(self.menu), *args], env=self.env,
                              capture_output=True, text=True, timeout=10)

    def records(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def actions(self):
        return [row for row in self.records() if row[0] in ("systemctl", "herbstclient")
                or row[:2] == ["erm-desktop", "switch-user"]]

    def dialog(self, name):
        return next(row for row in self.records() if row[0] == name)

    def test_native_restart_requests_only_the_fixed_user_runtime(self):
        self.command("erm-menu")
        self.env["ERM_MENU_TEST_CHOICE"] = "2"
        result = self.run_menu()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual([["systemctl", "--user", "--no-block", "restart", "erm-user.service"]], self.actions())
        self.assertEqual(["erm-menu", "session"], self.dialog("erm-menu"))
        self.assertEqual("Cancel\nSwitch user\nRestart ERM\nQuit session\n", self.stdin.read_text())
        self.assertIn("restart requested", result.stderr)

    def test_native_quit_requests_cleanup_through_window_manager_exit(self):
        self.command("erm-menu")
        self.env["ERM_MENU_TEST_CHOICE"] = "3"
        result = self.run_menu()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual([["herbstclient", "quit"]], self.actions())
        self.assertEqual(["erm-menu", "session"], self.dialog("erm-menu"))

    def test_fallback_only_when_native_menu_is_unavailable(self):
        self.command("erm-menu")
        self.command("xmessage")
        for status in ("1", "2", "69"):
            self.log.unlink(missing_ok=True)
            self.env.update(ERM_MENU_TEST_DIALOG_EXIT=status, ERM_MENU_TEST_CHOICE="3")
            result = self.run_menu()
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual([], self.actions())
            self.assertEqual(status == "69", any(row[0] == "xmessage" for row in self.records()))
        dialog = self.dialog("xmessage")
        explanation = dialog[-1]
        self.assertIn("Restart ERM keeps this desktop open.", explanation)
        self.assertIn("all its graphical apps", explanation)
        self.assertIn("returns to the login screen", explanation)

    def test_native_cancel_error_custom_key_and_unknown_output_never_act(self):
        self.command("erm-menu")
        for choice, status in [("0", "0"), ("2", "1"), ("2", "10"), ("2", "2"),
                               ("-1", "0"), ("2\n1", "0"), ("$(touch injected)", "0")]:
            with self.subTest(choice=choice, status=status):
                self.env.update(ERM_MENU_TEST_CHOICE=choice, ERM_MENU_TEST_DIALOG_EXIT=status)
                result = self.run_menu()
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual([], self.actions())

    def test_native_switch_keeps_desktop_and_passes_selected_session_id(self):
        self.command("erm-menu")
        self.env.update(ERM_MENU_TEST_TARGETS="c17\tbob\n-option\tmallory\nc18\tname,buttons:20\nc19\tamy",
                        ERM_MENU_TEST_CHOICE="3")
        result = self.run_menu()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["Cancel", "Switch user", "Switch to bob", "Switch to amy",
                          "Restart ERM", "Quit session"], self.stdin.read_text().splitlines())
        self.assertEqual([["erm-desktop", "switch-user", "c19"]], self.actions())

    def test_generic_switch_still_available_on_failed_discovery(self):
        self.command("erm-menu")
        self.env.update(ERM_MENU_TEST_TARGETS="c3\talice", ERM_MENU_TEST_LIST_EXIT="1", ERM_MENU_TEST_CHOICE="1")
        result = self.run_menu()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertNotIn("alice", self.stdin.read_text())
        self.assertEqual([["erm-desktop", "switch-user"]], self.actions())

    def test_xmessage_named_switch_failure_reports_reason_without_logout(self):
        self.command("xmessage")
        self.env.update(ERM_MENU_TEST_TARGETS="c12\talice", ERM_MENU_TEST_DIALOG_EXIT="40",
                        ERM_MENU_TEST_ACTION_EXIT="1")
        result = self.run_menu()
        self.assertEqual(1, result.returncode)
        self.assertEqual([["erm-desktop", "switch-user", "c12"]], self.actions())
        self.assertIn("source session could not be locked", result.stderr)
        dialog = self.dialog("xmessage")
        self.assertIn("Switch to alice:40", dialog[dialog.index("-buttons") + 1])

    def test_xterm_validates_switch_target_against_presented_choices(self):
        self.command("xterm")
        self.env["ERM_MENU_TEST_TARGETS"] = "c12\talice"
        for word, expected in [("switch", [["erm-desktop", "switch-user"]]),
                               ("switch:c12", [["erm-desktop", "switch-user", "c12"]]), ("switch:c99", [])]:
            with self.subTest(word=word):
                self.log.unlink(missing_ok=True)
                self.env["ERM_MENU_TEST_TTY_RESULT"] = word + "\n"
                result = self.run_menu()
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(expected, self.actions())

    def test_xmessage_restart_quit_cancel_and_errors(self):
        self.command("xmessage")
        for status, expected in [("0", []), ("1", []), ("99", []), ("30", [["erm-desktop", "switch-user"]]),
                                 ("10", [["systemctl", "--user", "--no-block", "restart", "erm-user.service"]]),
                                 ("20", [["herbstclient", "quit"]])]:
            with self.subTest(status=status):
                self.log.unlink(missing_ok=True)
                self.env["ERM_MENU_TEST_DIALOG_EXIT"] = status
                result = self.run_menu()
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(expected, self.actions())
                call = self.dialog("xmessage")
                self.assertEqual("Cancel", call[call.index("-default") + 1])
                self.assertIn("\\n<Key>Escape: exit(0)", call[call.index("-xrm") + 1])

    def test_xmessage_escape_translation_survives_real_xrm_parser(self):
        library = find_library("X11")
        if not library:
            self.skipTest("libX11 is needed for the real Xrm parser check")
        self.command("xmessage")
        result = self.run_menu()
        self.assertEqual(0, result.returncode, result.stderr)
        call = self.dialog("xmessage")
        resource = call[call.index("-xrm") + 1]
        lib = ctypes.CDLL(library)

        class Value(ctypes.Structure):
            _fields_ = [("size", ctypes.c_uint), ("addr", ctypes.c_void_p)]

        lib.XrmInitialize()
        lib.XrmPutLineResource.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_char_p]
        lib.XrmGetResource.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p,
                                      ctypes.POINTER(ctypes.c_char_p), ctypes.POINTER(Value)]
        lib.XrmGetResource.restype = ctypes.c_int
        lib.XrmDestroyDatabase.argtypes = [ctypes.c_void_p]
        database = ctypes.c_void_p()
        try:
            lib.XrmPutLineResource(ctypes.byref(database), resource.encode())
            kind, value = ctypes.c_char_p(), Value()
            found = lib.XrmGetResource(database, b"xmessage.form.message.translations",
                                      b"Xmessage.Form.Text.Translations", ctypes.byref(kind), ctypes.byref(value))
            self.assertTrue(found)
            self.assertEqual(b"#override\n<Key>Escape: exit(0)\0", ctypes.string_at(value.addr, value.size))
        finally:
            lib.XrmDestroyDatabase(database)

    def test_xterm_fallback_uses_private_word_result_and_cleans_it(self):
        self.command("xterm")
        self.env["ERM_MENU_TEST_TTY_RESULT"] = "restart\n"
        result = self.run_menu()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual([["systemctl", "--user", "--no-block", "restart", "erm-user.service"]], self.actions())
        call = self.dialog("xterm")
        choice_path = Path(call[call.index("--tty-prompt") + 1])
        self.assertFalse(choice_path.parent.exists())
        self.assertEqual([], list((self.runtime / "erm-session-menu").glob("prompt-*")))

    def test_xterm_close_failure_and_invalid_result_cancel(self):
        self.command("xterm")
        for result_text, status in [("", "0"), ("cancel\n", "0"), ("quit\n", "1"),
                                    ("quit", "0"), ("quit\nrestart\n", "0"), ("$(touch injected)\n", "0")]:
            with self.subTest(result_text=result_text, status=status):
                self.env.update(ERM_MENU_TEST_TTY_RESULT=result_text, ERM_MENU_TEST_DIALOG_EXIT=status)
                result = self.run_menu()
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual([], self.actions())

    def test_failed_restart_reports_failure_without_quit_fallback(self):
        self.command("erm-menu")
        self.env.update(ERM_MENU_TEST_CHOICE="2", ERM_MENU_TEST_ACTION_EXIT="5")
        result = self.run_menu()
        self.assertEqual(1, result.returncode)
        self.assertEqual([["systemctl", "--user", "--no-block", "restart", "erm-user.service"]], self.actions())
        self.assertIn("could not be requested", result.stderr)
        self.assertTrue(any(row[0] == "notify-send" for row in self.records()))

    def test_failed_quit_does_not_restart_or_terminate_login(self):
        self.command("erm-menu")
        self.env.update(ERM_MENU_TEST_CHOICE="3", ERM_MENU_TEST_ACTION_EXIT="5")
        result = self.run_menu()
        self.assertEqual(1, result.returncode)
        self.assertEqual([["herbstclient", "quit"]], self.actions())

    def test_failed_notification_falls_back_to_visible_error_dialog(self):
        self.command("erm-menu")
        self.command("xmessage")
        self.env.update(ERM_MENU_TEST_CHOICE="2", ERM_MENU_TEST_ACTION_EXIT="5", ERM_MENU_TEST_NOTIFY_EXIT="1")
        result = self.run_menu()
        self.assertEqual(1, result.returncode)
        self.assertEqual([["systemctl", "--user", "--no-block", "restart", "erm-user.service"]], self.actions())
        dialog = next(row for row in self.records() if row[0] == "xmessage")
        self.assertEqual("Close:0", dialog[dialog.index("-buttons") + 1])

    def test_missing_ui_or_display_never_performs_an_action(self):
        result = self.run_menu()
        self.assertNotEqual(0, result.returncode)
        self.assertEqual([], self.actions())
        self.command("erm-menu")
        self.env.pop("DISPLAY")
        result = self.run_menu()
        self.assertEqual(69, result.returncode)
        self.assertEqual([], self.actions())

    def test_readable_owned_xdg_parent_is_accepted_with_private_child(self):
        self.runtime.chmod(0o755)
        self.command("erm-menu")
        result = self.run_menu()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(0o700, (self.runtime / "erm-session-menu").stat().st_mode & 0o777)

    def test_unsafe_runtime_and_lock_symlink_fail_without_actions(self):
        self.command("erm-menu")
        self.env["ERM_MENU_TEST_CHOICE"] = "3"
        self.runtime.chmod(0o777)
        result = self.run_menu()
        self.assertNotEqual(0, result.returncode)
        self.assertEqual([], self.actions())
        self.runtime.chmod(0o700)
        directory = self.runtime / "erm-session-menu"
        directory.mkdir(mode=0o700)
        digest = hashlib.sha256(b":77\0session-one").hexdigest()[:24]
        victim = self.root / "unrelated-file"
        victim.write_text("preserved")
        (directory / (digest + ".lock")).symlink_to(victim)
        result = self.run_menu()
        self.assertNotEqual(0, result.returncode)
        self.assertEqual("preserved", victim.read_text())
        self.assertEqual([], self.actions())

    def test_repeated_keypresses_share_one_prompt_and_one_action(self):
        self.command("erm-menu")
        release = self.root / "release-prompt"
        self.env.update(ERM_MENU_TEST_WAIT=str(release), ERM_MENU_TEST_CHOICE="2")
        process = subprocess.Popen([sys.executable, str(self.menu)], env=self.env,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True)
        try:
            deadline = time.monotonic() + 5
            while not Path(str(release) + ".ready").exists():
                self.assertIsNone(process.poll())
                self.assertLess(time.monotonic(), deadline)
                time.sleep(.01)
            second = self.run_menu()
            self.assertEqual(0, second.returncode, second.stderr)
            self.assertEqual(1, sum(row[0] == "erm-menu" for row in self.records()))
            self.assertEqual([], self.actions())
            release.write_text("continue")
            _, stderr = process.communicate(timeout=5)
            self.assertEqual(0, process.returncode, stderr)
            self.assertEqual(1, len(self.actions()))
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.communicate()

    def test_real_terminal_child_handles_enter_escape_restart_and_quit(self):
        for key, expected in [(b"\r", "cancel\n"), (b"\x1b", "cancel\n"),
                              (b"r", "restart\n"), (b"Q", "quit\n"), (b"x", "cancel\n"),
                              (b"s", "switch\n"), (b"1", "switch:c17\n"), (b"2", "cancel\n")]:
            with self.subTest(key=key):
                choice = self.runtime / "tty-choice"
                choice.write_text("")
                choice.chmod(0o600)
                master, slave = pty.openpty()
                process = subprocess.Popen([sys.executable, str(self.menu), "--tty-prompt", str(choice), "c17\tbob"],
                                           env=self.env, stdin=slave, stdout=slave, stderr=slave)
                try:
                    deadline = time.monotonic() + 5
                    while termios.tcgetattr(slave)[3] & termios.ICANON:
                        self.assertIsNone(process.poll())
                        self.assertLess(time.monotonic(), deadline)
                        time.sleep(.01)
                    os.write(master, key)
                    self.assertEqual(0, process.wait(timeout=5))
                    self.assertEqual(expected, choice.read_text())
                    self.assertEqual([], self.actions())
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait()
                    os.close(master)
                    os.close(slave)

    def test_terminal_child_rejects_symlink_result_and_no_unconfirmed_cli_actions(self):
        victim = self.runtime / "victim"
        victim.write_text("preserved")
        victim.chmod(0o600)
        link = self.runtime / "choice-link"
        link.symlink_to(victim)
        result = self.run_menu("--tty-prompt", str(link))
        self.assertNotEqual(0, result.returncode)
        self.assertEqual("preserved", victim.read_text())
        for action in ("--quit", "--restart"):
            result = self.run_menu(action)
            self.assertEqual(64, result.returncode)
        self.assertEqual([], self.actions())


if __name__ == "__main__":
    unittest.main(verbosity=2)
