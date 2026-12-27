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


def desk_dependencies(target):
    packages = {"pacman": ("python-cairo", "python-gobject", "gtk3"),
                "deb": ("python3-gi-cairo", "python3-gi", "gir1.2-gtk-3.0"),
                "rpm": ("python3-cairo", "python3-gobject", "gtk3")}
    return [arg for name in ("ca-certificates", "curl", *packages[target]) for arg in ("--depends", name)]


@unittest.skipUnless(shutil.which("erl") and shutil.which("erlc"), "requires Erlang development tools")
class WorkbenchVersionTests(unittest.TestCase):
    def test_packaged_work_version_exits(self):
        # Mirror the release launcher's -run path. An escript exits on return,
        # but an interactive VM waits for an explicit shutdown.
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["erlc", "-o", tmp, SOURCE / "apps/erm/src/erm_work.erl"],
                           cwd=tmp, check=True, timeout=30)
            result = subprocess.run(
                ["erl", "+S", "2:2", "-mode", "interactive", "-pa", tmp,
                 "-noshell", "-noinput", "-start_epmd", "false",
                 "-run", "erm_work", "main", "-extra", "--version"],
                cwd=tmp, capture_output=True, text=True, timeout=10)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertIn("ERM Workbench (Erlang/OTP ", result.stdout)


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
        for name in ["build.sh", "rebar3.sh", "require-build-context.sh", "build-native.sh", "stage-desktop.sh", "stage-release.sh"]:
            shutil.copy2(SOURCE / "apps/erm/packaging/userspace" / name, self.userspace / name)
        shutil.copytree(SOURCE / "apps/erm/packaging/userspace/pkg-bin", self.userspace / "pkg-bin")
        shutil.copy2(SOURCE / "apps/erm/packaging/desktop/build.sh", self.desktop / "build.sh")
        shutil.copy2(SOURCE / "apps/erm/packaging/desktop/erm-cli-cleanup", self.desktop / "erm-cli-cleanup")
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
        for name in ["ERM_BUILD_OTP_ROOT", "ERM_BUILD_REBAR3", "ERM_BUILD_ERL_FLAGS", "ERM_BUILD_ERL_LIBS"]:
            self.env.pop(name, None)
        self.otp = self.root / "development otp"
        (self.otp / "bin").mkdir(parents=True)
        self.env["BUILD_TEST_OTP_ROOT"] = str(self.otp)
        self.command("erl", "import os\nprint(os.environ['BUILD_TEST_OTP_ROOT'], end='')\n")
        shutil.copy2(self.bin / "erl", self.otp / "bin/erl")
        self.command("erlc", "")
        shutil.copy2(self.bin / "erlc", self.otp / "bin/erlc")
        # The matched escript fixture handles this file; it is never executed
        # through its shebang or a Python stand-in for the Rebar executable.
        (self.bin / "rebar3").write_text("#!/usr/bin/env escript\n%% command fixture\n")
        (self.bin / "rebar3").chmod(0o755)
        self.command("fpm", """
import json, os, sys
with open(os.environ['BUILD_TEST_LOG'], 'a') as out:
    out.write(json.dumps({'command': 'fpm', 'argv': sys.argv[1:]}) + '\\n')
sys.exit(int(os.environ.get('BUILD_TEST_FPM_EXIT', '0')))
""")
        self.command("make", """
import json, os, sys
with open(os.environ['BUILD_TEST_LOG'], 'a') as out:
    out.write(json.dumps({'command': 'make', 'argv': sys.argv[1:]}) + '\\n')
status = int(os.environ.get('BUILD_TEST_NATIVE_EXIT', '0'))
if not status and sys.argv[-1] == 'all' and not os.environ.get('BUILD_TEST_SKIP_HELPER'):
    from pathlib import Path
    out = Path(os.environ['APITOR_BINDIR']) / 'erm_apitor'
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text('production helper fixture')
    out.chmod(0o644 if os.environ.get('BUILD_TEST_NO_EXEC') else 0o755)
sys.exit(status)
""")
        self.command("escript", """
import json, os, subprocess, sys
from pathlib import Path
name = Path(sys.argv[1]).name
if name == 'rebar3':
    if os.environ.get('BUILD_TEST_PUBLIC_PROBE'):
        probe = Path(os.environ['BUILD_TEST_PUBLIC_PROBE'])
        probe.mkdir()
        (probe / 'artifact').write_text('public release artifact\\n')
    with open(os.environ['BUILD_TEST_LOG'], 'a') as out:
        out.write(json.dumps({'command': 'rebar3', 'argv': sys.argv[2:], 'cwd': os.getcwd(),
            'env': {key: os.environ.get(key) for key in ['ERM_USERSPACE_BUILD', 'ERM_USERSPACE_ACTION',
                      'ERM_USERSPACE_RELEASE', 'ERM_PKG_REAL_FPM', 'REBAR_CONFIG', 'ROOTDIR', 'BINDIR', 'EMU', 'PROGNAME',
                      'ERL_ROOTDIR', 'ESCRIPT_EMULATOR', 'ERLC_EMULATOR', 'ERL_OTP29_FLAGS', 'PATH',
                      'HOME', 'ERL_FLAGS', 'ERL_AFLAGS', 'ERL_ZFLAGS', 'ERL_LIBS', 'DIAGNOSTIC',
                      'ERL_COMPILER_OPTIONS', 'https_proxy', 'http_proxy', 'no_proxy',
                      'REBAR_GLOBAL_CONFIG_DIR']}}) + '\\n')
    if os.environ.get('BUILD_TEST_FPM_ARGS'):
        sys.exit(subprocess.call(['fpm', *json.loads(os.environ['BUILD_TEST_FPM_ARGS'])]))
    sys.exit(int(os.environ.get('BUILD_TEST_REBAR_EXIT', '0')))
with open(os.environ['BUILD_TEST_LOG'], 'a') as out:
    out.write(json.dumps({'command': name, 'argv': sys.argv[2:]}) + '\\n')
if name == 'verify-release.escript':
    sys.exit(int(os.environ.get('BUILD_TEST_VERIFY_EXIT', '0')))
status = int(os.environ.get('BUILD_TEST_STAGE_EXIT', '0'))
if not status:
    target = Path(sys.argv[2]) / 'bin/erm-setup'
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text('staged desktop helper\\n')
    share = Path(sys.argv[2]) / 'share/erm-desktop'
    share.mkdir(parents=True, exist_ok=True)
    for asset in ('erm-robotics.desktop', 'org.damagebdd.erm.apitor.policy'):
        if asset != os.environ.get('BUILD_TEST_SKIP_ASSET'):
            (share / asset).write_text(asset)
sys.exit(status)
""")
        shutil.copy2(self.bin / "escript", self.otp / "bin/escript")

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
        app = release / "lib/erm-1/ebin/erm.app"
        app.parent.mkdir(parents=True)
        app.touch()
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

    def test_release_and_tar_do_not_require_fpm_or_change_package_path(self):
        (self.bin / "fpm").unlink()
        for action in ["release", "tar"]:
            with self.subTest(action=action):
                result = self.run_script(self.userspace / "build.sh", action)
                self.assertEqual(0, result.returncode, result.stderr)
                record = self.records()[-1]
                self.assertEqual(str(self.otp / "bin") + os.pathsep + self.env["PATH"],
                                 record["env"]["PATH"])

    def test_private_desktop_umask_does_not_make_build_artifacts_private(self):
        env = self.env.copy()
        probe = self.root / 'public release artifacts'
        env['BUILD_TEST_PUBLIC_PROBE'] = str(probe)
        result = subprocess.run([str(self.userspace / 'build.sh')],
                                cwd=self.temporary.name, env=env, umask=0o077,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(probe.stat().st_mode & 0o777, 0o755)
        self.assertEqual((probe / 'artifact').stat().st_mode & 0o777, 0o644)

    def test_package_uses_hyphenated_profile_and_preserves_arguments(self):
        args = ["--target", "arch", "--version", "1.2.3", "--out", "packages with spaces"]
        result = self.run_script(self.userspace / "build.sh", "pkg", *args)
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual(["as", "prod,erm_user,erm_pkg", "pkg", "gen", *args, "--fpm"], record["argv"])
        self.assertEqual("erm-user", record["env"]["ERM_USERSPACE_RELEASE"])
        self.assertEqual(str(self.bin / "fpm"), record["env"]["ERM_PKG_REAL_FPM"])
        self.assertEqual(str(self.userspace / "pkg-bin"), record["env"]["PATH"].split(os.pathsep)[1])

    def test_package_child_fpm_receives_upgrade_hook(self):
        args = ["-s", "dir", "-t", "pacman", "-n", "erm-user", "--after-install",
                "post install script.sh", "release payload/=/opt/erm-user"]
        env = self.env.copy()
        env["BUILD_TEST_FPM_ARGS"] = json.dumps(args)
        result = self.run_script(self.userspace / "build.sh", "pkg", "--target", "arch", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        rebar, fpm = self.records()
        self.assertEqual("rebar3", rebar["command"])
        self.assertEqual(["--after-upgrade", "post install script.sh",
                          "--after-remove", str(self.desktop / "erm-cli-cleanup"),
                          "--depends", "gst-libav", "--depends", "gst-plugins-good",
                          "--depends", "gst-plugins-base", *desk_dependencies("pacman"),
                          "--depends", "xdg-desktop-portal",
                          "--depends", "i3lock", "--depends", "xorg-xprop", *args], fpm["argv"])

    def test_erm_package_cleanup_hook_is_added_for_all_native_targets(self):
        env = self.env.copy()
        env["ERM_PKG_REAL_FPM"] = str(self.bin / "fpm")
        for target, xprop in (("deb", "x11-utils"), ("rpm", "xprop"), ("pacman", "xorg-xprop")):
            with self.subTest(target=target):
                args = ["-t", target, "--name=erm-user", "payload"]
                result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
                self.assertEqual(result.returncode, 0, result.stderr)
                media = (["--depends", "gst-libav", "--depends", "gst-plugins-good",
                          "--depends", "gst-plugins-base"] if target == "pacman" else [])
                self.assertEqual(["--after-remove", str(self.desktop / "erm-cli-cleanup"),
                                  *media, *desk_dependencies(target), "--depends", "xdg-desktop-portal",
                                  "--depends", "i3lock", "--depends", xprop, *args],
                                 self.records()[-1]["argv"])

    def test_arch_media_dependencies_preserve_existing_version_constraints(self):
        env = dict(self.env, ERM_PKG_REAL_FPM=str(self.bin / "fpm"))
        args = ["-t", "pacman", "-n", "erm-user", "--after-remove", "cleanup",
                *desk_dependencies("pacman"), "--depends", "xorg-xprop", "--depends", "i3lock",
                "--depends", "xdg-desktop-portal >= 1.18",
                "-d", "gst-plugins-base >= 1.24", "--depends=gst-plugins-good>=1.24",
                "--depends", "gst-libav=1.24", "payload"]
        result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        expected = {"xdg-desktop-portal >= 1.18": "xdg-desktop-portal>=1.18",
                    "gst-plugins-base >= 1.24": "gst-plugins-base>=1.24"}
        self.assertEqual([expected.get(a, a) for a in args], self.records()[-1]["argv"])

    def test_only_arch_erm_dependency_arguments_are_compacted(self):
        env = dict(self.env, ERM_PKG_REAL_FPM=str(self.bin / "fpm"))
        pin = "example <= 2:3.0-1"
        for target, name in (("pacman", "erm-user"), ("deb", "erm-user"),
                             ("rpm", "erm-user"), ("pacman", "other")):
            with self.subTest(target=target, name=name):
                args = ["--depends=" + pin, "--description", "--depends=" + pin,
                        "-t", target, "-n", name, "--", "-d", pin, "payload with spaces"]
                result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
                self.assertEqual(0, result.returncode, result.stderr)
                if target == "pacman" and name == "erm-user":
                    args[0] = "--depends=example<=2:3.0-1"
                self.assertEqual(args, self.records()[-1]["argv"][-len(args):])

    def test_missing_arch_media_dependency_is_inserted_before_payload_separator(self):
        env = dict(self.env, ERM_PKG_REAL_FPM=str(self.bin / "fpm"))
        args = ["--output-type=pacman", "--name=erm-user", "--after-remove", "cleanup",
                *desk_dependencies("pacman"), "--depends", "xorg-xprop", "--depends", "i3lock",
                "--depends", "xdg-desktop-portal",
                "--depends=gst-plugins-base", "-d", "gst-plugins-good", "--", "payload with spaces"]
        result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["--depends", "gst-libav", *args], self.records()[-1]["argv"])

    def test_arch_media_dependencies_do_not_leak_to_other_packages(self):
        env = dict(self.env, ERM_PKG_REAL_FPM=str(self.bin / "fpm"))
        args = ["-t", "pacman", "--name", "another-app", "payload"]
        result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(args, self.records()[-1]["argv"])

    def test_existing_locker_and_display_dependencies_are_preserved_once(self):
        env = dict(self.env, ERM_PKG_REAL_FPM=str(self.bin / "fpm"))
        args = ["-t", "deb", "-n", "erm-user", "--depends", "i3lock", "--depends=x11-utils",
                "--depends=xdg-desktop-portal", *desk_dependencies("deb"), "--after-remove", "cleanup", "payload"]
        result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(args, self.records()[-1]["argv"])

    def test_explicit_package_cleanup_hook_is_preserved(self):
        env = self.env.copy()
        env["ERM_PKG_REAL_FPM"] = str(self.bin / "fpm")
        for hook in (["--after-remove", "operator cleanup"], ["--after-remove=operator cleanup"]):
            args = ["-t", "deb", "-n", "erm-user", *hook, "payload"]
            result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual([*desk_dependencies("deb"), "--depends", "xdg-desktop-portal", "--depends", "i3lock",
                              "--depends", "x11-utils", *args], self.records()[-1]["argv"])

    def test_adapter_preserves_non_arch_commands_and_exit_status(self):
        env = self.env.copy()
        env.update(ERM_PKG_REAL_FPM=str(self.bin / "fpm"), BUILD_TEST_FPM_EXIT="23")
        for target in ["deb", "rpm"]:
            with self.subTest(target=target):
                args = ["-t", target, "--after-install", "script with spaces", "payload"]
                result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
                self.assertEqual(23, result.returncode, result.stderr)
                self.assertEqual(args, self.records()[-1]["argv"])

    def test_adapter_preserves_explicit_upgrade_hook(self):
        env = self.env.copy()
        env["ERM_PKG_REAL_FPM"] = str(self.bin / "fpm")
        for upgrade in [["--after-upgrade", "custom upgrade"], ["--after-upgrade=custom upgrade"]]:
            with self.subTest(upgrade=upgrade):
                args = ["--output-type=pacman", "--after-install=ordinary install", *upgrade, "payload"]
                result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(args, self.records()[-1]["argv"])

    def test_adapter_quotes_hook_path_and_does_not_parse_description_as_option(self):
        env = self.env.copy()
        env["ERM_PKG_REAL_FPM"] = str(self.bin / "fpm")
        hook = "post install; $(literal) ' hook"
        args = ["--output-type", "pacman", "--description", "--after-upgrade",
                "--after-install=" + hook, "payload with spaces"]
        result = self.run_script(self.userspace / "pkg-bin/fpm", *args, env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["--after-upgrade", hook, *args], self.records()[-1]["argv"])

    def test_adapter_rejects_self_delegation(self):
        env = self.env.copy()
        adapter = self.userspace / "pkg-bin/fpm"
        env["ERM_PKG_REAL_FPM"] = str(adapter)
        result = self.run_script(adapter, "--version", env=env)
        self.assertEqual(69, result.returncode, result.stderr)
        self.assertIn("delegate to itself", result.stderr)
        self.assertEqual([], self.records())

    def test_build_drops_release_launcher_internals_and_preserves_user_build_environment(self):
        env = self.env.copy()
        internals = {"ROOTDIR": "/old/release", "BINDIR": "/old/release/erts/bin",
                     "EMU": "old-beam", "PROGNAME": "old-erl", "ERL_ROOTDIR": "/old/release",
                     "ERL_FLAGS": "-root /old/release", "ERL_AFLAGS": "-pa /old/release/lib",
                     "ERL_ZFLAGS": "-mode embedded", "ERL_LIBS": "/old/release/lib",
                     "ERL_OTP29_FLAGS": "-root /old/release"}
        preserved = {"HOME": str(self.root / "user home"),
                     "ERL_COMPILER_OPTIONS": "[debug_info]", "DIAGNOSTIC": "1",
                     "https_proxy": "http://proxy.example:8118", "http_proxy": "http://proxy.example:8118",
                     "no_proxy": "localhost,127.0.0.1", "REBAR_GLOBAL_CONFIG_DIR": str(self.root / "rebar config")}
        env.update(internals)
        env.update(ESCRIPT_EMULATOR="/old/release/bin/erl", ERLC_EMULATOR="/old/release/bin/erl")
        env.update(preserved)
        result = self.run_script(self.userspace / "build.sh", "pkg", "--target", "arch", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        for name in internals:
            self.assertIsNone(record["env"][name], name)
        for name, value in preserved.items():
            self.assertEqual(value, record["env"][name], name)
        for name in ["ESCRIPT_EMULATOR", "ERLC_EMULATOR"]:
            self.assertEqual(str(self.otp / "bin/erl"), record["env"][name], name)
        self.assertEqual(os.pathsep.join([str(self.otp / "bin"), str(self.userspace / "pkg-bin"),
                                        env["PATH"]]), record["env"]["PATH"])

    def test_explicit_build_flags_and_libraries_are_forwarded(self):
        env = self.env.copy()
        env.update(ERM_BUILD_OTP_ROOT=str(self.otp), ERM_BUILD_REBAR3=str(self.bin / "rebar3"),
                   ERM_BUILD_ERL_FLAGS="+S 2:2 +A 2", ERM_BUILD_ERL_LIBS=str(self.root / "build libraries"),
                   ERL_FLAGS="-root /old/release", ERL_LIBS="/old/release/lib")
        result = self.run_script(self.userspace / "build.sh", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual(env["ERM_BUILD_ERL_FLAGS"], record["env"]["ERL_FLAGS"])
        self.assertEqual(env["ERM_BUILD_ERL_LIBS"], record["env"]["ERL_LIBS"])

    def test_explicit_incomplete_otp_does_not_fall_back(self):
        env = self.env.copy()
        env["ERM_BUILD_OTP_ROOT"] = str(self.root / "missing otp")
        result = self.run_script(self.userspace / "build.sh", env=env)
        self.assertEqual(69, result.returncode, result.stderr)
        self.assertIn("not a complete development OTP", result.stderr)
        self.assertEqual([], self.records())

    def test_shell_rebar_wrapper_has_actionable_error(self):
        self.command("rebar3", "raise SystemExit('must not execute shell/interpreter wrapper')\n")
        result = self.run_script(self.userspace / "build.sh")
        self.assertEqual(69, result.returncode, result.stderr)
        self.assertIn("ERM_BUILD_REBAR3", result.stderr)
        self.assertEqual([], self.records())

    def test_rebar_failure_propagates(self):
        env = self.env.copy()
        env["BUILD_TEST_REBAR_EXIT"] = "27"
        result = self.run_script(self.userspace / "build.sh", env=env)
        self.assertEqual(27, result.returncode, result.stderr)

    def test_rebar_symlink_preserves_escript_main_module_basename(self):
        rebar = self.bin / "rebar3"
        versioned = self.bin / "rebar3-versioned"
        rebar.rename(versioned)
        rebar.symlink_to(versioned.name)
        result = self.run_script(self.userspace / "build.sh")
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual("rebar3", record["command"])

    def test_general_rebar_wrapper_preserves_command_and_working_directory(self):
        result = self.run_script(self.userspace / "rebar3.sh", "shell")
        self.assertEqual(0, result.returncode, result.stderr)
        record, = self.records()
        self.assertEqual(["shell"], record["argv"])
        self.assertEqual(self.temporary.name, record["cwd"])
        self.assertIsNone(record["env"]["ERM_USERSPACE_BUILD"])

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

    def test_native_preflight_checks_apitor_development_tools(self):
        env = dict(self.env, ERM_USERSPACE_BUILD="1", ERM_USERSPACE_CONFIG_READY="1")
        result = self.run_script(self.userspace / "build-native.sh", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["-C", str(self.root / "apps/erm/c_src/apitor"), "check"], self.records()[-1]["argv"])

    def test_release_refreshes_a_cached_apitor_port(self):
        env, release = self.stage_environment()
        helper = release / "lib/erm-1/priv/bin/erm_apitor"
        helper.parent.mkdir(parents=True)
        helper.write_text("stale")
        result = self.run_script(self.userspace / "stage-release.sh", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("production helper fixture", helper.read_text())
        self.assertTrue(os.access(helper, os.X_OK))

    def test_incomplete_robotics_payload_never_reaches_archive(self):
        env, release = self.stage_environment("tar")
        for key, value, error in [
                ("BUILD_TEST_NATIVE_EXIT", "29", 29),
                ("BUILD_TEST_SKIP_HELPER", "1", 66),
                ("BUILD_TEST_NO_EXEC", "1", 66),
                ("BUILD_TEST_SKIP_ASSET", "org.damagebdd.erm.apitor.policy", 66),
                ("BUILD_TEST_SKIP_ASSET", "erm-robotics.desktop", 66)]:
            with self.subTest(key=key, value=value):
                shutil.rmtree(release / "share", ignore_errors=True)
                shutil.rmtree(release / "lib/erm-1/priv", ignore_errors=True)
                result = self.run_script(self.userspace / "stage-release.sh", env={**env, key: value})
                self.assertEqual(error, result.returncode, result.stderr)
                self.assertFalse((release.parent / "erm-user-desktop.tar.gz").exists())

    def test_tar_contains_staged_desktop_payload(self):
        env, release = self.stage_environment("tar")
        result = self.run_script(self.userspace / "stage-release.sh", env=env)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["verify-release.escript", "stage-release.escript", "make"], [x["command"] for x in self.records()])
        with tarfile.open(release.parent / "erm-user-desktop.tar.gz") as archive:
            self.assertEqual(b"staged desktop helper\n", archive.extractfile("./bin/erm-setup").read())
            self.assertEqual(b"release payload\n", archive.extractfile("./payload").read())
            helper = archive.getmember("./lib/erm-1/priv/bin/erm_apitor")
            self.assertEqual(0o755, helper.mode)
            self.assertEqual(b"production helper fixture", archive.extractfile(helper).read())
            for asset in ("erm-robotics.desktop", "org.damagebdd.erm.apitor.policy"):
                self.assertTrue(archive.getmember("./share/erm-desktop/" + asset).isfile())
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
        self.assertEqual(["-C", str(self.root / "apps/erm/c_src/apitor"), "all"], records[2]["argv"])
        self.assertTrue(os.access(release / "lib/erm-1/priv/bin/erm_apitor", os.X_OK))
        self.assertFalse((release.parent / "erm-user-desktop.tar.gz").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
