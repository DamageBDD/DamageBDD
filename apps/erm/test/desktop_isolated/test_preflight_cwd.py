#!/usr/bin/env python3
"""Keep desktop preflight independent of the invoking user's directory.

The release fixture comes from test_packaging, but these tests compose its
setup instead of inheriting its test methods. No account switch or Erlang
runtime is needed to observe the directory used to launch erlexec.
"""
import importlib.util
import os
from pathlib import Path
import subprocess
import unittest


_spec = importlib.util.spec_from_file_location(
    "desktop_packaging_fixture", Path(__file__).with_name("test_packaging.py")
)
_packaging = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_packaging)


class PreflightCwdTests(unittest.TestCase):
    def setUp(self):
        self.fixture = _packaging.LauncherTests()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.setUp()
        self.addCleanup(self.fixture.tearDown)
        self.root = self.fixture.root
        self.caller = self.root / "private caller directory"
        self.caller.mkdir(mode=0o700)
        self.original_home = self.root / "original home"
        self.original_home.mkdir(mode=0o700)
        self.record = self.root / "erlexec-cwd.log"

        # Own the recording format so these tests do not depend on the output
        # fields used by other launcher tests in test_packaging.
        erts = (self.root / "releases/start_erl.data").read_text().split()[0]
        erlexec = self.root / f"erts-{erts}/bin/erlexec"
        erlexec.write_text(
            '#!/bin/sh\n'
            '{ pwd -P; printf "%s\\n" "$HOME" "${ERM_DM_DESKTOP_HOME-unset}"; } '
            '> "$ERM_CWD_TEST_OUTPUT"\n'
        )
        erlexec.chmod(0o755)

    def launch(self, *args, relative=False, runtime=True):
        launcher = str(self.fixture.launcher)
        if relative:
            launcher = os.path.relpath(launcher, self.caller)
        environment = dict(os.environ)
        environment.pop("ERM_DM_DESKTOP_HOME", None)
        environment.update({
            "HOME": str(self.original_home),
            "XDG_RUNTIME_DIR": str(self.root / "runtime") if runtime else "",
            "ERM_DM_XORG_EXECUTABLE": str(self.root / "bin/Xorg"),
            "ERM_TEST_OWNER_LOG": str(self.root / "owner.log"),
            "ERM_CWD_TEST_OUTPUT": str(self.record),
        })
        # The launcher must change its own directory without moving the shell
        # that invoked it. Keep that shell alive to verify its directory too.
        shell = '''caller=$PWD
"$@"
status=$?
[ "$PWD" = "$caller" ] || exit 99
exit "$status"
'''
        return subprocess.run(
            ["/bin/sh", "-c", shell, "preflight-cwd-test", launcher, *args],
            cwd=self.caller,
            env=environment,
            text=True,
            capture_output=True,
        )

    def assert_check_directory(self, relative):
        result = self.launch("check", relative=relative, runtime=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.record.read_text().splitlines(),
                         ["/", str(self.original_home), "unset"])
        self.assertFalse((self.root / "runtime/erm-dm").exists())
        self.assertFalse((self.root / "owner.log").exists())
        self.assertEqual(list(self.original_home.iterdir()), [])

    def test_check_uses_root_directory_with_absolute_launcher_path(self):
        self.assert_check_directory(relative=False)

    def test_check_uses_root_directory_with_relative_launcher_path(self):
        # Moving to / before resolving $0 would break this invocation.
        self.assert_check_directory(relative=True)

    def test_display_roles_keep_private_home_and_working_directory(self):
        for role in ("greeter", "session"):
            with self.subTest(role=role):
                result = self.launch(role)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                cwd, home, desktop_home = self.record.read_text().splitlines()
                private_home = Path(home)
                self.assertEqual(private_home.parent, self.root / "runtime/erm-dm")
                self.assertTrue(private_home.name.startswith(role + "."))
                self.assertEqual(private_home.stat().st_mode & 0o777, 0o700)
                self.assertEqual(cwd, home)
                self.assertEqual(desktop_home, str(self.original_home))

    def test_check_still_rejects_extra_arguments_before_exec(self):
        result = self.launch("check", "-eval", "halt().", runtime=False)
        self.assertEqual(result.returncode, 64, result.stdout + result.stderr)
        self.assertFalse(self.record.exists())
        self.assertFalse((self.root / "runtime/erm-dm").exists())
        self.assertFalse((self.root / "owner.log").exists())


@unittest.skipUnless(_packaging.ERL and _packaging.ESCRIPT,
                     "Erlang/escript required for release staging test")
class StagedPreflightLauncherTests(unittest.TestCase):
    def setUp(self):
        self.fixture = _packaging.StagingTests()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.setUp()
        self.addCleanup(self.fixture.tearDown)

    def test_staging_copies_current_launcher_unchanged(self):
        result = self.fixture.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            (self.fixture.release / "bin/erm-desktop").read_bytes(),
            (_packaging.PACKAGE / "erm-desktop").read_bytes(),
        )


if __name__ == "__main__":
    unittest.main()
