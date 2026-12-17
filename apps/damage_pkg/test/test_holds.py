"""Filesystem and validation tests. The helper only sees private fixtures."""
import fcntl
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

PROGRAM = Path(__file__).resolve().parents[1] / 'priv/erm-pkg-hold'


class Holds(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        loader = SourceFileLoader("erm_hold", str(PROGRAM))
        self.h = h = module_from_spec(spec_from_loader(loader.name, loader))
        exec(compile(PROGRAM.read_bytes(), str(PROGRAM), "exec"), h.__dict__)
        h.CONF = root / "pacman.conf"
        h.BACKUP = root / "pacman.conf.erm.bak"
        h.DB_LOCK = root / "db.lck"
        h.HOLDS = root / "pacman.d/erm-holds.conf"
        h.HOLDS.parent.mkdir()
        self.original = b"# title\n[options] # user comment\nIgnorePkg = manual\n[core]\n"
        h.CONF.write_bytes(self.original)
        h.CONF.chmod(0o600)
        h.command = self.fake

    def fake(self, program, *args):
        h = self.h
        if program == "/usr/bin/pacman":
            self.assertEqual(args[:2], ("-Qq", "--"))
            return [args[2].encode()] if args[2] != "absent" else []
        self.assertEqual(program, "/usr/bin/pacman-conf")
        self.assertEqual(args[:2], ("--config", str(h.CONF)))
        rows = [b"RootDir = /", b"DBPath = /var/lib/pacman/", b"IgnorePkg = manual"]
        if str(h.HOLDS) in h.CONF.read_text():
            rows += h.HOLDS.read_bytes().splitlines()[1:]
        return rows

    def test_backup_and_idempotent_enable(self):
        h = self.h
        h.run(["enable"])
        self.assertEqual(h.BACKUP.read_bytes(), self.original)
        self.assertEqual(h.BACKUP.stat().st_mode & 0o777, 0o600)
        self.assertEqual(h.HOLDS.read_bytes(), h.HEADER)
        installed = self.original.replace(b"IgnorePkg", f"Include = {h.HOLDS}\nIgnorePkg".encode())
        self.assertEqual(h.CONF.read_bytes(), installed)
        h.run(["enable"])
        self.assertEqual(h.CONF.read_bytes(), installed)
        self.assertEqual(h.BACKUP.read_bytes(), self.original)

    def test_literal_sorted_and_orphan(self):
        h = self.h
        h.run(["enable"])
        for n in ["zlib", "c++", "zlib"]:
            h.run(["hold", n])
        self.assertEqual(h.HOLDS.read_bytes(), h.HEADER + b"IgnorePkg = c++\nIgnorePkg = zlib\n")
        with self.assertRaises(ValueError):
            h.run(["hold", "absent"])
        with self.assertRaises(ValueError):
            h.run(["unhold", "manual"])
        h.HOLDS.write_bytes(h.HEADER + b"IgnorePkg = absent\n")
        h.run(["unhold", "absent"])
        self.assertEqual(h.HOLDS.read_bytes(), h.HEADER)
        self.assertIn(b"IgnorePkg = manual", h.CONF.read_bytes())

    def test_reject_arguments_and_concurrent_writers(self):
        h = self.h
        for args in [[], ["enable", "x"], ["remove", "foo"], ["hold"],
                     *[["hold", x] for x in ("-", "--help", "x*", "x\n", "/", "", "x ",'a'*256)]]:
            with self.assertRaises(ValueError):
                h.run(args)
        with self.assertRaises(ValueError):
            h.run(["hold", "foo"])
        h.DB_LOCK.touch()
        with self.assertRaises(ValueError):
            h.run(["enable"])
        h.DB_LOCK.unlink()
        fd = os.open(h.HOLDS.parent, os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            with self.assertRaises(BlockingIOError):
                h.run(["enable"])
        finally:
            os.close(fd)
        self.assertEqual(h.CONF.read_bytes(), self.original)

    def test_malformed_unsafe_and_symlink(self):
        h = self.h
        for conf in [b"[core]\n", self.original + b"[options]\n",
                     self.original + f"Include = {h.HOLDS}\n".encode()]:
            h.CONF.write_bytes(conf)
            with self.assertRaises(ValueError):
                h.run(["enable"])
        h.CONF.write_bytes(self.original)
        h.HOLDS.symlink_to(h.CONF)
        with self.assertRaises(ValueError):
            h.run(["enable"])
        h.HOLDS.unlink()
        h.HOLDS.write_bytes(b"IgnorePkg = *\n")
        with self.assertRaises(ValueError):
            h.run(["enable"])
        h.HOLDS.write_bytes(h.HEADER)
        h.HOLDS.chmod(0o666)
        with self.assertRaises(ValueError):
            h.run(["enable"])
        self.assertEqual(h.CONF.read_bytes(), self.original)

    def test_failed_validation_restores_previous_state(self):
        h = self.h
        with patch.object(h, 'effective', side_effect=[h.Counter(), ValueError("validation failed")]):
            with self.assertRaises(ValueError):
                h.run(["enable"])
        self.assertEqual(h.CONF.read_bytes(), self.original)
        self.assertFalse(h.HOLDS.exists())
        h.run(["enable"])
        with patch.object(h, 'effective', return_value=h.Counter()):
            with self.assertRaises(ValueError):
                h.run(["hold", "bash"])
        self.assertEqual(h.HOLDS.read_bytes(), h.HEADER)

    @unittest.skipUnless(shutil.which("pacman-conf"), "pacman-conf unavailable")
    def test_pacman_conf(self):
        h = self.h
        def command(program, *args):
            if program == "/usr/bin/pacman":
                return self.fake(program, *args)
            self.assertEqual(args[:2], ("--config", str(h.CONF)))
            return subprocess.check_output([shutil.which("pacman-conf"), *args]).splitlines()
        h.command = command
        h.CONF.write_bytes(b"[options]\n")
        h.run(["enable"])
        h.run(["hold", "curl"])
        self.assertEqual(h.effective(), h.Counter(["curl"]))
        h.run(["unhold", "curl"])
        self.assertEqual(h.effective(), h.Counter())


if __name__ == "__main__":
    unittest.main()
