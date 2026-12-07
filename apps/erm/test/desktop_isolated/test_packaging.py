#!/usr/bin/env python3
"""Check the fixed desktop launcher and real release staging in private trees."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2]
PACKAGE = APP / "packaging" / "desktop"
ERL = os.environ.get("ERL", shutil.which("erl"))
ESCRIPT = os.environ.get("ESCRIPT", shutil.which("escript"))


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm desktop release ")
        self.root = Path(self.tmp.name)
        for part in ("bin", "releases/0.1.0", "erts-1.2.3/bin", "lib/erm-0.1.0/ebin", "runtime"):
            (self.root / part).mkdir(parents=True, exist_ok=True)
        (self.root / "runtime").chmod(0o700)
        self.launcher = self.root / "bin/erm-desktop"
        shutil.copyfile(PACKAGE / "erm-desktop", self.launcher)
        self.launcher.chmod(0o755)
        (self.root / "releases/start_erl.data").write_text("1.2.3 0.1.0")
        (self.root / "releases/0.1.0/desktop_clean.boot").touch()
        stub = self.root / "erts-1.2.3/bin/erlexec"
        stub.write_text('#!/bin/sh\nprintf "%s\\n" "${ERL_FLAGS-unset}" "${ERL_AFLAGS-unset}" '
                        '"${ERL_ZFLAGS-unset}" "$HOME" "${ERM_DM_DESKTOP_HOME-unset}" "$PWD" "$@"\n')
        stub.chmod(0o755)
        owner = self.root / "bin/erm-tty-owner"
        owner.write_text('#!/bin/sh\n[ "$1" = --host ] && [ "$3" = -- ] || exit 64\n'
                         'printf "%s\\n" "$1" "$2" "$3" > "$ERM_TEST_OWNER_LOG"\n'
                         'shift 3\nexec "$@"\n')
        owner.chmod(0o755)
        xorg = self.root / "bin/Xorg"
        xorg.write_text('#!/bin/sh\nexit 0\n')
        xorg.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def run_launcher(self, *args, **env):
        return subprocess.run([str(self.launcher), *args], text=True, capture_output=True,
                              env={**os.environ, "XDG_RUNTIME_DIR": str(self.root / "runtime"),
                                   "ERM_DM_XORG_EXECUTABLE": str(self.root / "bin/Xorg"),
                                   "ERM_TEST_OWNER_LOG": str(self.root / "owner.log"), **env})

    def test_greeter_uses_private_home_clean_boot_and_fixed_entry(self):
        p = self.run_launcher("greeter", ERL_FLAGS="-name damage@localhost",
                              ERL_AFLAGS="-eval hostile", ERL_ZFLAGS="-setcookie shared")
        self.assertEqual(p.returncode, 0, p.stderr)
        args = p.stdout.splitlines()
        self.assertEqual(args[:3], ["unset"] * 3)
        home = Path(args[3])
        self.assertEqual(home.parent, self.root / "runtime/erm-dm")
        self.assertEqual(home.stat().st_mode & 0o777, 0o700)
        self.assertEqual(args[4], os.environ["HOME"])
        self.assertEqual(args[5], str(home))
        self.assertEqual(args[args.index("-boot") + 1], str(self.root / "releases/0.1.0/desktop_clean"))
        self.assertEqual(args[-4:], ["-run", "erm_desktop", "main", "greeter"])
        self.assertNotIn("-args_file", args)
        self.assertNotIn("-config", args)
        self.assertEqual((self.root / "owner.log").read_text().splitlines(),
                         ["--host", str(self.root / "bin/Xorg"), "--"])

    def test_session_uses_distinct_fixed_role(self):
        p = self.run_launcher("session")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.splitlines()[-4:], ["-run", "erm_desktop", "main", "session"])

    def test_check_needs_no_graphical_runtime_and_creates_no_cookie_home(self):
        p = self.run_launcher("check", XDG_RUNTIME_DIR="")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.splitlines()[4], "unset")
        self.assertFalse((self.root / "runtime/erm-dm").exists())
        self.assertFalse((self.root / "owner.log").exists())

    def test_arbitrary_roles_or_additional_arguments_rejected(self):
        for args in [("rpc",), ("greeter", "-eval", "hostile"), (), ("session", "foreground")]:
            with self.subTest(args=args):
                p = self.run_launcher(*args)
                self.assertEqual(p.returncode, 64)
                self.assertEqual(p.stdout, "")

    def test_public_and_symlink_runtime_rejected(self):
        runtime = self.root / "runtime/erm-dm"
        runtime.mkdir(mode=0o755)
        self.assertEqual(self.run_launcher("greeter").returncode, 73)
        runtime.rmdir()
        runtime.symlink_to(self.root / "runtime", target_is_directory=True)
        self.assertEqual(self.run_launcher("session").returncode, 73)

    def test_release_path_escape_rejected(self):
        for text in ("../../usr 1.0", "1.0 ../../tmp", "1.0 1.0 injected"):
            (self.root / "releases/start_erl.data").write_text(text)
            self.assertEqual(self.run_launcher("check").returncode, 65)

    def test_missing_cleaned_boot_rejected_before_exec(self):
        (self.root / "releases/0.1.0/desktop_clean.boot").unlink()
        self.assertEqual(self.run_launcher("greeter").returncode, 66)


@unittest.skipUnless(ERL and ESCRIPT, "Erlang/escript required for release staging tests")
class StagingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm stage ")
        self.release = Path(self.tmp.name)
        for part in ("bin", "releases/0.1.0", "erts-1.2.3/bin", "lib/erm-0.1.0/ebin",
                     "share/erm-user/systemd/user",
                     "lib/erm-0.1.0/priv/bin", "lib/erm-0.1.0/priv/herbstluftwm", "lib/erm-0.1.0/priv/tmux",
                     "lib/yamerl-0.10.0/ebin"):
            (self.release / part).mkdir(parents=True, exist_ok=True)
        (self.release / "releases/start_erl.data").write_text("1.2.3 0.1.0")
        for name in ("bin/erm-user", "erts-1.2.3/bin/erlexec", "lib/erm-0.1.0/ebin/erm.app",
                     "share/erm-user/systemd/user/erm-user.service", "lib/erm-0.1.0/priv/erm_tty_owner",
                     "lib/erm-0.1.0/priv/erm_greetd_auth", "lib/erm-0.1.0/priv/bin/gtknode4",
                     "lib/erm-0.1.0/priv/herbstluftwm/autostart", "lib/erm-0.1.0/priv/tmux/outer.conf",
                     "lib/yamerl-0.10.0/ebin/yamerl.app"):
            (self.release / name).touch()
        for name in ("erm_desktop", "erm_dm_sup", "erm_dm_session_host", "erm_tmux", "tmux_py"):
            (self.release / f"lib/erm-0.1.0/ebin/{name}.beam").touch()
        (self.release / "releases/0.1.0/start.script").write_text('{script,{"fixture","1"},[{primLoad,[yamerl_constr]}]}.\n')
        self.make_clean_boot()

    def tearDown(self):
        self.tmp.cleanup()

    def make_clean_boot(self, extra=""):
        path = self.release / "releases/0.1.0/start_clean.boot"
        expr = ('P=os:getenv("ERM_TEST_BOOT"), S={script,{"fixture","1"},'
                '[{apply,{application,start_boot,[kernel,permanent]}},'
                '{apply,{application,start_boot,[stdlib,permanent]}},'
                '{apply,{c,erlangrc,[]}}' + extra + ']},'
                'ok=file:write_file(P,term_to_binary(S)), halt().')
        subprocess.run([ERL, "+S", "2", "-noshell", "-eval", expr], check=True,
                       capture_output=True, env={**os.environ, "ERM_TEST_BOOT": str(path)})

    def stage(self):
        return subprocess.run([ESCRIPT, str(PACKAGE / "stage-release.escript"),
                               str(self.release), str(APP.parents[1])], text=True, capture_output=True)

    def test_stages_launchers_and_removes_user_rc_hook(self):
        p = self.stage()
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        cleaned = (self.release / "releases/0.1.0/desktop_clean.script").read_text()
        self.assertNotIn("erlangrc", cleaned)
        self.assertIn("kernel", cleaned)
        self.assertTrue(os.access(self.release / "bin/erm-desktop", os.X_OK))
        self.assertTrue((self.release / "share/erm-desktop/erm_session").is_file())
        for name in ("erm-setup", "erm-login-manager", "erm-session", "erm-session-ready"):
            self.assertTrue(os.access(self.release / "bin" / name, os.X_OK), name)
        for name in ("erm-autostart.desktop", "erm-herbstluftwm.desktop"):
            self.assertTrue((self.release / "share/erm-user" / name).is_file(), name)
        unit = (self.release / "share/erm-user/systemd/user/erm-user.service").read_text()
        self.assertIn("ExecCondition=/opt/erm-user/bin/erm-session-ready", unit)
        self.assertTrue(os.access(self.release / "share/erm-desktop/postinst.d/40-erm-setup.sh", os.X_OK))

    def test_dependency_files_without_embedded_preload_fail(self):
        (self.release / "releases/0.1.0/start.script").write_text('{script,{"fixture","1"},[]}.\n')
        p = self.stage()
        self.assertEqual(p.returncode, 1)
        self.assertIn("yamerl_not_in_boot", p.stderr)

    def test_missing_yamerl_release_dependency_fails(self):
        (self.release / "lib/yamerl-0.10.0/ebin/yamerl.app").unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1)
        self.assertIn("missing_yamerl", p.stderr)

    def test_clean_boot_cannot_start_system_application(self):
        self.make_clean_boot(',{apply,{application,start_boot,[damage,permanent]}}')
        p = self.stage()
        self.assertEqual(p.returncode, 1)
        self.assertFalse((self.release / "bin/erm-desktop").exists())


if __name__ == "__main__":
    unittest.main()
