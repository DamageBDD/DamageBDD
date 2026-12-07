#!/usr/bin/env python3
"""Command/staging contracts, with all build commands replaced by fixtures."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

SOURCE = Path(sys.argv.pop(1)).resolve()


class BuildTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name) / "project with spaces"
        self.root.mkdir()
        self.userspace = self.root / "apps/erm/packaging/userspace"
        self.desktop = self.root / "apps/erm/packaging/desktop"
        self.userspace.mkdir(parents=True)
        self.desktop.mkdir(parents=True)
        for name in ["build.sh", "require-build-context.sh", "build-native.sh", "stage-release.sh"]:
            shutil.copy2(SOURCE / "apps/erm/packaging/userspace" / name, self.userspace / name)
        shutil.copy2(SOURCE / "apps/erm/packaging/desktop/build.sh", self.desktop / "build.sh")
        (self.root / "rebar.config").write_text("{project_app_dirs, [\"apps/*\"]}.\n")
        (self.root / "apps/erm_user").mkdir()
        (self.root / "config").mkdir()
        for name in ["erm-user.sys.config", "erm-user.vm.args"]:
            (self.root / "config" / name).write_text("fixture\n")
        self.bin = self.root / "commands"
        self.bin.mkdir()
        self.log = self.root / "commands.jsonl"
        self.env = os.environ.copy()
        self.env.update(PATH=str(self.bin) + os.pathsep + self.env["PATH"], BUILD_TEST_LOG=str(self.log))
        self.command("rebar3", """
import json, os, sys
with open(os.environ['BUILD_TEST_LOG'], 'a') as out:
    out.write(json.dumps({'command': 'rebar3', 'argv': sys.argv[1:], 'cwd': os.getcwd(),
        'env': {key: os.environ.get(key) for key in ['ERM_USERSPACE_BUILD', 'ERM_USERSPACE_ACTION',
                  'ERM_USERSPACE_RELEASE', 'REBAR_CONFIG']}}) + '\\n')
""")
        self.command("fpm", "")
        self.command("make", """
import json, os, sys
with open(os.environ['BUILD_TEST_LOG'], 'a') as out:
    out.write(json.dumps({'command': 'make', 'argv': sys.argv[1:]}) + '\\n')
sys.exit(int(os.environ.get('BUILD_TEST_NATIVE_EXIT', '0')))
""")
        self.command("escript", """
import json, os, sys
from pathlib import Path
name = Path(sys.argv[1]).name
with open(os.environ['BUILD_TEST_LOG'], 'a') as out:
    out.write(json.dumps({'command': name, 'argv': sys.argv[2:]}) + '\\n')
if name == 'verify-release.escript':
    sys.exit(int(os.environ.get('BUILD_TEST_VERIFY_EXIT', '0')))
status = int(os.environ.get('BUILD_TEST_STAGE_EXIT', '0'))
if not status:
    target = Path(sys.argv[2]) / 'bin/erm-setup'
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text('staged desktop helper\\n')
sys.exit(status)
""")

    def command(self, name, content):
        path = self.bin / name
        path.write_text("#!" + sys.executable + "\n" + content)
        path.chmod(0o755)

    def run_script(self, path, *args, env=None):
        return subprocess.run([str(path), *args], cwd=self.temporary.name,
                              env=env or self.env, text=True, capture_output=True)

    def records(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def stage_environment(self, action="release", name="erm_user"):
        env = self.env.copy()
        build = self.root / "custom build"
        release = build / "rel" / name
        release.mkdir(parents=True)
        (release / "payload").write_text("release payload\n")
        env.update(ERM_USERSPACE_BUILD="1", ERM_USERSPACE_CONFIG_READY="1",
                   ERM_USERSPACE_ACTION=action, ERM_USERSPACE_RELEASE=name, REBAR_BUILD_DIR=str(build))
        return env, release

    def test_default_release_uses_scoped_config(self):
        result = self.run_script(self.userspace / "build.sh")
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual(["as", "prod,erm_user", "release", "-n", "erm_user"], record["argv"])
        self.assertEqual(str(self.root), record["cwd"])
        self.assertEqual("1", record["env"]["ERM_USERSPACE_BUILD"])
        self.assertEqual("erm_user", record["env"]["ERM_USERSPACE_RELEASE"])
        self.assertEqual(str(self.userspace / "build.config.script"), record["env"]["REBAR_CONFIG"])

    def test_tar_builds_release_for_postrelease_staging(self):
        result = self.run_script(self.userspace / "build.sh", "tar")
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual("release", record["argv"][2])
        self.assertEqual("tar", record["env"]["ERM_USERSPACE_ACTION"])

    def test_package_uses_hyphenated_profile_and_preserves_arguments(self):
        args = ["--target", "arch", "--version", "1.2.3", "--out", "packages with spaces"]
        result = self.run_script(self.userspace / "build.sh", "pkg", *args)
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual(["as", "prod,erm_user,erm_pkg", "pkg", "gen", *args, "--fpm"], record["argv"])
        self.assertEqual("erm-user", record["env"]["ERM_USERSPACE_RELEASE"])

    def test_invalid_package_arguments_do_not_invoke_build(self):
        for args in [[], ["--target", "unsupported"], ["--target"], ["--fpm", "false"],
                     ["--target", "deb", "--target", "rpm"], ["--target", "arch", "--out"]]:
            with self.subTest(args=args):
                result = self.run_script(self.userspace / "build.sh", "pkg", *args)
                self.assertEqual(64, result.returncode, result.stderr)
                self.assertEqual([], self.records())

    def test_missing_parent_app_fails_before_build(self):
        (self.root / "apps/erm_user").rmdir()
        result = self.run_script(self.userspace / "build.sh", "release")
        self.assertEqual(66, result.returncode)
        self.assertIn("existing apps/erm_user", result.stderr)
        self.assertEqual([], self.records())

    def test_missing_parent_config_fails_before_build(self):
        (self.root / "config/erm-user.sys.config").unlink()
        result = self.run_script(self.userspace / "build.sh", "release")
        self.assertEqual(66, result.returncode)
        self.assertEqual([], self.records())

    def test_desktop_entry_delegates(self):
        result = self.run_script(self.desktop / "build.sh", "pkg", "-t", "deb")
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual("prod,erm_user,erm_pkg", record["argv"][1])

    def test_raw_profile_without_adapter_is_rejected(self):
        env = self.env.copy()
        env["ERM_USERSPACE_BUILD"] = "1"
        env.pop("ERM_USERSPACE_CONFIG_READY", None)
        result = self.run_script(self.userspace / "build-native.sh", env=env)
        self.assertNotEqual(0, result.returncode)
        self.assertEqual([], self.records())

    def test_native_build_failure_propagates(self):
        env = self.env.copy()
        env.update(ERM_USERSPACE_BUILD="1", ERM_USERSPACE_CONFIG_READY="1", BUILD_TEST_NATIVE_EXIT="29")
        result = self.run_script(self.userspace / "build-native.sh", env=env)
        self.assertEqual(29, result.returncode)
        self.assertEqual(["-C", str(self.root / "apps/erm/c_src"), "-f", "Makefile.dm"], self.records()[0]["argv"])

    def test_tar_contains_staged_desktop_payload(self):
        env, release = self.stage_environment("tar")
        result = self.run_script(self.userspace / "stage-release.sh", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["verify-release.escript", "stage-release.escript"], [x["command"] for x in self.records()])
        with tarfile.open(release.parent / "erm-user-desktop.tar.gz") as archive:
            self.assertEqual(b"staged desktop helper\n", archive.extractfile("./bin/erm-setup").read())
            self.assertEqual(b"release payload\n", archive.extractfile("./payload").read())
        self.assertEqual([], list(release.parent.glob("*.tmp.*")))

    def test_verification_failure_prevents_staging_and_tar(self):
        env, release = self.stage_environment("tar")
        env["BUILD_TEST_VERIFY_EXIT"] = "23"
        result = self.run_script(self.userspace / "stage-release.sh", env=env)
        self.assertEqual(23, result.returncode)
        self.assertEqual(["verify-release.escript"], [x["command"] for x in self.records()])
        self.assertFalse((release.parent / "erm-user-desktop.tar.gz").exists())

    def test_staging_failure_prevents_tar(self):
        env, release = self.stage_environment("tar")
        env["BUILD_TEST_STAGE_EXIT"] = "31"
        result = self.run_script(self.userspace / "stage-release.sh", env=env)
        self.assertEqual(31, result.returncode)
        self.assertFalse((release.parent / "erm-user-desktop.tar.gz").exists())

    def test_package_stages_correct_release_in_custom_build_directory(self):
        env, release = self.stage_environment("pkg", "erm-user")
        result = self.run_script(self.userspace / "stage-release.sh", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        records = self.records()
        self.assertEqual([str(release)], records[0]["argv"])
        self.assertEqual([str(release), str(self.root)], records[1]["argv"])
        self.assertFalse((release.parent / "erm-user-desktop.tar.gz").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
