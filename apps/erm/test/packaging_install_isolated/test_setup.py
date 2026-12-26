#!/usr/bin/env python3
"""Exercise actual setup against offline roots; no host services are changed."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2]
PACKAGE = APP / "packaging"
RECORDER = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
with Path(os.environ["ERM_SETUP_TEST_LOG"]).open("a") as out:
    out.write(json.dumps([Path(sys.argv[0]).name, *sys.argv[1:]]) + "\\n")
if Path(sys.argv[0]).name == "erm-login-manager":
    raise SystemExit(int(os.environ.get("ERM_SETUP_TEST_DM_EXIT", "0")))
raise SystemExit(0)
"""

class SetupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="erm setup ")
        self.base = Path(self.temp.name)
        self.release = self.base / "release"
        self.root = self.base / "offline"
        self.root.mkdir()
        self.log = self.base / "commands.jsonl"
        self.commands = self.base / "commands"
        self.commands.mkdir()
        for name in ["systemctl", "systemd-sysusers", "systemd-tmpfiles"]:
            p = self.commands / name
            p.write_text(RECORDER)
            p.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.commands) + os.pathsep + os.environ["PATH"],
                        ERM_SETUP_TEST_LOG=str(self.log))
        self.env.pop("ERM_LOGIN_MANAGER", None)
        for name in ["erm", "elocate", "erm-user", "erm-desk", "erm-desktop", "erm-tty-owner", "erm-session", "erm-session-ready",
                     "erm-login-manager"]:
            p = self.release / "bin" / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(RECORDER)
            p.chmod(0o755)
        (self.release / "bin/erm-shell").symlink_to("erm")
        self.setup = self.release / "bin/erm-setup"
        shutil.copy2(PACKAGE / "desktop/erm-setup", self.setup)
        # Run the real read-only release validation; a wrapper stub missed
        # missing boot files and root-only permissions in installed payloads.
        shutil.copy2(PACKAGE / "desktop/erm-desktop", self.release / "bin/erm-desktop")
        files = {
            "releases/start_erl.data": "1.2.3 0.1.0",
            "releases/0.1.0/desktop_clean.boot": "fixture desktop boot\n",
            "releases/0.1.0/start_clean.boot": "fixture clean boot\n",
            "releases/0.1.0/start.boot": "fixture runtime boot\n",
            "lib/erm-0.1.0/ebin/erm.app": "fixture application\n",
            "share/erm-user/systemd/user/erm-user.service": "[Unit]\\nDescription=Fixture\\n",
            "share/erm-user/systemd/user/erm-panel.service": "[Unit]\nDescription=Panel fixture\n",
            "share/erm-user/erm-autostart.desktop": "[Desktop Entry]\\nName=ERM\\n",
            "share/erm-user/erm-herbstluftwm.desktop": "[Desktop Entry]\\nName=ERM (herbstluftwm)\\n",
        }
        for name, contents in files.items():
            p = self.release / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(contents)
        for name in ("erlexec", "beam.smp", "run_erl", "to_erl", "erl"):
            p = self.release / "erts-1.2.3/bin" / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text("#!/bin/sh\nexit 0\n")
            p.chmod(0o755)
        # Setup must validate the port, never run it while staging or installing.
        self.apitor = self.release / "lib/erm-0.1.0/priv/bin/erm_apitor"
        self.apitor.parent.mkdir(parents=True)
        self.apitor.write_text("#!/bin/sh\nexit 99\n")
        self.apitor.chmod(0o755)
        mappings = {
            "erm-desk.desktop": PACKAGE.parent / "priv/applications/erm-desk.desktop",
            "erm-robotics.desktop": PACKAGE.parent / "priv/applications/erm-robotics.desktop",
            "greetd.toml": PACKAGE / "greetd/config.toml",
            "greetd-switch.toml": PACKAGE / "greetd/switch.toml",
            "greeter.config": PACKAGE / "sysconfig/greeter.config",
            "session-host.config": PACKAGE / "sysconfig/session-host.config",
        }
        for name in ["org.damagebdd.erm.apitor.policy",
                     "check-switch-vt.py", "erm-greetd-switch.service", "greetd-erm.conf", "erm-session.target", "erm-greeter.sysusers",
                     "erm.portal", "erm-portals.conf", "org.freedesktop.impl.portal.desktop.erm.service",
                     "xdg-desktop-portal-erm.service",
                     "erm-greeter.tmpfiles", "erm_greeter", "erm_session", "install.sh"]:
            mappings[name] = PACKAGE / "desktop" / name
        for name, source in mappings.items():
            p = self.release / "share/erm-desktop" / name
            p.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, p)
        shutil.copy2(PACKAGE / "userspace/install.sh", self.release / "share/erm-user/install.sh")
        self.manifest = self.release / "share/erm-desktop/public-directories.manifest"
        directories = sorted(str(path.relative_to(self.release))
                             for path in self.release.rglob("*") if path.is_dir())
        self.manifest.write_text(".\n" + "\n".join(directories) + "\n")
        # Mirror stage-release.escript in the private fixture even when
        # checkout files inherited a restrictive umask.
        for path in (self.release, *self.release.rglob("*")):
            if not path.is_symlink():
                path.chmod(0o755 if path.is_dir() or path.stat().st_mode & 0o111 else 0o644)

    def tearDown(self):
        self.temp.cleanup()

    def call(self, *args, env=None, entry=None):
        return subprocess.run([str(entry or self.setup), *args], env=env or self.env,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, timeout=10)

    def install(self, policy="keep"):
        result = self.call("install", str(self.release), "--root", str(self.root),
                           "--login-manager", policy)
        self.assertEqual(result.returncode, 0, result.stdout)
        return result

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_install_enables_graphical_user_unit_and_desktop_entries(self):
        self.install()
        for name in ["opt/erm-user/bin/erm-setup", "usr/lib/systemd/user/erm-user.service",
                     "usr/lib/systemd/user/erm-panel.service", "usr/share/applications/erm-desk.desktop",
                     "usr/share/applications/erm-robotics.desktop",
                     "usr/lib/systemd/user/erm-session.target", "etc/xdg/autostart/erm-autostart.desktop",
                     "usr/share/xsessions/erm-herbstluftwm.desktop", "etc/erm/greeter.config",
                     "etc/greetd/erm.toml", "usr/lib/systemd/system/erm-greetd-switch.service",
                     "usr/lib/sysusers.d/erm-greeter.conf"]:
            self.assertTrue((self.root / name).is_file(), name)
        self.assertIn(["systemctl", "--root", str(self.root), "--global", "enable",
                       "erm-user.service"], self.calls())
        self.assertFalse((self.root / "etc/systemd/system/greetd.service.d/erm.conf").exists())
        self.assertTrue(all(c[0] == "systemctl" for c in self.calls()), self.calls())
        self.assertNotIn("default.target", json.dumps(self.calls()))
        self.assertNotIn("--now", json.dumps(self.calls()))

    def test_portal_is_activated_on_demand_only_for_the_erm_file_chooser(self):
        # No global or user override. Other desktops keep their own preferences.
        override = self.root / "etc/xdg/xdg-desktop-portal/portals.conf"
        override.parent.mkdir(parents=True)
        override.write_text("[preferred]\ndefault=custom\n")
        self.install()
        self.assertEqual(override.read_text(), "[preferred]\ndefault=custom\n")
        portal = self.root / "usr/share/xdg-desktop-portal"
        self.assertFalse((portal / "portals.conf").exists())
        self.assertEqual((portal / "erm-portals.conf").read_text().splitlines(),
                         ["[preferred]", "default=*", "org.freedesktop.impl.portal.FileChooser=erm"])
        service = "org.freedesktop.impl.portal.desktop.erm"
        descriptor = (portal / "portals/erm.portal").read_text().splitlines()
        self.assertIn("DBusName=" + service, descriptor)
        self.assertIn("Interfaces=org.freedesktop.impl.portal.FileChooser;", descriptor)
        self.assertIn("UseIn=ERM;", descriptor)
        activation = (self.root / "usr/share/dbus-1/services" / (service + ".service")).read_text()
        self.assertIn("Name=" + service, activation)
        self.assertIn("Exec=/opt/erm-user/bin/erm-desktop portal", activation)
        self.assertIn("SystemdService=xdg-desktop-portal-erm.service", activation)
        unit = (self.root / "usr/lib/systemd/user/xdg-desktop-portal-erm.service").read_text()
        self.assertIn("BusName=" + service, unit)
        self.assertIn("ExecStart=/opt/erm-user/bin/erm-desktop portal", unit)
        self.assertNotIn("[Install]", unit)
        self.assertNotIn("xdg-desktop-portal", json.dumps(self.calls()))

    def test_secondary_greeter_waits_on_separate_vt_until_selected(self):
        self.install()
        share = self.root / "opt/erm-user/share/erm-desktop"
        self.assertIn("Wants=erm-greetd-switch.service", (share / "greetd-erm.conf").read_text())
        unit = (self.root / "usr/lib/systemd/system/erm-greetd-switch.service").read_text()
        self.assertIn("Conflicts=getty@tty8.service", unit)
        self.assertIn("PartOf=greetd.service", unit)
        self.assertIn("ExecCondition=/usr/bin/python3 -I /opt/erm-user/share/erm-desktop/check-switch-vt.py "
                      "/etc/greetd/erm.toml /opt/erm-user/share/erm-desktop/greetd.toml", unit)
        self.assertIn("ExecStart=greetd --config /opt/erm-user/share/erm-desktop/greetd-switch.toml", unit)
        self.assertNotIn("[Install]", unit)
        toml = (share / "greetd-switch.toml").read_text()
        for field in ('vt = 8', 'switch = false', 'user = "erm-greeter-alt"'):
            self.assertIn(field, toml)
        for path in ("sysusers.d", "tmpfiles.d"):
            self.assertIn("erm-greeter-alt", (self.root / "usr/lib" / path / "erm-greeter.conf").read_text())

    def test_companion_validates_installed_primary_vt(self):
        self.install()
        primary = self.root / "etc/greetd/erm.toml"
        share = self.root / "opt/erm-user/share/erm-desktop"
        argv = [sys.executable, "-I", str(share / "check-switch-vt.py"), str(primary), str(share / "greetd.toml")]
        self.assertEqual(subprocess.run(argv, capture_output=True).returncode, 0)
        for config, allowed in (("[terminal]\nvt=1 # reserved for ERM", sys.version_info >= (3, 11)),
                                ("[terminal]\nvt=8", False), ("[terminal]\nvt='next'", False),
                                ("[terminal]\nvt=true", False), ("[general]", False), ("[", False)):
            with self.subTest(config=config):
                primary.write_text(config)
                self.assertEqual(subprocess.run(argv, capture_output=True).returncode, 0 if allowed else 1)
        primary.unlink()
        self.assertEqual(subprocess.run(argv, capture_output=True).returncode, 1)

        # Exercise the installed script's conservative fallback on modern Python.
        old_python = [sys.executable, "-I", "-c",
                      "import runpy, sys; sys.modules['tomllib'] = None; "
                      "sys.argv = sys.argv[1:]; runpy.run_path(sys.argv[0], run_name='__main__')",
                      *argv[2:]]
        shutil.copyfile(share / "greetd.toml", primary)
        self.assertEqual(subprocess.run(old_python, capture_output=True).returncode, 0)
        primary.write_text("[terminal]\nvt=1")
        self.assertEqual(subprocess.run(old_python, capture_output=True).returncode, 1)

    def test_installs_literal_cli_aliases_inside_offline_root(self):
        self.install()
        for name in ("erm", "erm-shell", "erm-desk", "erm-session", "elocate"):
            alias = self.root / "usr/bin" / name
            self.assertTrue(alias.is_symlink())
            self.assertEqual(os.readlink(alias), f"/opt/erm-user/bin/{name}")
        self.assertEqual(os.readlink(self.root / "usr/bin/erm-dm"), "/opt/erm-user/bin/erm-login-manager")
        self.assertEqual(os.readlink(self.root / "opt/erm-user/bin/erm-shell"), "erm")

    def test_cli_aliases_are_idempotent_on_install_and_package_upgrade(self):
        self.install()
        names = ("erm", "erm-shell", "erm-desk", "elocate", "erm-dm", "erm-session")
        original = {name: (self.root / "usr/bin" / name).lstat().st_ino for name in names}
        self.install()
        result = self.post_install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(original, {name: (self.root / "usr/bin" / name).lstat().st_ino for name in names})

    def test_session_and_dm_commands_preserve_foreign_links_on_install_and_removal(self):
        commands = self.root / "usr/bin"
        commands.mkdir(parents=True)
        for name in ("erm-dm", "erm-session"):
            alias = commands / name
            alias.symlink_to("/opt/operator/command")
            result = self.call("install", str(self.release), "--root", str(self.root))
            self.assertEqual(result.returncode, 73, result.stdout)
            self.assertFalse((self.root / "opt").exists())
            self.assertEqual(self.cleanup_cli().returncode, 0)
            self.assertEqual(os.readlink(alias), "/opt/operator/command")
            alias.unlink()

    def test_locate_preserves_an_existing_foreign_command(self):
        alias = self.root / "usr/bin/elocate"
        alias.parent.mkdir(parents=True)
        alias.symlink_to("/opt/other/elocate")
        result = self.install()
        self.assertIn("Kept existing /usr/bin/elocate", result.stdout)
        self.assertTrue(os.access(self.root / "opt/erm-user/bin/elocate", os.X_OK))
        shutil.rmtree(self.root / "opt/erm-user")
        self.assertEqual(self.cleanup_cli().returncode, 0)
        self.assertEqual(os.readlink(alias), "/opt/other/elocate")

    def test_conflicting_cli_file_is_preserved_before_any_install_changes(self):
        alias = self.root / "usr/bin/erm-shell"
        alias.parent.mkdir(parents=True)
        alias.write_text("operator command")
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(alias.read_text(), "operator command")
        self.assertFalse((self.root / "usr/bin/erm").is_symlink())
        self.assertFalse((self.root / "opt").exists())
        self.assertEqual(self.calls(), [])

    def test_foreign_dangling_cli_symlink_is_preserved(self):
        alias = self.root / "usr/bin/erm"
        alias.parent.mkdir(parents=True)
        alias.symlink_to("/opt/another/erm")
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(os.readlink(alias), "/opt/another/erm")
        self.assertFalse((self.root / "opt").exists())
        self.assertEqual(self.calls(), [])

    def test_symlinked_command_directory_is_rejected(self):
        outside = self.base / "other-commands"
        outside.mkdir()
        (self.root / "usr").mkdir()
        (self.root / "usr/bin").symlink_to(outside)
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertEqual(self.calls(), [])

    def cleanup_cli(self):
        return self.call("--root", str(self.root), entry=PACKAGE / "desktop/erm-cli-cleanup")

    def test_package_cleanup_skips_replacement_release_during_upgrade(self):
        self.install()
        result = self.cleanup_cli()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertTrue((self.root / "usr/bin/erm").is_symlink())
        self.assertTrue((self.root / "usr/bin/erm-shell").is_symlink())

    def test_package_cleanup_removes_only_exact_links_after_final_removal(self):
        self.install()
        shutil.rmtree(self.root / "opt/erm-user")
        shell = self.root / "usr/bin/erm-shell"
        shell.unlink()
        shell.symlink_to("/opt/operator/shell")
        result = self.cleanup_cli()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse((self.root / "usr/bin/erm").is_symlink())
        self.assertFalse(os.path.lexists(self.root / "usr/share/applications/erm-desk.desktop"))
        self.assertFalse(os.path.lexists(self.root / "usr/share/applications/erm-robotics.desktop"))
        self.assertFalse(os.path.lexists(self.root / "usr/bin/erm-desk"))
        self.assertFalse(os.path.lexists(self.root / "usr/bin/erm-dm"))
        self.assertFalse(os.path.lexists(self.root / "usr/bin/erm-session"))
        self.assertFalse(os.path.lexists(self.root / "usr/bin/elocate"))
        self.assertEqual(os.readlink(shell), "/opt/operator/shell")
        self.assertEqual(self.cleanup_cli().returncode, 0)

    def test_package_cleanup_removes_portal_links_but_keeps_replacements(self):
        self.install()
        conf = self.root / "usr/share/xdg-desktop-portal/erm-portals.conf"
        conf.unlink()
        conf.write_text("[preferred]\ndefault=custom\n")
        shutil.rmtree(self.root / "opt/erm-user")
        result = self.cleanup_cli()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(conf.read_text(), "[preferred]\ndefault=custom\n")
        for path in ("usr/lib/systemd/user/xdg-desktop-portal-erm.service",
                     "usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.erm.service",
                     "usr/share/xdg-desktop-portal/portals/erm.portal"):
            self.assertFalse(os.path.lexists(self.root / path), path)

    def test_package_cleanup_keeps_replacement_regular_command(self):
        self.install()
        shutil.rmtree(self.root / "opt/erm-user")
        command = self.root / "usr/bin/erm"
        command.unlink()
        command.write_text("replacement")
        result = self.cleanup_cli()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(command.read_text(), "replacement")
        self.assertFalse((self.root / "usr/bin/erm-shell").is_symlink())

    def test_default_policy_delegates_the_reviewable_prompt(self):
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn(["erm-login-manager", "--root", str(self.root), "enable"], self.calls())

    def test_explicit_enable_uses_noninteractive_consent(self):
        self.install("enable")
        self.assertIn(["erm-login-manager", "--root", str(self.root), "enable", "--yes"], self.calls())

    def test_activation_failure_is_reported_after_successful_user_setup(self):
        env = dict(self.env, ERM_SETUP_TEST_DM_EXIT="69")
        result = self.call("install", str(self.release), "--root", str(self.root),
                           "--login-manager", "enable", env=env)
        self.assertEqual(result.returncode, 69, result.stdout)
        self.assertTrue((self.root / "usr/lib/systemd/user/erm-user.service").is_file())

    def test_configuration_is_preserved_and_new_template_staged(self):
        config = self.root / "etc/erm/greeter.config"
        config.parent.mkdir(parents=True)
        config.write_text("operator configuration\\n")
        self.install()
        self.assertEqual(config.read_text(), "operator configuration\\n")
        self.assertEqual(Path(str(config) + ".erm-new").read_bytes(),
                         (PACKAGE / "sysconfig/greeter.config").read_bytes())

    def test_matching_config_clears_stale_pending_template(self):
        self.install()
        config = self.root / "etc/erm/greeter.config.erm-new"
        config.write_text("old pending version")
        self.install()
        self.assertFalse(config.exists())

    def test_upgrade_retains_previous_release(self):
        self.install()
        marker = self.root / "opt/erm-user/previous-marker"
        marker.write_text("old")
        self.install()
        backups = list((self.root / "opt").glob("erm-user.previous.*"))
        self.assertEqual(len(backups), 1)
        self.assertEqual((backups[0] / "previous-marker").read_text(), "old")

    def test_incomplete_release_fails_before_system_mutations(self):
        (self.release / "bin/erm-session-ready").unlink()
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 66, result.stdout)
        self.assertEqual(self.calls(), [])
        self.assertFalse((self.root / "opt").exists())

    def test_missing_active_desktop_boot_is_rejected_before_copy(self):
        path = self.release / "releases/0.1.0/desktop_clean.boot"
        path.unlink()
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 66, result.stdout)
        self.assertIn(str(path), result.stdout)
        self.assertEqual(self.calls(), [])
        self.assertFalse((self.root / "opt").exists())

    def test_private_release_files_are_rejected_without_chmod(self):
        for relative, mode in (("releases/0.1.0/desktop_clean.boot", 0o600),
                               ("releases/0.1.0", 0o700)):
            with self.subTest(relative=relative):
                path = self.release / relative
                original = path.stat().st_mode & 0o777
                path.chmod(mode)
                try:
                    result = self.call("install", str(self.release), "--root", str(self.root))
                    self.assertEqual(result.returncode, 66, result.stdout)
                    self.assertIn(str(path), result.stdout)
                    self.assertEqual(path.stat().st_mode & 0o777, mode)
                    self.assertEqual(self.calls(), [])
                    self.assertFalse((self.root / "opt").exists())
                finally:
                    path.chmod(original)

    def test_external_release_symlink_is_rejected(self):
        (self.release / "outside").symlink_to(self.base)
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(self.calls(), [])

    def test_symlink_destination_is_rejected(self):
        elsewhere = self.base / "elsewhere"
        elsewhere.mkdir()
        (self.root / "etc").symlink_to(elsewhere)
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(list(elsewhere.iterdir()), [])

    def test_symlink_pending_config_is_rejected(self):
        target = self.base / "unrelated"
        target.write_text("unchanged")
        pending = self.root / "etc/erm/greeter.config.erm-new"
        pending.parent.mkdir(parents=True)
        pending.symlink_to(target)
        result = self.call("install", str(self.release), "--root", str(self.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(target.read_text(), "unchanged")

    def test_both_existing_installer_paths_delegate_to_shared_setup(self):
        for entry in ["share/erm-user/install.sh", "share/erm-desktop/install.sh"]:
            result = self.call("--root", str(self.root), "--login-manager", "keep",
                               entry=self.release / entry)
            self.assertEqual(result.returncode, 0, result.stdout)

    def test_package_post_install_uses_installed_release(self):
        self.install()
        self.log.unlink()
        entry = self.root / "opt/erm-user/bin/erm-setup"
        result = self.call("post-install", "--root", str(self.root), "--login-manager", "keep", entry=entry)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse(list((self.root / "opt").glob("erm-user.previous.*")))

    def post_install(self):
        return self.call("post-install", "--root", str(self.root),
                         "--login-manager", "keep",
                         entry=self.root / "opt/erm-user/bin/erm-setup")

    def test_package_upgrade_repairs_retained_directory_modes(self):
        self.install()
        self.log.unlink()
        installed = self.root / "opt/erm-user"
        old_directories = [installed, installed / "bin", installed / "releases/0.1.0",
                           installed / "erts-1.2.3/bin", installed / "lib/erm-0.1.0/ebin",
                           installed / "share/erm-desktop"]
        for path in old_directories:
            path.chmod(0o700)
        boot = installed / "releases/0.1.0/desktop_clean.boot"
        boot.chmod(0o600)
        private = self.root / "var/lib/erm/runtime"
        private.mkdir(parents=True, mode=0o700)
        secret = private / "credentials"
        secret.write_text("private runtime data\n")
        secret.chmod(0o600)
        # Model package extraction: files get the new package's modes while
        # already-existing directories keep their former installation modes.
        for source in self.release.rglob("*"):
            if source.is_file():
                shutil.copy2(source, installed / source.relative_to(self.release))
        for path in old_directories:
            self.assertEqual(path.stat().st_mode & 0o777, 0o700)
        self.assertEqual(boot.stat().st_mode & 0o777, 0o644)
        check = self.call("check-release", entry=installed / "bin/erm-desktop")
        self.assertEqual(check.returncode, 66, check.stdout)
        result = self.post_install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("Restored public permissions", result.stdout)
        for path in old_directories:
            self.assertEqual(path.stat().st_mode & 0o777, 0o755)
        self.assertEqual(private.stat().st_mode & 0o777, 0o700)
        self.assertEqual(secret.stat().st_mode & 0o777, 0o600)
        self.assertEqual(secret.read_text(), "private runtime data\n")
        self.assertIn(["systemctl", "--root", str(self.root), "--global", "enable",
                       "erm-user.service"], self.calls())
        # A package reinstall should be idempotent and never restart services.
        result = self.post_install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("Restored public permissions", result.stdout)
        self.assertFalse(any("restart" in call or "stop" in call or "--now" in call
                             for call in self.calls()))

    def test_post_install_leaves_unlisted_private_paths_unchanged(self):
        self.install()
        self.log.unlink()
        installed = self.root / "opt/erm-user"
        private = installed / "operator-runtime"
        private.mkdir(mode=0o700)
        secret = private / "credentials"
        secret.write_text("do not publish\n")
        secret.chmod(0o600)
        result = self.post_install()
        self.assertEqual(result.returncode, 66, result.stdout)
        self.assertIn(str(private), result.stdout)
        self.assertEqual(private.stat().st_mode & 0o777, 0o700)
        self.assertEqual(secret.stat().st_mode & 0o777, 0o600)
        self.assertEqual(secret.read_text(), "do not publish\n")
        self.assertEqual(self.calls(), [])

    def test_post_install_never_repairs_private_file_modes(self):
        self.install()
        self.log.unlink()
        boot = self.root / "opt/erm-user/releases/0.1.0/desktop_clean.boot"
        boot.chmod(0o600)
        result = self.post_install()
        self.assertEqual(result.returncode, 66, result.stdout)
        self.assertIn(str(boot), result.stdout)
        self.assertEqual(boot.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.calls(), [])

    def test_post_install_validates_full_manifest_before_chmod(self):
        self.install()
        self.log.unlink()
        installed = self.root / "opt/erm-user"
        manifest = installed / self.manifest.relative_to(self.release)
        original = manifest.read_text()
        version = installed / "releases/0.1.0"
        version.chmod(0o700)
        # Internal links are legal in releases but must never be chmod targets
        # or parent components of targets in a directory-repair manifest.
        (installed / "linked-releases").symlink_to("releases", target_is_directory=True)
        for invalid in ["../outside", "/outside", "releases//0.1.0", "releases/./0.1.0",
                        "absent-directory", "releases/start_erl.data", "linked-releases",
                        "linked-releases/0.1.0", "releases/0.1.0", ""]:
            with self.subTest(invalid=invalid):
                manifest.write_text(original + invalid + "\n")
                result = self.post_install()
                self.assertEqual(result.returncode, 73, result.stdout)
                self.assertIn("directory repair failed", result.stdout)
                self.assertEqual(version.stat().st_mode & 0o777, 0o700)
                self.assertEqual(self.calls(), [])
        manifest.write_text(original)

    def test_post_install_rejects_untrusted_or_missing_manifest(self):
        self.install()
        self.log.unlink()
        installed = self.root / "opt/erm-user"
        manifest = installed / self.manifest.relative_to(self.release)
        original = manifest.read_bytes()
        version = installed / "releases/0.1.0"
        version.chmod(0o700)
        for mode in (0o664, 0o666):
            with self.subTest(mode=mode):
                manifest.chmod(mode)
                result = self.post_install()
                self.assertEqual(result.returncode, 73, result.stdout)
                self.assertEqual(version.stat().st_mode & 0o777, 0o700)
                self.assertEqual(self.calls(), [])
        manifest.unlink()
        result = self.post_install()
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(version.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.calls(), [])
        alternate = installed / "manifest-copy"
        alternate.write_bytes(original)
        manifest.symlink_to("../../manifest-copy")
        result = self.post_install()
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertEqual(version.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.calls(), [])

    def test_post_install_rejects_writable_manifest_parent(self):
        self.install()
        self.log.unlink()
        installed = self.root / "opt/erm-user"
        version = installed / "releases/0.1.0"
        version.chmod(0o700)
        share = installed / "share/erm-desktop"
        share.chmod(0o775)
        result = self.post_install()
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertIn(str(share), result.stdout)
        self.assertEqual(share.stat().st_mode & 0o777, 0o775)
        self.assertEqual(version.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.calls(), [])

    def test_post_install_rejects_fifo_manifest_without_blocking(self):
        self.install()
        self.log.unlink()
        installed = self.root / "opt/erm-user"
        version = installed / "releases/0.1.0"
        version.chmod(0o700)
        manifest = installed / self.manifest.relative_to(self.release)
        manifest.unlink()
        os.mkfifo(manifest, 0o644)
        # No writer opens this FIFO. A blocking read would time out instead
        # of rejecting the nonregular manifest and leaving modes untouched.
        result = self.post_install()
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertIn("manifest must be an unshared regular file", result.stdout)
        self.assertEqual(version.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.calls(), [])

    def test_source_installers_accept_an_explicit_built_release(self):
        for entry in ["userspace/install.sh", "desktop/install.sh"]:
            result = self.call(str(self.release), "--root", str(self.root),
                               "--login-manager", "keep", entry=PACKAGE / entry)
            self.assertEqual(result.returncode, 0, result.stdout)

    def test_invalid_policy_is_rejected_before_copy(self):
        result = self.call("install", str(self.release), "--root", str(self.root),
                           "--login-manager", "yes-and-reboot")
        self.assertEqual(result.returncode, 64)
        self.assertFalse((self.root / "opt").exists())

    def test_live_manager_refresh_starts_only_existing_graphical_sessions(self):
        systemctl = self.commands / "systemctl"
        systemctl.write_text(RECORDER.replace('raise SystemExit(0)', '''
if "list-units" in sys.argv:
    print("user@1000.service loaded active running User Manager")
    print("user@1001.service loaded active running User Manager")
if "is-active" in sys.argv:
    raise SystemExit(0 if "--machine=1000@.host" in sys.argv else 3)
raise SystemExit(0)'''))
        identity = self.commands / "id"
        identity.write_text("#!/bin/sh\nprintf '0\\n'\n")
        identity.chmod(0o755)
        result = self.call("refresh-users")
        self.assertEqual(result.returncode, 0, result.stdout)
        calls = self.calls()
        self.assertIn(["systemctl", "--user", "--machine=1000@.host", "--no-block",
                       "start", "erm-user.service"], calls)
        self.assertNotIn(["systemctl", "--user", "--machine=1001@.host", "--no-block",
                          "start", "erm-user.service"], calls)
        self.assertFalse(any("restart" in c or "stop" in c or "--now" in c for c in calls))

if __name__ == "__main__":
    unittest.main(verbosity=2)
