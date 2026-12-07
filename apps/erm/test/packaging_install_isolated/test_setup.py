#!/usr/bin/env python3
"""Exercise actual setup against offline roots; no host services are changed."""
import json
import os
from pathlib import Path
import shutil
import subprocess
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
        for name in ["erm-user", "erm-desktop", "erm-tty-owner", "erm-session", "erm-session-ready",
                     "erm-login-manager"]:
            p = self.release / "bin" / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(RECORDER)
            p.chmod(0o755)
        self.setup = self.release / "bin/erm-setup"
        shutil.copy2(PACKAGE / "desktop/erm-setup", self.setup)
        files = {
            "releases/start_erl.data": "1.2.3 0.1.0",
            "share/erm-user/systemd/user/erm-user.service": "[Unit]\\nDescription=Fixture\\n",
            "share/erm-user/erm-autostart.desktop": "[Desktop Entry]\\nName=ERM\\n",
            "share/erm-user/erm-herbstluftwm.desktop": "[Desktop Entry]\\nName=ERM (herbstluftwm)\\n",
        }
        for name, contents in files.items():
            p = self.release / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(contents)
        mappings = {
            "greetd.toml": PACKAGE / "greetd/config.toml",
            "greeter.config": PACKAGE / "sysconfig/greeter.config",
            "session-host.config": PACKAGE / "sysconfig/session-host.config",
        }
        for name in ["greetd-erm.conf", "erm-session.target", "erm-greeter.sysusers",
                     "erm-greeter.tmpfiles", "erm_greeter", "erm_session", "install.sh"]:
            mappings[name] = PACKAGE / "desktop" / name
        for name, source in mappings.items():
            p = self.release / "share/erm-desktop" / name
            p.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, p)
        shutil.copy2(PACKAGE / "userspace/install.sh", self.release / "share/erm-user/install.sh")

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
                     "usr/lib/systemd/user/erm-session.target", "etc/xdg/autostart/erm-autostart.desktop",
                     "usr/share/xsessions/erm-herbstluftwm.desktop", "etc/erm/greeter.config",
                     "etc/greetd/erm.toml", "usr/lib/sysusers.d/erm-greeter.conf"]:
            self.assertTrue((self.root / name).is_file(), name)
        self.assertIn(["systemctl", "--root", str(self.root), "--global", "enable",
                       "erm-user.service"], self.calls())
        self.assertFalse((self.root / "etc/systemd/system/greetd.service.d/erm.conf").exists())
        self.assertTrue(all(c[0] == "systemctl" for c in self.calls()), self.calls())
        self.assertNotIn("default.target", json.dumps(self.calls()))
        self.assertNotIn("--now", json.dumps(self.calls()))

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
