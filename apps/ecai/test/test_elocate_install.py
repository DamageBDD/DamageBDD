"""Exercise user installation in temporary homes. Do not use the operator's index."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

APP = Path(__file__).resolve().parents[1]
INSTALL = APP / "scripts/install_elocate.py"


class InstallTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="elocate install ")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.env = dict(os.environ, HOME=str(self.home), ECAI_LOCATE_HOME=str(self.home / "db"))
        self.bin = self.home / ".local/bin/elocate"

    def install(self, success=True):
        p = subprocess.run([sys.executable, str(INSTALL)], cwd=self.home, env=self.env,
                           timeout=10, capture_output=True)
        self.assertEqual(success, p.returncode == 0, p.stderr)

    def test_install_and_upgrade_without_downloads(self):
        self.install()
        self.assertFalse((self.home / "db").exists())
        self.assertTrue(os.access(self.bin, os.X_OK))
        with zipfile.ZipFile(self.bin) as z:
            self.assertEqual({"__main__.py", "elocate_watch.py"}, set(z.namelist()))
            self.assertIsNone(z.testzip())
        source = self.home / "project"
        source.mkdir()
        path = source / "demo.erl"
        path.write_text("hello")
        subprocess.run([self.bin, "--index", source, "--hash"], check=True,
                       env=self.env, capture_output=True)
        self.install()
        result = subprocess.check_output([self.bin, "--json", "demo.erl"], env=self.env)
        self.assertEqual(str(path), json.loads(result)["results"][0]["path"])

    def test_preserves_unmanaged_files_and_links(self):
        self.bin.parent.mkdir(parents=True)
        self.bin.write_text("other")
        self.install(False)
        self.assertEqual("other", self.bin.read_text())
        self.bin.unlink()
        self.bin.symlink_to(self.home / "missing")
        self.install(False)
        self.assertTrue(self.bin.is_symlink())
        self.assertFalse((self.home / "missing").exists())


if __name__ == "__main__":
    unittest.main()
