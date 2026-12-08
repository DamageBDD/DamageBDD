"""Exercise the owner helper with mocked Unix-socket readiness.

Filesystem ownership, symlink checks, inode checks and flock are real. The
native-lock regression also starts a real child process; other lifecycle tests
mock the process boundary. No production probe bypass exists; AF_UNIX
availability is tested separately.
"""
import errno
import fcntl
import importlib.machinery
import importlib.util
import os
from pathlib import Path
import signal
import stat
import sys
import tempfile
import textwrap
import time
import unittest
from unittest import mock


HELPER = Path(__file__).resolve().parents[2] / "priv/bin/erm_tmux_server"
loader = importlib.machinery.SourceFileLoader("erm_tmux_server", str(HELPER))
spec = importlib.util.spec_from_loader(loader.name, loader)
owner = importlib.util.module_from_spec(spec)
loader.exec_module(owner)


class Child:
    def __init__(self, on_wait=None, on_signal=None, status=None):
        self.returncode = status
        self.on_wait = on_wait
        self.on_signal = on_signal
        self.signals = []

    def poll(self):
        return self.returncode

    def wait(self, timeout):
        if self.on_wait:
            self.on_wait()
        if self.returncode is None:
            self.returncode = 0
        return self.returncode

    def send_signal(self, signum):
        if self.on_signal:
            self.on_signal()
        self.signals.append(signum)
        self.returncode = -signum

    def kill(self):
        self.send_signal(signal.SIGKILL)


class OwnerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="erm-tmux-owner-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.path = str(self.root / "inner")
        self.lock = Path(self.path + ".erm-owner.lock")
        os.mknod(self.path, stat.S_IFSOCK | 0o600)

    def lock_is_held(self):
        fd = os.open(self.lock, os.O_RDWR)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
            return False
        finally:
            os.close(fd)

    def test_only_kernel_refusal_and_missing_path_mean_stale_or_absent(self):
        for result, expected in [(None, "live"), (errno.ECONNREFUSED, "stale"),
                                 (errno.ENOENT, "absent")]:
            with self.subTest(result=result), mock.patch.object(owner.socket, "socket") as create:
                peer = create.return_value.__enter__.return_value
                peer.connect.side_effect = OSError(result, "probe result") if result else None
                self.assertEqual(owner.socket_state(self.path), expected)
                peer.connect.assert_called_once_with(self.path)
        for code in [errno.EACCES, errno.EPERM, errno.ETIMEDOUT, errno.ENOTSUP]:
            with self.subTest(code=code), mock.patch.object(owner.socket, "socket") as create:
                create.return_value.__enter__.return_value.connect.side_effect = OSError(code, "probe error")
                with self.assertRaises(owner.OwnerError):
                    owner.socket_state(self.path)

    def test_non_socket_symlink_and_foreign_socket_are_rejected_without_connect(self):
        with mock.patch.object(owner.socket, "socket") as create:
            os.unlink(self.path)
            Path(self.path).write_text("keep ordinary file")
            with self.assertRaises(owner.OwnerError):
                owner.socket_state(self.path)
            os.unlink(self.path)
            Path(self.path).symlink_to(self.root / "target")
            with self.assertRaises(owner.OwnerError):
                owner.socket_state(self.path)
            os.unlink(self.path)
            os.mknod(self.path, stat.S_IFSOCK | 0o600)
            info = os.lstat(self.path)
            foreign = mock.Mock(st_mode=info.st_mode, st_uid=os.getuid() + 1)
            with mock.patch.object(owner.os, "lstat", return_value=foreign):
                with self.assertRaises(owner.OwnerError):
                    owner.socket_state(self.path)
            create.assert_not_called()

    def test_live_race_winner_is_adopted_without_spawning_or_rewriting(self):
        self.lock.write_text("existing lock contents")
        self.lock.chmod(0o600)
        inode = os.lstat(self.path).st_ino
        with mock.patch.object(owner, "socket_state", return_value="live"), \
                mock.patch.object(owner.subprocess, "Popen") as spawn:
            self.assertEqual(owner.run_owner("/usr/bin/tmux", self.path), 0)
            spawn.assert_not_called()
        self.assertEqual(os.lstat(self.path).st_ino, inode)
        self.assertEqual(self.lock.read_text(), "existing lock contents")
        self.assertFalse(self.lock_is_held())

    def test_refused_server_starts_under_lock_and_releases_only_after_listening(self):
        states = iter(["stale", "stale", "live"])

        def probe(_path):
            self.assertTrue(self.lock_is_held())
            return next(states)

        child = Child(on_wait=lambda: self.assertFalse(self.lock_is_held()))
        with mock.patch.object(owner, "socket_state", side_effect=probe), \
                mock.patch.object(owner.subprocess, "Popen", return_value=child) as spawn:
            self.assertEqual(owner.run_owner("/usr/bin/tmux", self.path, "/user/inner.conf"), 0)
            spawn.assert_called_once_with(
                ["/usr/bin/tmux", "-D", "-f", "/user/inner.conf", "-S", self.path], close_fds=True)
        self.assertEqual(child.signals, [])
        self.assertEqual(stat.S_IMODE(self.lock.stat().st_mode), 0o600)

    def test_native_starter_can_acquire_its_own_lock_before_readiness(self):
        """Exercise child/native flock for real; only socket readiness is replaced."""
        starter = self.root / "tmux-with-native-lock"
        starter.write_text("#!" + sys.executable + "\n" + textwrap.dedent("""\
            import fcntl
            import os
            from pathlib import Path
            import sys
            import time

            path = sys.argv[sys.argv.index("-S") + 1]
            lock = path + ".lock"
            fd = os.open(lock, os.O_CREAT | os.O_WRONLY, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            Path(path + ".ready").write_text("native lock acquired")
            os.unlink(lock)
            os.close(fd)
            while not Path(path + ".observed").exists():
                time.sleep(0.01)
            """))
        starter.chmod(0o700)

        def probe(path):
            if Path(path + ".ready").exists():
                Path(path + ".observed").touch()
                return "live"
            return "stale"

        with mock.patch.object(owner, "socket_state", side_effect=probe):
            self.assertEqual(owner.run_owner(str(starter), self.path, timeout=1.0), 0)
        self.assertEqual(Path(self.path + ".ready").read_text(), "native lock acquired")
        self.assertFalse(Path(self.path + ".lock").exists())
        self.assertFalse(self.lock_is_held())

    def test_real_blocked_native_starter_is_reaped_before_owner_lock_release(self):
        starter = self.root / "tmux-cancelled-during-native-lock"
        starter.write_text("#!" + sys.executable + "\n" + textwrap.dedent("""\
            import fcntl
            import os
            from pathlib import Path
            import signal
            import sys

            path = sys.argv[sys.argv.index("-S") + 1]

            def terminate(_signum, _frame):
                fd = os.open(path + ".erm-owner.lock", os.O_RDWR)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    result = "released too soon"
                except BlockingIOError:
                    result = "held until child cleanup"
                finally:
                    os.close(fd)
                Path(path + ".terminated").write_text(result)
                sys.exit(0)

            signal.signal(signal.SIGTERM, terminate)
            fd = os.open(path + ".lock", os.O_CREAT | os.O_WRONLY, 0o600)
            Path(path + ".pid").write_text(str(os.getpid()))
            fcntl.flock(fd, fcntl.LOCK_EX)
            sys.exit("native lock was unexpectedly released")
            """))
        starter.chmod(0o700)
        stop = owner.StopState()

        def probe(path):
            if Path(path + ".pid").exists():
                stop.receive(signal.SIGTERM, None)
            return "stale"

        native_lock = Path(self.path + ".lock")
        fd = os.open(native_lock, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            inode = os.fstat(fd).st_ino
            with mock.patch.object(owner, "socket_state", side_effect=probe):
                with self.assertRaises(owner.Stopping):
                    owner.run_owner(str(starter), self.path, timeout=2.0, stop=stop)
            self.assertEqual(native_lock.stat().st_ino, inode)
        finally:
            os.close(fd)
        self.assertEqual(
            Path(self.path + ".terminated").read_text(), "held until child cleanup")
        pid = int(Path(self.path + ".pid").read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        self.assertFalse(self.lock_is_held())

    def test_probe_errors_do_not_start_replacement_and_release_lock(self):
        inode = os.lstat(self.path).st_ino
        with mock.patch.object(owner, "socket_state", side_effect=owner.OwnerError("permission denied")), \
                mock.patch.object(owner.subprocess, "Popen") as spawn:
            with self.assertRaises(owner.OwnerError):
                owner.run_owner("/usr/bin/tmux", self.path)
            spawn.assert_not_called()
        self.assertEqual(os.lstat(self.path).st_ino, inode)
        self.assertFalse(self.lock_is_held())

    def test_timeout_reaps_unready_child_before_releasing_lock(self):
        child = Child(on_signal=lambda: self.assertTrue(self.lock_is_held()))
        with mock.patch.object(owner, "socket_state", return_value="stale"), \
                mock.patch.object(owner.subprocess, "Popen", return_value=child):
            with self.assertRaisesRegex(owner.OwnerError, "did not accept"):
                owner.run_owner("/usr/bin/tmux", self.path, timeout=0.04)
        self.assertEqual(child.signals, [signal.SIGTERM])
        self.assertFalse(self.lock_is_held())

    def test_cancellation_during_startup_reaps_child_with_lock_held(self):
        stop = owner.StopState()
        calls = 0

        def probe(_path):
            nonlocal calls
            calls += 1
            if calls == 2:
                stop.receive(signal.SIGTERM, None)
            return "stale"

        child = Child(on_signal=lambda: self.assertTrue(self.lock_is_held()))
        with mock.patch.object(owner, "socket_state", side_effect=probe), \
                mock.patch.object(owner.subprocess, "Popen", return_value=child):
            with self.assertRaises(owner.Stopping):
                owner.run_owner("/usr/bin/tmux", self.path, stop=stop)
        self.assertEqual(child.signals, [signal.SIGTERM])
        self.assertFalse(self.lock_is_held())

    def test_child_start_failure_releases_lock(self):
        with mock.patch.object(owner, "socket_state", return_value="stale"), \
                mock.patch.object(owner.subprocess, "Popen", side_effect=FileNotFoundError("missing tmux")):
            with self.assertRaises(FileNotFoundError):
                owner.run_owner("/missing/tmux", self.path)
        self.assertFalse(self.lock_is_held())

    def test_termination_after_readiness_is_forwarded_to_owned_child(self):
        stop = owner.StopState()
        child = Child(on_signal=lambda: self.assertFalse(self.lock_is_held()))
        ordinary_wait = child.wait

        def wait(timeout):
            if child.returncode is None:
                stop.receive(signal.SIGTERM, None)
                raise owner.subprocess.TimeoutExpired("tmux", timeout)
            return ordinary_wait(timeout)

        child.wait = wait
        with mock.patch.object(owner, "socket_state", side_effect=["stale", "live"]), \
                mock.patch.object(owner.subprocess, "Popen", return_value=child):
            with self.assertRaises(owner.Stopping):
                owner.run_owner("/usr/bin/tmux", self.path, stop=stop)
        self.assertEqual(child.signals, [signal.SIGTERM])

    def test_unresponsive_child_cleanup_escalates_and_reaps(self):
        child = mock.Mock()
        child.poll.return_value = None
        child.wait.side_effect = [owner.subprocess.TimeoutExpired("tmux", 3), -signal.SIGKILL]
        owner.stop_child(child)
        child.send_signal.assert_called_once_with(signal.SIGTERM)
        child.kill.assert_called_once_with()
        self.assertEqual(child.wait.call_count, 2)

    def test_early_child_exit_is_reported_and_releases_lock(self):
        child = Child(status=1)
        with mock.patch.object(owner, "socket_state", return_value="stale"), \
                mock.patch.object(owner.subprocess, "Popen", return_value=child):
            with self.assertRaisesRegex(owner.OwnerError, "status 1"):
                owner.run_owner("/usr/bin/tmux", self.path)
        self.assertEqual(child.signals, [])
        self.assertFalse(self.lock_is_held())

    def test_symlink_unsafe_mode_hardlink_and_foreign_locks_are_rejected(self):
        target = self.root / "keep"
        target.write_text("do not truncate")
        target.chmod(0o600)
        self.lock.symlink_to(target)
        with self.assertRaises(owner.OwnerError):
            owner.acquire_lock(str(self.lock), time.monotonic() + 0.1, owner.StopState())
        self.assertEqual(target.read_text(), "do not truncate")
        self.lock.unlink()
        self.lock.write_text("keep")
        self.lock.chmod(0o644)
        with self.assertRaises(owner.OwnerError):
            owner.acquire_lock(str(self.lock), time.monotonic() + 0.1, owner.StopState())
        self.lock.chmod(0o600)
        os.link(self.lock, self.root / "second-link")
        with self.assertRaises(owner.OwnerError):
            owner.acquire_lock(str(self.lock), time.monotonic() + 0.1, owner.StopState())
        foreign = mock.Mock(st_mode=stat.S_IFREG | 0o600, st_uid=os.getuid() + 1, st_nlink=1)
        with self.assertRaises(owner.OwnerError):
            owner.check_lock_info(foreign, str(self.lock))

    def test_owner_lock_inode_replacement_causes_reacquisition(self):
        original = owner.same_lock
        calls = 0

        def replace_once(fd, path):
            nonlocal calls
            calls += 1
            if calls == 2:
                os.unlink(path)
                new = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o600)
                os.close(new)
            return original(fd, path)

        with mock.patch.object(owner, "same_lock", side_effect=replace_once):
            fd = owner.acquire_lock(str(self.lock), time.monotonic() + 0.1, owner.StopState())
        try:
            self.assertGreaterEqual(calls, 4)
            self.assertTrue(original(fd, str(self.lock)))
            self.assertTrue(self.lock_is_held())
        finally:
            os.close(fd)
        self.assertFalse(self.lock_is_held())

    def test_lock_contention_is_bounded_and_does_not_unlink_other_lock(self):
        fd = os.open(self.lock, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            inode = os.fstat(fd).st_ino
            with self.assertRaisesRegex(owner.OwnerError, "timed out"):
                owner.acquire_lock(str(self.lock), time.monotonic() + 0.03, owner.StopState())
            self.assertEqual(os.lstat(self.lock).st_ino, inode)
            self.assertTrue(self.lock_is_held())
        finally:
            os.close(fd)


if __name__ == "__main__":
    unittest.main()
