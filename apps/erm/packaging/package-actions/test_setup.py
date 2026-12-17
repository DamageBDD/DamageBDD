"""Opt-in agent configuration checks. Never run the installer or a real agent."""
from pathlib import Path
import runpy
import tempfile
import unittest

setup = runpy.run_path(str(Path(__file__).with_name("setup")))


class AgentConfig(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.conf = self.home / "gpg-agent.conf"
        self.backup = self.home / "gpg-agent.conf.erm.bak"
        self.configure = setup["configure_agent"]

    def test_new_file(self):
        self.configure(self.home)
        self.assertEqual(self.conf.read_bytes(), setup["PROGRAM"])
        self.assertEqual(self.conf.stat().st_mode & 0o777, 0o600)
        self.assertFalse(self.backup.exists())

    def test_preserve_settings(self):
        original = b"# pinentry-program example\npinentry-program /old\n  pinentry-program=/other\ndefault-cache-ttl 45"
        self.conf.write_bytes(original)
        self.conf.chmod(0o600)
        self.configure(self.home)
        self.configure(self.home)
        self.assertEqual(self.conf.read_bytes(), b"# pinentry-program example\ndefault-cache-ttl 45\n" + setup["PROGRAM"])
        self.assertEqual(self.backup.read_bytes(), original)
        self.assertEqual(self.backup.stat().st_mode & 0o777, 0o600)

    def test_refuse_link_and_backup_conflict(self):
        self.backup.write_bytes(b"keep")
        self.conf.symlink_to(self.backup)
        with self.assertRaises(ValueError):
            self.configure(self.home)
        self.conf.unlink()
        self.conf.write_bytes(b"original")
        self.conf.chmod(0o600)
        with self.assertRaises(FileExistsError):
            self.configure(self.home)
        self.assertEqual(self.backup.read_bytes(), b"keep")
        self.assertEqual(self.conf.read_bytes(), b"original")


if __name__ == "__main__":
    unittest.main()
