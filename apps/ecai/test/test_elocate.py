"""Integration tests for the same executable used by ERM. No network or services."""
import hashlib
import json
import os
from pathlib import Path
import select
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

CLI = Path(__file__).resolve().parents[1] / "priv" / "locate" / "elocate"


class LocateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "Local tree"
        self.root.mkdir()
        self.state = self.base / "state"
        self.env = dict(os.environ, ECAI_LOCATE_HOME=str(self.state))
        self.command = [sys.executable, "-I", "-B", str(CLI)]

    def invoke(self, *args, fail=False):
        result = subprocess.run([*self.command, "--json", *args], capture_output=True,
                                env=self.env, timeout=10)
        self.assertEqual(2 if fail else 0, result.returncode, result)
        data = json.loads(result.stdout)
        self.assertEqual(fail, "error" in data, data)
        return data

    def hits(self, *args):
        return [Path(hit["path"]) for hit in self.invoke(*args)["results"]]

    def test_literal_search_and_path_output(self):
        names = ['ßa File"', "にほんご", "aaa\nnext", "--forget", "𝄞.txt", 'ab"c[]%_', "qq"]
        for name in names:
            (self.root / name).touch()
        state = self.invoke("--index", self.root)
        self.assertEqual(len(names), state["count"])
        self.assertEqual(0, state["hashed"])
        self.assertEqual([self.root / names[0]], self.hits("-i", "SSA FILE"))
        self.assertFalse(self.hits("SSA FILE"))
        for name in names:
            self.assertEqual([self.root / name], self.hits("--", name))
        self.assertEqual([], self.hits('" OR *'))
        output = subprocess.check_output(self.command + ["-0", "aaa"], env=self.env)
        self.assertEqual(os.fsencode(self.root / names[2]) + b"\0", output)
        self.assertTrue(self.invoke("-l", "1", "Local tree")["truncated"])

    def test_digests_rename_history_and_flag_change(self):
        original = self.root / "payload"
        original.write_bytes(b"abc\n")
        self.invoke("--index", self.root)
        self.assertFalse(self.hits("--same-as", original))
        self.assertEqual(1, self.invoke("--index", self.root, "--hash")["hashed"])
        digest = hashlib.sha256(b"abc\n").hexdigest()
        self.assertEqual(0, self.invoke("--update")["scans"][0]["rehashed"])
        self.assertEqual(1, self.invoke("--index", self.root)["hashed"])
        copy = self.root / "renamed"
        original.rename(copy)
        original.write_bytes(b"xyz\n")
        self.assertFalse(self.hits("--sha256", digest))
        scan = self.invoke("--update")
        self.assertEqual(2, scan["scans"][0]["rehashed"])
        self.assertEqual([copy], self.hits("--sha256", digest.upper()))
        self.assertEqual(["changed", "hashed", "added"],
                         [r["event"] for r in self.invoke("--history", "payload")["results"]])
        self.assertEqual(0, self.invoke("--index", self.root, "--no-hash")["hashed"])
        self.assertFalse(self.hits("--sha256", digest))
        self.assertFalse(self.invoke("--update")["roots"][0]["hash"])
        self.invoke("--forget", self.root)
        self.assertFalse(self.hits("--history", "payload"))
        self.assertFalse(self.hits("renamed"))
        self.assertTrue(original.is_file())

    def test_reconciles_removed_paths_and_reused_rowids(self):
        old = self.root / "gone"
        old.write_text("hello")
        self.invoke("--index", self.root, "--hash")
        old.unlink()
        self.assertEqual(1, self.invoke("--update")["scans"][0]["removed"])
        self.assertEqual("removed", self.invoke("--history", "gone")["results"][0]["event"])
        new = self.root / "created"
        new.touch()
        self.invoke("--update")
        self.assertEqual([], self.hits("gone"))
        self.assertEqual([new], self.hits("created"))

    def test_distinct_verified_duplicates(self):
        a, b, c = [self.root / name for name in ("a", "b", "c")]
        a.write_bytes(b"a" * 1024)
        b.hardlink_to(a)
        c.write_bytes(a.read_bytes())
        for n in ("empty1", "empty2"):
            (self.root / n).touch()
        self.invoke("--index", self.root, "--hash")
        self.assertEqual([a, c], self.hits("--duplicates", "--min-size", "1KiB"))
        self.assertEqual([a, c], self.hits("--duplicates"))
        self.assertEqual(4, len(self.hits("--duplicates", "--min-size", "0")))
        self.assertEqual(2, len(self.hits("--duplicates", "--min-size", "0", "-l", "3")))
        self.assertFalse(self.hits("--duplicates", "--min-size", "1GB"))
        c.write_bytes(b"b" * 1024)
        self.assertFalse(self.hits("--duplicates"))
        self.assertEqual([a, b], self.hits("--same-as", a))

    def test_private_state_skips_and_permissions(self):
        state = self.root / "db"
        self.env["ECAI_LOCATE_HOME"] = str(state)
        (self.root / ".git").mkdir()
        (self.root / ".git" / "details").touch()
        (self.root / "real").touch()
        os.mkfifo(self.root / "fifo")
        (self.root / "symlink").symlink_to(self.root / "real")
        self.assertEqual(1, self.invoke("--index", "/" + str(self.root), "--hash")["count"])
        self.assertEqual(0o700, state.stat().st_mode & 0o777)
        self.assertEqual(0o600, (state / "index.sqlite3").stat().st_mode & 0o777)
        self.invoke("--identity", self.root / "symlink", fail=True)
        self.invoke("--identity", self.root / "fifo", fail=True)
        self.invoke("--index", state, fail=True)
        state.chmod(0o755)
        self.invoke("--status", fail=True)

    def test_offline_and_replacement_directory(self):
        original = self.root / "receipt"
        original.write_bytes(b"x")
        self.invoke("--index", self.root, "--hash")
        saved = self.base / "saved"
        self.root.rename(saved)
        self.root.mkdir()
        original.write_bytes(b"x")
        self.assertFalse(self.invoke("--update")["roots"][0]["online"])
        self.invoke("--index", self.root, fail=True)
        self.assertFalse(self.hits("receipt"))
        self.assertFalse(self.hits("--same-as", original))
        hit = self.invoke("--include-offline", "receipt")["results"][0]
        self.assertTrue(hit["offline"])
        self.assertFalse(hit["verified"])

    def test_symlink_substitution_and_overlapping_roots(self):
        parent = self.root / "source"
        parent.mkdir()
        payload = parent / "receipt"
        payload.write_bytes(b"abc")
        self.invoke("--index", self.root, "--hash")
        self.invoke("--index", parent, fail=True)
        moved = self.base / "outside"
        parent.rename(moved)
        parent.symlink_to(moved, target_is_directory=True)
        self.assertFalse(self.hits("receipt"))
        self.assertFalse(self.hits("--same-as", moved / "receipt"))
        self.invoke("--identity", payload, fail=True)
        self.assertEqual(0, self.invoke("--update")["count"])

    def test_nif_vector_and_damage_feature_lookup(self):
        source = self.root / "case-123.feature"
        source.write_bytes(b"abc\n")
        identity = self.invoke("--identity", source)
        self.assertEqual("72f32671ec429453ca7347333d1071fe5dad908d12548d068b86499e0141f151",
                         identity["x_le"])
        self.assertEqual("409293e7deca0e7d10b2beb6cbb440a96a0f05df7f48cb67d718e3b3dcee203e",
                         identity["y_le"])
        self.assertFalse(self.state.exists())
        self.invoke("--index", self.root, "--hash")
        renamed = self.root / "archive.feature"
        source.rename(renamed)
        self.invoke("--update")
        self.assertEqual([renamed], self.hits("--run", "case-123"))
        self.invoke("--run", "123", fail=True)
        source.write_bytes(b"later")
        self.invoke("--update")
        self.assertIn("Ambiguous", self.invoke("--run", "case-123", fail=True)["error"])

    def test_rollback_and_reader_isolation(self):
        original = self.root / "before"
        original.touch()
        self.invoke("--index", self.root)
        db = sqlite3.connect(self.state / "index.sqlite3")
        try:
            db.execute("BEGIN IMMEDIATE")
            db.execute("DELETE FROM entries")
            self.assertEqual([original], self.hits("before"))
            db.rollback()
            db.execute("""CREATE TRIGGER reject_insert BEFORE INSERT ON entries
                          BEGIN SELECT RAISE(ABORT,'test error'); END""")
            db.commit()
            (self.root / "after").touch()
            self.invoke("--update", fail=True)
            self.assertEqual([original], self.hits("before"))
            self.assertFalse(self.hits("--history", "after"))
        finally:
            db.close()

    def test_validation(self):
        for argv in [("--sha256", "ff"), ("--run", "../private"),
                     ("--limit", "-1", "abc"), ("--index", ""), ("--hash", "text"),
                     ("--status", "oops"), ("--duplicates", "--limit", "1"),
                     ("--watch", "--interval", "0"), ("--include-offline", "-0", "a")]:
            self.invoke(*argv, fail=True)

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux watcher")
    def test_watch_command_via_symlink(self):
        self.invoke("--index", self.root)
        link = self.base / "cli"
        link.symlink_to(CLI)
        proc = subprocess.Popen([sys.executable, "-I", "-B", str(link), "--watch", "--interval", "2"],
                                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            self.assertTrue(select.select([proc.stdout], [], [], 5)[0])
            self.assertEqual(str(self.root), json.loads(proc.stdout.readline())["path"])
            (self.root / "new-file").touch()
            deadline = time.monotonic() + 6
            while time.monotonic() < deadline and not self.hits("new-file"):
                time.sleep(0.1)
            self.assertEqual([self.root / "new-file"], self.hits("new-file"))
        finally:
            proc.terminate()
            _, err = proc.communicate(timeout=5)
            self.assertEqual(0, proc.returncode, err)


if __name__ == "__main__":
    unittest.main()
