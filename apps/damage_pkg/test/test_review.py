"""Review an untrusted desktop URI with simulated local tools and no elevation."""
import base64
import contextlib
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch

PROGRAM = Path(__file__).resolve().parents[1] / "priv/erm-pkg"


class Review(unittest.TestCase):
    def setUp(self):
        fx = tempfile.TemporaryDirectory()
        self.addCleanup(fx.cleanup)
        root = Path(fx.name)
        self.m = m = ModuleType("review")
        exec(compile(PROGRAM.read_bytes(), str(PROGRAM), "exec"), m.__dict__)
        m.HOLDS = root / "holds"
        m.HOLDS.write_text("# Managed by ERM\n")
        m.BOOT = root / "boot"
        m.BOOT.write_text("boot-1\n")
        self.ver = "1-1"
        self.db = str(root)
        self.read_tool = m.read
        m.read = self.read
        self.stack = stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
        stack.enter_context(patch.object(sys.stdin, "isatty", return_value=True))
        stack.enter_context(patch.object(sys.stdout, "isatty", return_value=True))
        stack.enter_context(patch.object(os, "geteuid", return_value=1000))
        self.now = stack.enter_context(patch.object(m.time, "time", return_value=1000))
        self.prompt = stack.enter_context(patch("builtins.input", return_value="remove demo"))
        self.run = stack.enter_context(patch.object(subprocess, "run", return_value=SimpleNamespace(returncode=0)))
        real_read = Path.read_text
        self.restricted = False

        def read_text(path, *args, **kwargs):
            if str(path) == "/proc/self/status":
                return f"NoNewPrivs:\t{int(self.restricted)}\n"
            return real_read(path, *args, **kwargs)

        stack.enter_context(patch.object(Path, "read_text", read_text))
        self.uid = 0
        real_stat = os.stat

        def file_stat(path, *args, **kwargs):
            if path in (m.SUDO, m.ASKPASS, m.PACMAN, m.HOLDER):
                return SimpleNamespace(st_mode=stat.S_IFREG | 0o755, st_uid=self.uid)
            return real_stat(path, *args, **kwargs)

        stack.enter_context(patch.object(os, "stat", file_stat))
        stack.enter_context(patch.object(os, "access", return_value=True))
        self.ticket = self.draft("remove", "demo")

    def read(self, argv, empty=False):
        if argv[0] == self.m.CONF:
            return {"IgnorePkg": self.m.managed(), "IgnoreGroup": [], "DBPath": [self.db]}[argv[1]]
        self.assertEqual(argv[0], self.m.PACMAN)
        return {"-Q": ["demo " + self.ver], "-Qu": [], "-Sl": ["core tool 2-1", "core demo 1-1"],
                "-Rp": ["demo " + self.ver], "-Sup": [], "-Sp": [argv[-1].split("/")[-1] +
                (" 2-1" if argv[-1] == "core/tool" else " 1-1")]}[argv[1]]

    def draft(self, op, name):
        return self.m.plan(op, name, self.m.state()[2])["ticket"]

    def test_fixed_commands_and_environment(self):
        m = self.m
        for op, name, command in [
            ("remove", "demo", [m.PACMAN, "-R", "--", "demo"]),
            ("install", "tool", [m.PACMAN, "-S", "--needed", "--", "core/tool"]),
            ("reinstall", "demo", [m.PACMAN, "-S", "--", "core/demo"]),
            ("upgrade", "", [m.PACMAN, "-Syu"]),
            ("hold", "demo", [m.HOLDER, "hold", "demo"]),
            ("unhold", "demo", [m.HOLDER, "unhold", "demo"]),
        ]:
            if op == "unhold":
                m.HOLDS.write_text("# Managed by ERM\nIgnorePkg = demo\n")
            with self.subTest(action=op), patch.dict(os.environ, {"SUDO_ASKPASS": "/wrong", "PYTHONPATH": "/bad"}):
                self.prompt.return_value = (op + " " + name).strip()
                self.run.reset_mock()
                self.assertEqual(m.main(["erm-pkg", m.URI + self.draft(op, name)]), 0)
                self.run.assert_called_once()
                self.assertEqual(self.run.call_args.args, ([m.SUDO, "-A", "-k", "--", *command],))
                env = self.run.call_args.kwargs["env"]
                self.assertEqual(env["SUDO_ASKPASS"], m.ASKPASS)
                self.assertNotIn("PYTHONPATH", env)
                self.assertNotIn("shell", self.run.call_args.kwargs)

    def test_holdpkg_exact_prompt_only(self):
        m = self.m
        cmd = [m.PACMAN, "-Rp", "--print-format", "%n %v", "--", "demo"]
        prompt = b":: HoldPkg was found in target list. Do you want to continue? [y/N] \n"
        self.run.return_value = subprocess.CompletedProcess(cmd, 1, prompt, b"")
        with self.assertRaises(m.HoldPkgPrompt):
            self.read_tool(cmd)
        self.assertEqual(self.run.call_args.kwargs["stdin"], subprocess.DEVNULL)
        for argv, code, out, err in [(cmd, 1, prompt, b"error"), (cmd, 2, prompt, b""),
                                      (cmd, 1, b"other\n" + prompt, b""),
                                      ([m.PACMAN, "-Q"], 1, prompt, b"")]:
            self.run.return_value = subprocess.CompletedProcess(argv, code, out, err)
            with self.assertRaises(m.Refused) as failed:
                self.read_tool(argv)
            self.assertNotIsInstance(failed.exception, m.HoldPkgPrompt)

    def test_holdpkg_review_stays_interactive(self):
        m = self.m
        rules = ["pacman"]
        version = ["demo 1-1"]

        def protected(cmd, empty=False):
            if cmd[1] == "-Rp":
                raise m.HoldPkgPrompt("plan_failed")
            if cmd == [m.CONF, "HoldPkg"]:
                return rules
            if cmd == [m.PACMAN, "-Q", "--", "demo"]:
                return version
            return self.read(cmd, empty)

        m.read = protected
        with self.assertRaises(m.HoldPkgPrompt):
            self.draft("remove", "demo")
        rules.append("dem*")
        ticket = self.draft("remove", "demo")
        with self.assertRaisesRegex(m.Refused, "stale"):
            m.review(self.ticket)  # issued before HoldPkg applied
        version[0] = "demo 2-1"
        with self.assertRaisesRegex(m.Refused, "inventory_changed"):
            m.review(ticket)
        version[0] = "demo 1-1"
        self.prompt.return_value = ""
        with self.assertRaisesRegex(m.Refused, "cancelled"):
            m.review(ticket)
        self.run.assert_not_called()
        self.prompt.return_value = "remove demo"
        m.review(ticket)
        self.run.assert_called_once()
        self.assertEqual(self.run.call_args.args[0], [m.SUDO, "-A", "-k", "--", m.PACMAN, "-R", "--", "demo"])
        self.assertTrue({"input", "stdin"}.isdisjoint(self.run.call_args.kwargs))

    def test_refuse_untrusted_expired_or_wrong_boot(self):
        m = self.m
        for op, name in (("exec", "demo"), ("remove", "--help"), ("install", "a/../b"),
                         ("upgrade", "demo"), ("hold", "demo\n"), ("hold", "demo;id")):
            raw = json.dumps([1, op, name, 1200, "0" * 64]).encode()
            self.assertEqual(m.main(["erm-pkg", m.URI + base64.urlsafe_b64encode(raw).decode().rstrip("=")]), 1)
        for bad in ("", self.ticket + "?foo", self.ticket + "%0a", "a" * 3000):
            self.assertEqual(m.main(["erm-pkg", m.URI + bad]), 1)
        self.now.return_value = 1300
        with self.assertRaisesRegex(m.Refused, "expired"):
            m.review(self.ticket)
        self.now.return_value = 1000
        m.BOOT.write_text("boot-2")
        with self.assertRaisesRegex(m.Refused, "stale"):
            m.review(self.ticket)
        self.run.assert_not_called()

    def test_cancel_and_revalidate_after_approval(self):
        m = self.m
        self.prompt.return_value = ""
        with self.assertRaisesRegex(m.Refused, "cancelled"):
            m.review(self.ticket)

        def approve(_):
            self.ver = "2-1"
            return "remove demo"

        self.prompt.side_effect = approve
        with self.assertRaisesRegex(m.Refused, "inventory_changed"):
            m.review(self.ticket)
        self.run.assert_not_called()

    def test_service_and_helper_rejections(self):
        m = self.m
        self.restricted = True
        with self.assertRaisesRegex(m.Refused, "independent login"):
            m.review(self.ticket)
        self.prompt.assert_not_called()
        self.restricted = False
        self.uid = 1000
        with self.assertRaisesRegex(m.Refused, "untrusted_helper"):
            m.review(self.ticket)
        self.run.assert_not_called()
        with patch.object(sys.stdin, "isatty", return_value=False):
            with self.assertRaisesRegex(m.Refused, "interactive_terminal_required"):
                m.review(self.ticket)

    def test_database_mismatch(self):
        with self.assertRaisesRegex(self.m.Refused, "database_mismatch"):
            self.m.plan("remove", "demo", self.m.state()[2], self.db + "/other")
        self.run.assert_not_called()

    def test_sudo_failure(self):
        self.run.return_value = SimpleNamespace(returncode=1)
        with self.assertRaisesRegex(self.m.Refused, "transaction_not_completed"):
            self.m.review(self.ticket)
        self.run.assert_called_once()


if __name__ == "__main__":
    unittest.main()
