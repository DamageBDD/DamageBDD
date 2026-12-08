#!/usr/bin/env python3
"""Exercise the build launcher with actual OTP and Rebar, without building ERM."""
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[3]
USERSPACE = SOURCE / "apps/erm/packaging/userspace"


def clean_reference_environment():
    env = os.environ.copy()
    for key in list(env):
        if key in {"ROOTDIR", "BINDIR", "EMU", "PROGNAME", "ERL_ROOTDIR",
                   "ESCRIPT_EMULATOR", "ERLC_EMULATOR", "ERL_FLAGS", "ERL_AFLAGS",
                   "ERL_ZFLAGS", "ERL_LIBS", "ERL_COMPILER_OPTIONS"} or re.fullmatch(
                       r"ERL_OTP[0-9]+_FLAGS", key):
            env.pop(key)
    env["ERL_CRASH_DUMP"] = "/dev/null"
    return env


class RuntimeSelectionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = os.environ.get("ERM_TEST_OTP_ROOT")
        erl = os.environ.get("ERM_TEST_ERL") or (str(Path(root) / "bin/erl") if root else shutil.which("erl"))
        rebar = os.environ.get("REBAR3") or shutil.which("rebar3")
        if not erl or not rebar:
            raise unittest.SkipTest("Select a complete OTP with ERM_TEST_OTP_ROOT/ERM_TEST_ERL and actual REBAR3")
        result = subprocess.run(
            [erl, "+S", "1:1", "+A", "1", "-noshell", "-noinput", "-eval",
             'io:format("~ts", [code:root_dir()]), halt().'],
            env=clean_reference_environment(), text=True, capture_output=True, timeout=15,
        )
        if result.returncode:
            raise AssertionError("Reference OTP could not start: " + result.stdout + result.stderr)
        cls.otp = Path(result.stdout).resolve()
        cls.rebar = Path(rebar).resolve()
        cls.erts = next(cls.otp.glob("erts-*/bin/erlexec")).parent.parent
        if not list(cls.otp.glob("lib/compiler-*/ebin/compiler.app")):
            raise AssertionError("Reference OTP must include its compiler application")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="erm-runtime-selection-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.project = self.root / "project with spaces"
        self.userspace = self.project / "apps/erm/packaging/userspace"
        self.userspace.mkdir(parents=True)
        for name in ("build.sh", "rebar3.sh", "build.config.script"):
            shutil.copy2(USERSPACE / name, self.userspace / name)
        (self.project / "apps/erm_user").mkdir()
        (self.project / "config").mkdir()
        for name in ("erm-user.sys.config", "erm-user.vm.args"):
            (self.project / "config" / name).write_text("fixture\n")
        (self.project / "rebar.config").write_text("[].\n")
        self.marker = self.project / "parent-config-ran"
        # The real adapter's compiler guard executes first. Halt in the parent
        # config before Rebar can fetch dependencies, load plugins or release.
        (self.project / "rebar.config.script").write_text('''
Keys = ["HOME", "https_proxy", "no_proxy", "DIAGNOSTIC", "REBAR_GLOBAL_CONFIG_DIR",
        "ERL_FLAGS", "ERL_AFLAGS", "ERL_ZFLAGS", "ERL_LIBS", "ERL_COMPILER_OPTIONS",
        "ESCRIPT_EMULATOR", "ERLC_EMULATOR", "PATH"],
VersionKey = "ERL_OTP" ++ erlang:system_info(otp_release) ++ "_FLAGS",
BuildLibrary = os:getenv("ERM_TEST_BUILD_LIBRARY"),
LibraryPresent = case BuildLibrary of
    false -> "unset";
    _ -> atom_to_list(lists:member(BuildLibrary, code:get_path()))
end,
Rows = [{"root", code:root_dir()}, {"compiler", code:which(compile)},
        {"schedulers", integer_to_list(erlang:system_info(schedulers_online))},
        {"build_library_present", LibraryPresent},
        {"version_flags", os:getenv(VersionKey)}] ++ [{Key, os:getenv(Key)} || Key <- Keys],
Lines = [[Key, "=", case Value of false -> "<unset>"; _ -> Value end, "\\n"]
         || {Key, Value} <- Rows],
ok = file:write_file(os:getenv("ERM_TEST_PARENT_MARKER"), unicode:characters_to_binary(Lines)),
erlang:halt(0).
''')
        self.tools = self.root / "tools with spaces"
        self.tools.mkdir()
        self.rebar_copy = self.tools / "rebar3"
        shutil.copy2(self.rebar, self.rebar_copy)
        self.make_compiler_free_runtime()
        self.env = clean_reference_environment()
        for key in list(self.env):
            if key.startswith("ERM_BUILD_"):
                self.env.pop(key)
        self.home = self.root / "user home"
        self.home.mkdir()
        self.env.update(
            HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "config"),
            XDG_CACHE_HOME=str(self.home / "cache"),
            REBAR_GLOBAL_CONFIG_DIR=str(self.home / "rebar config"),
            ERM_BUILD_REBAR3=str(self.rebar_copy),
            ERM_BUILD_ERL_FLAGS="+S 2:2 +A 2",
            ERM_TEST_PARENT_MARKER=str(self.marker),
            PATH=str(self.tools) + os.pathsep + str(self.otp / "bin") + os.pathsep + os.environ["PATH"],
            DIAGNOSTIC="1", https_proxy="http://192.0.2.10:8118", no_proxy="localhost,127.0.0.1",
        )

    def make_compiler_free_runtime(self):
        self.incomplete = self.root / "release without compiler"
        (self.incomplete / "bin").mkdir(parents=True)
        (self.incomplete / "lib").mkdir()
        (self.incomplete / self.erts.name).symlink_to(self.erts, target_is_directory=True)
        for app in (self.otp / "lib").iterdir():
            if not app.name.startswith("compiler-"):
                (self.incomplete / "lib" / app.name).symlink_to(app, target_is_directory=app.is_dir())
        for name in ("start_clean.boot", "no_dot_erlang.boot", "escript", "erlc"):
            shutil.copy2(self.otp / "bin" / name, self.incomplete / "bin" / name)
        launcher = self.incomplete / "bin/erl"
        launcher.write_text(
            "#!/bin/sh\nROOTDIR=" + shlex.quote(str(self.incomplete)) +
            "\nBINDIR=" + shlex.quote(str(self.incomplete / self.erts.name / "bin")) +
            '\nEMU=beam\nPROGNAME=erl\nexport ROOTDIR BINDIR EMU PROGNAME\n'
            'exec "$BINDIR/erlexec" "$@"\n'
        )
        launcher.chmod(0o755)

    def contaminate_environment(self):
        self.env.update(
            ROOTDIR=str(self.incomplete), BINDIR=str(self.incomplete / self.erts.name / "bin"),
            EMU="wrong-beam", PROGNAME="wrong-erl", ERL_ROOTDIR=str(self.incomplete),
            ESCRIPT_EMULATOR=str(self.incomplete / "bin/erl"),
            ERLC_EMULATOR=str(self.incomplete / "bin/erl"),
            ERL_FLAGS="-root /nonexistent-erm-test-root", ERL_AFLAGS="-root /nonexistent-erm-test-a-root",
            ERL_ZFLAGS="-root /nonexistent-erm-test-z-root", ERL_LIBS=str(self.incomplete / "lib"),
            PATH=str(self.incomplete / "bin") + os.pathsep + self.env["PATH"],
        )
        # Exercise the actual OTP version's flag hook as well as a different
        # version, without depending on the host's installed major version.
        for version in ("25", "26", "27", "28", "29", "30"):
            self.env["ERL_OTP" + version + "_FLAGS"] = "-root /nonexistent-erm-test-version-root"

    def run_build(self):
        return subprocess.run(
            [str(self.userspace / "build.sh"), "release"], cwd=self.project,
            env=self.env, capture_output=True, text=True, timeout=30,
        )

    def assert_successful_full_runtime(self, result):
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertTrue(self.marker.is_file(), result.stdout + result.stderr)
        values = dict(line.split("=", 1) for line in self.marker.read_text().splitlines())
        self.assertEqual(str(self.otp), values["root"])
        self.assertTrue(values["compiler"].startswith(str(self.otp / "lib/compiler-")), values)
        self.assertEqual(str(self.otp / "bin/erl"), values["ESCRIPT_EMULATOR"])
        self.assertEqual(str(self.otp / "bin/erl"), values["ERLC_EMULATOR"])
        # erlexec prepends the selected ERTS/bin again as it starts the VM.
        # Both toolchain paths must take precedence over an inherited release.
        path_entries = values["PATH"].split(os.pathsep)
        self.assertIn(path_entries[0], (str(self.otp / "bin"), str(self.erts / "bin")))
        self.assertIn(str(self.otp / "bin"), path_entries)
        if str(self.incomplete / "bin") in path_entries:
            self.assertLess(path_entries.index(str(self.otp / "bin")),
                            path_entries.index(str(self.incomplete / "bin")))
        self.assertIn("ERM build toolchain: OTP", result.stdout)
        self.assertFalse((self.project / "_build").exists())
        self.assertEqual([], list(self.project.rglob("*.beam")))
        return values

    def test_real_escript_override_can_select_compiler_free_runtime(self):
        # This is the regression control: selecting the full installation's
        # escript executable alone still starts the explicitly overridden VM.
        env = self.env.copy()
        env.update(
            ESCRIPT_EMULATOR=str(self.incomplete / "bin/erl"), ERL_FLAGS="+S 2:2 +A 2",
            ERM_USERSPACE_BUILD="1", ERM_USERSPACE_RELEASE="erm_user",
            REBAR_CONFIG=str(self.userspace / "build.config.script"),
        )
        result = subprocess.run(
            [str(self.otp / "bin/escript"), str(self.rebar_copy), "as", "prod,erm_user", "release", "-n", "erm_user"],
            cwd=self.project, env=env, text=True, capture_output=True, timeout=30,
        )
        self.assertNotEqual(0, result.returncode)
        self.assertFalse(self.marker.exists())
        self.assertIn("compiler_application_unavailable", result.stdout + result.stderr)
        self.assertIn("Erlang root: " + str(self.incomplete), result.stdout + result.stderr)

    def test_explicit_full_root_overrides_inherited_release_selection(self):
        self.contaminate_environment()
        self.env["ERM_BUILD_OTP_ROOT"] = str(self.otp)
        values = self.assert_successful_full_runtime(self.run_build())
        for key in ("HOME", "https_proxy", "no_proxy", "DIAGNOSTIC", "REBAR_GLOBAL_CONFIG_DIR"):
            self.assertEqual(self.env[key], values[key], key)
        for key in ("ERL_AFLAGS", "ERL_ZFLAGS", "ERL_LIBS", "version_flags"):
            self.assertEqual("<unset>", values[key], key)
        self.assertEqual("+S 2:2 +A 2", values["ERL_FLAGS"])

    def test_path_discovery_skips_compiler_free_runtime(self):
        self.contaminate_environment()
        self.env.pop("ERM_BUILD_OTP_ROOT", None)
        self.assert_successful_full_runtime(self.run_build())

    def test_rebar_symlink_keeps_supported_entry_basename(self):
        versioned = self.tools / "rebar3-versioned-artifact.escript"
        self.rebar_copy.rename(versioned)
        self.rebar_copy.symlink_to(versioned.name)
        self.env["ERM_BUILD_OTP_ROOT"] = str(self.otp)
        self.assert_successful_full_runtime(self.run_build())

    def test_probe_and_rebar_ignore_user_erlang_startup_files(self):
        startup_marker = self.root / "dot-erlang-ran"
        startup_output = "ERM_TEST_DOT_ERLANG_RAN"
        startup = (
            'ok = file:write_file(os:getenv("ERM_TEST_DOT_ERLANG_MARKER"), <<"ran">>).\n'
            'io:format("' + startup_output + '~n").\n'
            'erlang:halt(73).\n'
        )
        (self.home / ".erlang").write_text(startup)
        (self.project / ".erlang").write_text(startup)
        self.env["ERM_TEST_DOT_ERLANG_MARKER"] = str(startup_marker)
        self.env["ERM_BUILD_OTP_ROOT"] = str(self.otp)
        # Positive control: ordinary erl really executes the startup fixture.
        control = subprocess.run(
            [str(self.otp / "bin/erl"), "+S", "1:1", "+A", "1",
             "-noshell", "-noinput", "-eval", "halt(0)."],
            cwd=self.project, env=self.env, text=True, capture_output=True, timeout=15,
        )
        self.assertEqual(73, control.returncode, control.stdout + control.stderr)
        self.assertEqual("ran", startup_marker.read_text())
        self.assertIn(startup_output, control.stdout)
        startup_marker.unlink()

        result = self.run_build()
        self.assert_successful_full_runtime(result)
        self.assertFalse(startup_marker.exists(), "The probe or Rebar evaluated .erlang")
        self.assertNotIn(startup_output, result.stdout + result.stderr)

    def test_incomplete_explicit_root_does_not_fall_back(self):
        self.env["ERM_BUILD_OTP_ROOT"] = str(self.incomplete)
        result = self.run_build()
        self.assertEqual(69, result.returncode, result.stdout + result.stderr)
        self.assertFalse(self.marker.exists())
        self.assertIn("ERM_BUILD_OTP_ROOT is not a complete development OTP", result.stderr)
        self.assertNotIn("ERM build toolchain: OTP", result.stdout)

    def test_explicit_build_flags_and_libraries_reach_actual_rebar_vm(self):
        self.contaminate_environment()
        self.env["ERM_BUILD_OTP_ROOT"] = str(self.otp)
        libraries = self.root / "build libraries"
        library_ebin = libraries / "erm_test_extra-0.0.0" / "ebin"
        library_ebin.mkdir(parents=True)
        (library_ebin / "erm_test_extra.app").write_text(
            '{application,erm_test_extra,[{vsn,"0.0.0"},{modules,[]}]}.\n')
        self.env.update(
            ERM_BUILD_ERL_FLAGS="+S 1:1 +A 1", ERM_BUILD_ERL_LIBS=str(libraries),
            ERM_TEST_BUILD_LIBRARY=str(library_ebin),
            ERL_COMPILER_OPTIONS="[{parse_transform,erm_nonexistent_user_transform}]",
        )
        values = self.assert_successful_full_runtime(self.run_build())
        self.assertEqual("1", values["schedulers"])
        self.assertEqual("+S 1:1 +A 1", values["ERL_FLAGS"])
        self.assertEqual(str(libraries), values["ERL_LIBS"])
        self.assertEqual("true", values["build_library_present"])
        self.assertEqual(self.env["ERL_COMPILER_OPTIONS"], values["ERL_COMPILER_OPTIONS"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
