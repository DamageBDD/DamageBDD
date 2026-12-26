#!/usr/bin/env python3
"""Exercise the unified Robotics menu entry and policy in offline roots."""
from pathlib import Path
import shutil
import sys
import unittest
import xml.etree.ElementTree as ET

APP = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(APP / "test/packaging_install_isolated"))
import test_setup


class ApitorPackagingTests(unittest.TestCase):
    def setUp(self):
        self.package = test_setup.SetupTests()
        self.package.setUp()
        self.addCleanup(self.package.tearDown)
        name = "org.damagebdd.erm.apitor.policy"
        self.source = self.package.release / "share/erm-desktop" / name
        self.action = self.package.root / "usr/share/polkit-1/actions" / name
        self.entry = self.package.root / "usr/share/applications/erm-robotics.desktop"
        self.staged = self.source.with_name(self.entry.name)

    def test_one_active_session_admin_challenge_per_trial(self):
        actions = ET.parse(self.source).findall("action")
        self.assertEqual([a.get("id") for a in actions], ["org.damagebdd.erm.apitor.run"])
        self.assertEqual({n.tag: n.text for n in actions[0].find("defaults")},
                         {"allow_any": "no", "allow_inactive": "no", "allow_active": "auth_admin"})
        message = actions[0].findtext("message")
        for text in ["one previously simulated Apitor Robot J trial", "Adult supervision", "power switch"]:
            self.assertIn(text, message)

    def test_install_upgrade_and_final_removal(self):
        self.package.install()
        target = self.package.root / "opt/erm-user/share/erm-desktop" / self.entry.name
        self.assertTrue(self.entry.is_symlink())
        self.assertFalse(self.entry.readlink().is_absolute())
        self.assertEqual(self.entry.resolve(strict=True), target)
        self.assertEqual(self.entry.read_bytes(), self.staged.read_bytes())
        self.assertIn("Name=ECAI Robotics Lab", self.entry.read_text().splitlines())
        self.assertFalse(self.action.is_symlink())
        self.assertEqual(self.action.read_bytes(), self.source.read_bytes())
        self.assertEqual(self.action.stat().st_mode & 0o7777, 0o644)
        self.action.unlink()
        self.entry.unlink()
        result = self.package.post_install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.package.cleanup_cli().returncode, 0)
        self.assertEqual(self.action.read_bytes(), self.source.read_bytes())
        self.assertEqual(self.entry.resolve(strict=True), target)
        shutil.rmtree(self.package.root / "opt/erm-user")
        self.assertEqual(self.package.cleanup_cli().returncode, 0)
        self.assertFalse(self.action.exists())
        self.assertFalse(self.entry.is_symlink())

    def test_missing_robotics_menu_stops_before_copy(self):
        self.staged.unlink()
        result = self.package.call("install", "--root", str(self.package.root))
        self.assertEqual(result.returncode, 66, result.stdout)
        self.assertIn(self.entry.name, result.stdout)
        self.assertFalse((self.package.root / "opt").exists())
        self.assertFalse(self.action.exists())

    def test_keep_unmanaged_robotics_menu_on_install_and_cleanup(self):
        self.entry.parent.mkdir(parents=True)
        self.entry.write_text("custom launcher")
        for linked in [False, True]:
            if linked:
                self.entry.unlink()
                self.entry.symlink_to(self.staged)
            result = self.package.call("install", "--root", str(self.package.root))
            self.assertEqual(result.returncode, 73, result.stdout)
            self.assertFalse((self.package.root / "opt").exists())
            self.assertEqual(self.package.cleanup_cli().returncode, 0)
            if linked:
                self.assertEqual(self.entry.readlink(), self.staged)
            else:
                self.assertEqual(self.entry.read_text(), "custom launcher")

    def test_missing_policy_or_helper_stops_before_copy(self):
        for asset, code in [(self.source, 73), (self.package.apitor, 66)]:
            with self.subTest(asset=asset):
                backup = asset.with_suffix(".orig")
                asset.rename(backup)
                result = self.package.call("install", "--root", str(self.package.root))
                self.assertEqual(result.returncode, code, result.stdout)
                self.assertFalse((self.package.root / "opt").exists())
                self.assertFalse(self.entry.is_symlink())
                self.assertEqual(self.package.calls(), [])
                backup.rename(asset)

    def test_package_upgrade_rejects_unusable_helper_before_publication(self):
        self.package.install()
        self.entry.unlink()
        self.action.unlink()
        self.package.log.unlink()
        port = self.package.root / "opt/erm-user" / self.package.apitor.relative_to(self.package.release)
        port.chmod(0o644)
        for linked in [False, True]:
            if linked:
                port.unlink()
                port.symlink_to("replacement")
                replacement = port.with_name("replacement")
                replacement.write_text("not the port")
                replacement.chmod(0o755)
            result = self.package.post_install()
            self.assertEqual(result.returncode, 66, result.stdout)
            self.assertFalse(self.action.exists())
            self.assertFalse(self.entry.is_symlink())
            self.assertEqual(self.package.calls(), [])

    def test_refuse_foreign_or_linked_policy_before_install(self):
        self.action.parent.mkdir(parents=True)
        self.action.write_text("local policy")
        for linked in [False, True]:
            if linked:
                self.action.unlink()
                self.action.symlink_to(self.source)
            result = self.package.call("install", "--root", str(self.package.root))
            self.assertEqual(result.returncode, 73, result.stdout)
            self.assertFalse((self.package.root / "opt").exists())
            self.assertEqual(self.package.cleanup_cli().returncode, 0)
            self.assertTrue(self.action.exists())

    def test_refuse_modified_payload(self):
        self.source.write_text(self.source.read_text().replace("auth_admin", "yes"))
        result = self.package.call("install", "--root", str(self.package.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertFalse(self.action.exists())

    def test_refuse_writable_policy_directory(self):
        self.action.parent.mkdir(parents=True)
        self.action.parent.chmod(0o777)
        result = self.package.call("install", "--root", str(self.package.root))
        self.assertEqual(result.returncode, 73, result.stdout)
        self.assertFalse(self.action.exists())


if __name__ == "__main__":
    unittest.main()
