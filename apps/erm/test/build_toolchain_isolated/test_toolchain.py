#!/usr/bin/env python3
"""Evaluate the real build adapter in isolated actual OTP VMs."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile


HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[3]
ADAPTER = SOURCE / "apps/erm/packaging/userspace/build.config.script"
EVAL = (HERE / "guard_eval.erl.fixture").read_text()


class ToolchainTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.erl = os.environ.get("ERM_TEST_ERL") or shutil.which("erl")
        if not cls.erl:
            raise unittest.SkipTest("Put a complete OTP erl on PATH or set ERM_TEST_ERL")
        runtime = os.environ.get("ERM_TEST_REBAR_RUNTIME")
        cls.runtime_temp = None
        if runtime:
            cls.runtime = Path(runtime).resolve()
        else:
            rebar = os.environ.get("REBAR3") or shutil.which("rebar3")
            if not rebar:
                raise unittest.SkipTest("Set REBAR3 or ERM_TEST_REBAR_RUNTIME to actual Rebar code")
            cls.runtime_temp = tempfile.TemporaryDirectory(prefix="erm-guard-rebar-")
            cls.addClassCleanup(cls.runtime_temp.cleanup)
            cls.runtime = Path(cls.runtime_temp.name)
            # A Rebar escript is a ZIP archive with an executable preamble.
            # Extract only into this private test directory; never alter OTP.
            with zipfile.ZipFile(rebar) as archive:
                for item in archive.infolist():
                    relative = Path(item.filename)
                    if relative.is_absolute() or ".." in relative.parts:
                        raise AssertionError("Unsafe path in Rebar archive")
                archive.extractall(cls.runtime)
        if not list(cls.runtime.glob("*/ebin/rebar_config.beam")):
            raise AssertionError("No actual rebar_config.beam in the selected Rebar runtime")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="erm-build-guard-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.project = self.root / "project with spaces"
        (self.project / "apps/erm_user").mkdir(parents=True)
        self.shadow = self.root / "private compiler shadow" / "ebin"
        self.shadow.mkdir(parents=True)
        self.marker = self.project / "parent-config-ran"
        (self.project / "rebar.config").write_text(
            '{profiles, [{erm_user, [{relx, [{release, {erm_user, "0.0.0"}, '
            '[kernel, stdlib]}]}]}, '
            '{erm_pkg, [{relx, [{release, {\'erm-user\', "0.0.0"}, '
            '[kernel, stdlib]}]}, {pkg, [{name, "erm-user"}]}]}]}.\n'
        )
        (self.project / "rebar.config.script").write_text(
            'ok = file:write_file(os:getenv("ERM_TEST_PARENT_MARKER"), <<"ran">>),\n'
            '[{erm_parent_script_ran, true} | CONFIG].\n'
        )
        self.env = os.environ.copy()
        for name in ("ROOTDIR", "BINDIR", "EMU", "PROGNAME", "ERL_FLAGS",
                     "ERL_AFLAGS", "ERL_ZFLAGS", "ERL_LIBS", "ERL_COMPILER_OPTIONS",
                     "ERM_USERSPACE_CONFIG_READY"):
            self.env.pop(name, None)
        self.env.update(
            ERM_USERSPACE_BUILD="1", ERM_USERSPACE_RELEASE="erm-user",
            ERM_TEST_REBAR_RUNTIME=str(self.runtime),
            ERM_TEST_ADAPTER=str(ADAPTER),
            ERM_TEST_PARENT_MARKER=str(self.marker),
            ERM_TEST_COMPILER_SHADOW=str(self.shadow),
        )

    def run_adapter(self, mode="healthy"):
        self.env["ERM_TEST_COMPILER_MODE"] = mode
        result = subprocess.run(
            [self.erl, "+S", "2:2", "+A", "2", "-noshell", "-eval", EVAL],
            cwd=self.project, env=self.env, capture_output=True, text=True, timeout=20,
        )
        # Stub preparation can create only a deliberately invalid private
        # compile.beam outside the project. The real adapter must write none.
        self.assertEqual([], list(self.project.rglob("*.beam")), result.stdout + result.stderr)
        self.assertIn("TEST_VM_ROOT=", result.stdout, result.stdout + result.stderr)
        return result

    def assert_guard_failure(self, mode, reason):
        result = self.run_adapter(mode)
        output = result.stdout + result.stderr
        self.assertEqual(42, result.returncode, output)
        self.assertFalse(self.marker.exists(), "Parent project config ran despite failed guard")
        self.assertIn("ERM_GUARD_RESULT=error", result.stdout)
        self.assertIn("erm_build_toolchain_unavailable", output)
        self.assertIn(reason, output)
        self.assertIn("ERM build toolchain is incomplete (" + reason + ")", result.stderr)
        self.assertNotIn("ERM build toolchain: OTP", output)

    def test_complete_toolchain_compiles_probe_and_runs_parent_config(self):
        result = self.run_adapter()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(b"ran", self.marker.read_bytes())
        self.assertIn("ERM_GUARD_RESULT=ok", result.stdout)
        self.assertIn("ERM build toolchain: OTP", result.stdout)

    def test_missing_application_metadata_stops_before_parent_config(self):
        self.assert_guard_failure("no_application", "compiler_application_unavailable")

    def test_missing_module_stops_before_parent_config(self):
        self.assert_guard_failure("no_module", "compiler_module_unavailable")

    def test_unloadable_module_stops_before_parent_config(self):
        self.assert_guard_failure("bad_module", "compiler_module_unavailable")

    def test_incompatible_compiler_api_stops_before_parent_config(self):
        self.assert_guard_failure("missing_api", "compiler_api_unavailable")

    def test_nonworking_compiler_stops_before_parent_config(self):
        self.assert_guard_failure("bad_probe", "compiler_probe_failed")

    def test_probe_ignores_user_parse_transform_and_does_not_write_beam(self):
        self.env["ERL_COMPILER_OPTIONS"] = "[{parse_transform,erm_nonexistent_user_transform}]"
        result = self.run_adapter()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(b"ran", self.marker.read_bytes())
        self.assertIn("TEST_COMPILER_OPTIONS_APPLIED=1", result.stdout)
        self.assertIn("ERM_GUARD_RESULT=ok", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
