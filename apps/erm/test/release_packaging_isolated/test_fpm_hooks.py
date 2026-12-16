#!/usr/bin/env python3
"""Build real FPM Arch archives and execute their extracted lifecycle scripts.

Uses temporary payloads, offline roots, and hook logs. Never invokes pacman
or live system services. Requires fpm (or ERM_TEST_FPM) and bsdtar on PATH.
"""
import importlib.util
import os
from pathlib import Path
import shutil
import shlex
import subprocess
import sys
import tarfile
import tempfile
import unittest

SOURCE = Path(sys.argv.pop(1)).resolve()
FPM = shutil.which(os.environ.get("ERM_TEST_FPM", "fpm"))
BSDTAR = shutil.which("bsdtar")


@unittest.skipUnless(FPM and BSDTAR, "Real FPM and bsdtar are required for Arch archive tests")
class ArchHookTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="erm fpm hooks ")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.env = os.environ.copy()
        self.env["ERM_PKG_REAL_FPM"] = str(Path(FPM).resolve())
        self.log = self.root / "hook.log"
        self.env["ERM_FPM_TEST_LOG"] = str(self.log)
        self.payload = self.root / "release payload"
        self.payload.mkdir()
        (self.payload / "marker").write_text("fixture payload\n")
        self.install = self.root / "post install.sh"
        self.install.write_text('#!/bin/sh\nset -eu\nprintf "install:%s\\n" "$*" >> "$ERM_FPM_TEST_LOG"\n')
        self.install.chmod(0o755)
        self.adapter = SOURCE / "apps/erm/packaging/userspace/pkg-bin/fpm"

    def package_script(self, *extra, destination="/opt/erm-hook-fixture", package_name="erm-hook-fixture"):
        archive = self.root / "erm-hook-fixture.pkg.tar.gz"
        result = subprocess.run([
            str(self.adapter), "-s", "dir", "-t", "pacman", "-n", package_name,
            "-v", "1.0.1", "-a", "x86_64", "-p", str(archive), "--force",
            "--pacman-compression", "gz", "--after-install", str(self.install),
            *extra, str(self.payload) + "/=" + destination,
        ], cwd=self.root, env=self.env, text=True, capture_output=True, timeout=60)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        with tarfile.open(archive) as package:
            names = package.getnames()
            member = next(name for name in names if name in [".INSTALL", "./.INSTALL"])
            script_text = package.extractfile(member).read().decode()
        script = self.root / ".INSTALL"
        script.write_text(script_text)
        return script

    def execute_hook(self, script, name, *versions):
        result = subprocess.run([
            "/bin/sh", "-c", '. "$1"; shift; "$@"', "sh", str(script), name, *versions,
        ], cwd=self.root, env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        return result

    def test_install_upgrade_and_same_version_reinstall_execute_setup_hook(self):
        script = self.package_script()
        self.execute_hook(script, "post_install", "1.0.1")
        self.execute_hook(script, "post_upgrade", "1.0.1", "1.0.0")
        self.execute_hook(script, "post_upgrade", "1.0.1", "1.0.1")
        self.assertEqual([
            "install:1.0.1", "install:1.0.1 1.0.0", "install:1.0.1 1.0.1",
        ], self.log.read_text().splitlines())

    def test_explicit_upgrade_script_is_not_replaced(self):
        upgrade = self.root / "custom upgrade.sh"
        upgrade.write_text('#!/bin/sh\nprintf "upgrade:%s\\n" "$*" >> "$ERM_FPM_TEST_LOG"\n')
        upgrade.chmod(0o755)
        script = self.package_script("--after-upgrade", str(upgrade))
        self.execute_hook(script, "post_install", "1.0.1")
        self.execute_hook(script, "post_upgrade", "1.0.1", "1.0.0")
        self.assertEqual(["install:1.0.1", "upgrade:1.0.1 1.0.0"], self.log.read_text().splitlines())

    def test_real_package_embeds_independent_cli_cleanup(self):
        script = self.package_script(package_name="erm-user", destination="/opt/erm-user")
        offline = self.root / "offline"
        commands = offline / "usr/bin"
        commands.mkdir(parents=True)
        for name in ("erm", "erm-shell"):
            (commands / name).symlink_to(f"/opt/erm-user/bin/{name}")
        replacement = offline / "opt/erm-user/bin/erm"
        replacement.parent.mkdir(parents=True)
        replacement.write_text("replacement release")
        # Feed the hook its supported offline-root argument rather than ever
        # invoking package removal against the machine running this test.
        self.execute_hook(script, "post_remove", "--root", str(offline))
        self.assertTrue((commands / "erm").is_symlink())
        replacement.unlink()
        self.execute_hook(script, "post_remove", "--root", str(offline))
        self.assertFalse((commands / "erm").is_symlink())
        self.assertFalse((commands / "erm-shell").is_symlink())

    def test_real_arch_package_declares_audio_runtime_once(self):
        self.package_script("--depends", "gst-libav >= 1.24", "--depends=gst-plugins-good",
                            package_name="erm-user", destination="/opt/erm-user")
        with tarfile.open(self.root / "erm-hook-fixture.pkg.tar.gz") as package:
            member = next(name for name in package.getnames() if name in [".PKGINFO", "./.PKGINFO"])
            metadata = package.extractfile(member).read().decode()
        dependencies = [line.split(" = ", 1)[1] for line in metadata.splitlines()
                        if line.startswith("depend = ")]
        self.assertEqual(["gst-plugins-base"], [d for d in dependencies if d.startswith("gst-plugins-base")])
        self.assertEqual(["gst-plugins-good"], [d for d in dependencies if d.startswith("gst-plugins-good")])
        self.assertEqual(["gst-libav>=1.24"], [d for d in dependencies if d.startswith("gst-libav")])
        self.assertNotIn("pipewire-pulse", dependencies)
        self.assertNotIn("pulseaudio", dependencies)

    def test_private_source_hook_modes_recover_through_real_provider_runner(self):
        plugin = os.environ.get("ERM_TEST_PKG_SOURCE")
        if not plugin or not shutil.which("escript"):
            self.skipTest("Set ERM_TEST_PKG_SOURCE and provide escript for the real provider/setup check")
        # Reuse the offline installer fixture: its release validation and setup
        # are production scripts, while service commands only record argv.
        spec = importlib.util.spec_from_file_location(
            "erm_setup_fixture", SOURCE / "apps/erm/test/packaging_install_isolated/test_setup.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        setup = module.SetupTests()
        setup.setUp()
        self.addCleanup(setup.tearDown)
        self.payload = setup.release
        self.env.update(setup.env)
        source_hooks = self.root / "private source hooks"
        source_hooks.mkdir(mode=0o700)
        source_hook = source_hooks / "40-erm-setup.sh"
        target = setup.root / "opt/erm-user"
        source_hook.write_text("#!/bin/sh\nset -eu\nexec " +
            shlex.join([str(target / "bin/erm-setup"), "post-install", "--root", str(setup.root),
                        "--login-manager", "keep"]) + "\n")
        source_hook.chmod(0o700)
        hooks = self.payload / "postinst.d"
        hooks.mkdir(mode=0o755)
        # This is the provider's actual copy operation after release staging.
        subprocess.run(["cp", "-a", str(source_hooks) + "/.", str(hooks) + "/"], check=True)
        self.assertEqual(0o700, hooks.stat().st_mode & 0o777)
        self.assertEqual(0o700, (hooks / source_hook.name).stat().st_mode & 0o777)
        with setup.manifest.open("a") as manifest:
            manifest.write("postinst.d\n")

        generator = self.root / "provider_runner.escript"
        generator.write_text('''#!/usr/bin/env escript
-mode(compile).
main([Plugin,Output,Prefix,Log]) ->
    Result = compile:file(Plugin,[binary,export_all,return_errors,return_warnings]),
    Binary = case Result of
        {ok,rebar3_pkg_prv,B} -> B;
        {ok,rebar3_pkg_prv,B,_} -> B
    end,
    {module,rebar3_pkg_prv} = code:load_binary(rebar3_pkg_prv,Plugin,Binary),
    Vars = #{app => "erm-user", install_prefix => Prefix, log_dir => Log},
    ok = file:write_file(Output,rebar3_pkg_prv:fpm_postinst_script(Vars)).
''')
        result = subprocess.run(["escript", str(generator), str(Path(plugin).resolve()),
                                 str(self.install), str(target.parent), str(self.root / "runner log")],
                                env=self.env, text=True, capture_output=True, timeout=30)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        script = self.package_script(destination="/opt/erm-user")
        with tarfile.open(self.root / "erm-hook-fixture.pkg.tar.gz") as archive:
            member = next(entry for entry in archive.getmembers()
                          if entry.name.rstrip("/") == "opt/erm-user/postinst.d")
            self.assertEqual(0o700, member.mode)
            archive.extractall(setup.root, filter="data")
        # Model pacman's preservation of an already installed directory mode.
        (target / "releases/0.1.0").chmod(0o700)
        result = self.execute_hook(script, "post_upgrade", "1.0.1", "1.0.1")
        self.assertIn("Running 40-erm-setup.sh", result.stdout)
        self.assertIn("Restored public permissions", result.stdout)
        for path in [target / "postinst.d", target / "postinst.d/40-erm-setup.sh",
                     target / "releases/0.1.0"]:
            self.assertEqual(0o755, path.stat().st_mode & 0o777, str(path))
        self.assertTrue((setup.root / "usr/lib/systemd/user/erm-user.service").is_file())
        self.assertTrue(all(call[0] == "systemctl" and "--root" in call for call in setup.calls()))


if __name__ == "__main__":
    unittest.main(verbosity=2)
