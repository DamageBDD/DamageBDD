"""Real inotify events in temporary trees plus deterministic fallback checks."""

import contextlib
import datetime
import json
import select
import subprocess
import errno
import io
import multiprocessing
import os
from pathlib import Path
import signal
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv" / "locate"))
import elocate_watch as watcher
sys.path.pop(0)


def _child(pipe, roots, state):
    watcher.watch(lambda: roots, pipe.send, interval=60, exclude=(state,))


class LocateWatcherTests(unittest.TestCase):
    def test_invalid_intervals(self):
        for value in (-1, 0, float("inf"), float("nan")):
            with self.assertRaises(ValueError):
                watcher.watch(list, None, value)

    def test_queue_overflow_requests_rebuild(self):
        overflow = watcher._EVENT.pack(-1, 0x4000, 0, 0)
        write = watcher._EVENT.pack(1, 8, 0, 4) + b"abc\0"
        self.assertEqual((True, False), watcher._events(write))
        self.assertEqual((True, True), watcher._events(write + overflow))

    def test_exhaustion_polls_and_rereads_roots(self):
        seen = []
        roots = iter([["/a"], ["/a", "/b"], ["/b"]])
        failure = OSError(errno.ENOSPC, "watch limit")
        with patch.object(watcher, "_listen", side_effect=failure):
            with contextlib.redirect_stderr(io.StringIO()) as stderr:
                with self.assertRaises(StopIteration):
                    watcher.watch(lambda: next(roots), seen.append, interval=0.01)
        self.assertEqual(["/a", "/a", "/b", "/b"], seen)
        self.assertEqual(2, stderr.getvalue().count("polling"))

    @unittest.skipUnless(sys.platform.startswith("linux"), "requires Linux")
    def test_symlink_parent_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            (base / "real" / "child").mkdir(parents=True)
            (base / "link").symlink_to(base / "real")
            with self.assertRaises(OSError):
                os.close(watcher._open_root(str(base / "link" / "child")))

    @unittest.skipUnless(sys.platform.startswith("linux"), "requires Linux")
    def test_real_changes_exclusions_debounce_and_shutdown(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            first, second, outside = base / "a", base / "b", base / "outside"
            state = first / "db"
            for directory in (first, second, outside, first / ".git", state):
                directory.mkdir()
            (first / "link").symlink_to(outside)
            try:
                os.close(watcher._listen(str(first), {str(state)}))
            except OSError as exc:
                self.skipTest(f"inotify unavailable: {exc}")

            ctx = multiprocessing.get_context("spawn")
            read, write = ctx.Pipe(duplex=False)
            roots = [str(first), str(second)]
            child = ctx.Process(target=_child, args=(write, roots, state))
            child.start()
            write.close()

            def expect(root):
                self.assertTrue(read.poll(5), f"timeout waiting for {root}")
                self.assertEqual(str(root), read.recv())

            try:
                expect(first)
                expect(second)
                for directory in (outside, state, first / ".git"):
                    (directory / "ignored").touch()
                self.assertFalse(read.poll(0.45))
                new = first / "nested"
                new.mkdir()
                expect(first)
                for i in range(15):
                    (new / str(i)).write_bytes(b"hello")
                expect(first)
                self.assertFalse(read.poll(0.45))
                new.rename(outside / "moved")
                expect(first)
                (outside / "moved" / "0").unlink()
                (second / "file").touch()
                expect(second)
                self.assertFalse(read.poll(0.45))
                os.kill(child.pid, signal.SIGTERM)
                child.join(5)
                self.assertEqual(0, child.exitcode)
            finally:
                read.close()
                if child.is_alive():
                    child.kill()
                child.join()
                child.close()


class ManagedWatcherTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.root = self.base / "private path"
        self.root.mkdir()
        self.env = dict(os.environ, ECAI_LOCATE_HOME=str(self.base / "db"))
        self.cli = [sys.executable, "-I", "-B", str(Path(watcher.__file__).with_name("elocate"))]

    def run_cli(self, *args):
        return subprocess.run([*self.cli, *args], capture_output=True, env=self.env, timeout=5)

    def start(self, *args):
        p = subprocess.Popen([*self.cli, "--watch", "--managed", *args],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             env=self.env, bufsize=0)
        self.addCleanup(self.cleanup, p)
        self.assertEqual({"event": "ready"}, self.record(p))
        return p

    @staticmethod
    def cleanup(p):
        if p.poll() is None:
            p.kill()
        p.wait(timeout=3)
        for pipe in (p.stdin, p.stdout, p.stderr):
            pipe.close()

    def record(self, p):
        self.assertTrue(select.select([p.stdout], [], [], 6)[0], "timeout waiting for control record")
        line = p.stdout.readline()
        self.assertNotIn(os.fsencode(self.root), line)
        return json.loads(line)

    def scan(self, p, reason, count=1):
        self.assertEqual({"event": "scan", "reason": reason, "errors": 0, "count": count},
                         self.record(p))

    def test_validation(self):
        for args in [("--managed", "--status"), ("--rescan-at", "12:00", "--update"),
                     ("--watch", "--rescan-at", "24:00"), ("--watch", "--rescan-at", "3:08"),
                     ("--watch", "--rescan-at", "03:60")]:
            self.assertEqual(2, self.run_cli(*args).returncode)

    def test_exclusive_owner_reload_stop_and_eof(self):
        p = self.start("--interval", "60", "--rescan-at", "04:00")
        self.scan(p, "startup", 0)
        for args in [("--watch",), ("--watch", "--managed")]:
            other = self.run_cli(*args)
            self.assertEqual(75, other.returncode)
            self.assertEqual(b"", other.stdout)
        p.stdin.write(b"reload\n")
        self.scan(p, "reload", 0)
        p.stdin.write(b"stop\n")
        self.assertEqual(0, p.wait(timeout=3))
        second = self.start()
        self.scan(second, "startup", 0)
        second.stdin.close()
        self.assertEqual(0, second.wait(timeout=3))

    def test_automatic_attachment_forget_and_no_private_output(self):
        p = self.start("--interval", "600")
        self.scan(p, "startup", 0)
        self.assertEqual(0, self.run_cli("--index", self.root, "--hash").returncode)
        self.scan(p, "roots")
        (self.root / "new.erl").write_text("hello")
        if sys.platform.startswith("linux"):
            # An unavailable inotify service can fall back to a control rescan.
            if select.select([p.stdout], [], [], 1)[0]:
                self.scan(p, "event")
        p.stdin.write(b"reload\n")
        self.scan(p, "reload")
        self.assertIn(b"new.erl", self.run_cli("--json", "new.erl").stdout)
        self.assertEqual(0, self.run_cli("--forget", self.root).returncode)
        self.scan(p, "roots", 0)
        p.stdin.close()
        self.assertEqual(0, p.wait(timeout=3))
        self.assertEqual(b"", p.stderr.read())

    def test_periodic_scan_and_sigterm(self):
        self.assertEqual(0, self.run_cli("--index", self.root).returncode)
        p = self.start("--interval", "1")
        self.scan(p, "startup")
        self.scan(p, "interval")
        p.terminate()
        self.assertEqual(0, p.wait(timeout=3))

    def test_parent_eof_aborts_active_scan(self):
        # Hold the main thread inside a simulated long scan to exercise the
        # control path independently of disk speed and the selector timeout.
        source = """
import sys, time
sys.path.insert(0, sys.argv[1])
from elocate_watch import watch
def refresh(root):
    print('entered', flush=True)
    time.sleep(90)
watch(lambda: [sys.argv[2]], refresh, interval=90, managed=True)
"""
        p = subprocess.Popen([sys.executable, "-I", "-B", "-c", source,
                              str(Path(watcher.__file__).parent), str(self.root)],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             env=self.env, bufsize=0)
        self.addCleanup(self.cleanup, p)
        self.assertEqual({"event": "ready"}, self.record(p))
        self.assertTrue(select.select([p.stdout], [], [], 3)[0])
        self.assertEqual(b"entered\n", p.stdout.readline())
        p.stdin.close()
        self.assertEqual(0, p.wait(timeout=3))

    def test_daily_once_per_local_date_and_dst(self):
        daily = datetime.time(2, 30)
        day = datetime.date(2026, 10, 4)
        self.assertFalse(watcher._daily_due(daily, None, datetime.datetime(2026, 10, 4, 2, 29)))
        self.assertTrue(watcher._daily_due(daily, None, datetime.datetime(2026, 10, 4, 3, 0)))
        self.assertFalse(watcher._daily_due(daily, day, datetime.datetime(2026, 10, 4, 2, 30, fold=1)))
        self.assertTrue(watcher._daily_due(daily, day, datetime.datetime(2026, 10, 5, 2, 30)))
        self.assertFalse(watcher._daily_due(None, day, datetime.datetime(2026, 10, 5, 4)))

    def test_daily_runs_without_a_filesystem_event(self):
        stamps = iter([datetime.datetime(2026, 4, 1, 1, minute) for minute in (29, 30, 31)])
        seen = []
        with patch.object(watcher.datetime, "datetime") as clock, \
             patch.object(watcher, "_listen", side_effect=OSError("poll only")), \
             patch.object(watcher, "_wait", return_value=(set(), set(), False)), \
             contextlib.redirect_stderr(io.StringIO()):
            clock.now.side_effect = stamps
            with self.assertRaises(StopIteration):
                watcher.watch(lambda: ["root"], seen.append, daily=datetime.time(1, 30))
        self.assertEqual(["root", "root"], seen)


if __name__ == "__main__":
    unittest.main()
