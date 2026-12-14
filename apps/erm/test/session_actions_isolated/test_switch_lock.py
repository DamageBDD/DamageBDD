"""Exercise the real pipe, child lifetime, and lock hint handshake without a VT."""
import array
import os
from pathlib import Path
import runpy
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest


HELPER = Path(__file__).resolve().parents[2] / "priv/herbstluftwm/bin/erm-switch-lock"
# Inject command fixtures into a private module copy; the production CLI has no
# environment or argument override for the locker or busctl.
LAUNCH = """
import array, os, runpy, socket, sys
main = runpy.run_path(sys.argv[1])["main"]
main.__globals__.update(LOCKER=sys.argv[2], BUSCTL=sys.argv[3], READY_TIMEOUT=.5)
if len(sys.argv) == 6:
    # On a host denying named AF_UNIX sockets, accept connected Unix streams
    # from the test via SCM_RIGHTS. The monitor and client protocol are real.
    class Queue(socket.socket):
        def accept(self):
            _, cmsg, _, _ = self.recvmsg(1, socket.CMSG_SPACE(4))
            fd = array.array('i', cmsg[0][2])[0]
            return socket.socket(fileno=fd), None
    main.__globals__["lock_listener"] = lambda session: Queue(fileno=int(sys.argv[5]))
sys.exit(main(sys.argv[4]))
"""


class SwitchLockTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.sid = self.root.name
        try:
            probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            probe.close()
            self.named = True
        except PermissionError:
            self.named = False
        self.ctrl = None
        self.locker = self.command("i3lock", """
import os, signal, sys, time
from pathlib import Path
assert sys.argv[1:] == ["--nofork"]
mode = os.environ["MODE"]
if mode in ("stop-monitor", "kill-monitor"):
    Path("monitor").write_text(str(os.getppid()))
if mode == "failed-grab":
    sys.exit(1)
if mode == "raise-loop" and os.fork() == 0:
    os.close(int(os.environ["XSS_SLEEP_LOCK_FD"]))
    limit = time.monotonic() + 4
    while time.monotonic() < limit and not Path("unlock").exists():
        time.sleep(.01)
    os._exit(0)
if mode != "stuck":
    os.close(int(os.environ["XSS_SLEEP_LOCK_FD"]))
deadline = time.monotonic() + 4
while time.monotonic() < deadline and not Path("unlock").exists():
    time.sleep(.01)
if mode == "crash":
    os.kill(os.getpid(), signal.SIGKILL)
""")
        self.busctl = self.command("busctl", """
import os, sys
from pathlib import Path
assert sys.argv[1:-1] == [
    "--system", "--allow-interactive-authorization=no", "--timeout=2s", "call",
    "org.freedesktop.login1", "/org/freedesktop/login1/session/self",
    "org.freedesktop.login1.Session", "SetLockedHint", "b"]
with Path("hints").open("a") as f:
    f.write(sys.argv[-1] + "\\n")
if os.environ["MODE"] == "denied" and sys.argv[-1] == "true":
    sys.exit(1)
if os.environ["MODE"] == "crash" and sys.argv[-1] == "false" and not Path("failed-clear").exists():
    Path("failed-clear").touch()
    sys.exit(1)
""")

    def command(self, name, body):
        path = self.root / name
        path.write_text("#!" + sys.executable + "\n" + body)
        path.chmod(0o700)
        return path

    def run_helper(self, mode="ok"):
        args = [sys.executable, "-c", LAUNCH, HELPER, self.locker, self.busctl, self.sid]
        fds = ()
        if not self.named:
            ctrl, queue = socket.socketpair(type=socket.SOCK_DGRAM)
            fds = (queue.fileno(),)
            args.append(str(queue.fileno()))
        result = subprocess.run(
            args, pass_fds=fds, env={**os.environ, "DISPLAY": ":16", "MODE": mode,
                                      "XDG_RUNTIME_DIR": str(self.root)},
            cwd=self.root, capture_output=True, timeout=4,
        )
        if not self.named:
            queue.close()
            if result.returncode:
                ctrl.close()
            else:
                self.ctrl = ctrl
                self.addCleanup(ctrl.close)
        return result

    def proof(self, uid=None, sid=None):
        uid = os.getuid() if uid is None else uid
        if self.named or sid or self.ctrl is None:
            return subprocess.run([HELPER, "--check", str(uid), sid or self.sid], timeout=2).returncode == 0
        client, server = socket.socketpair()
        with client, server:
            client.settimeout(.5)
            try:
                self.ctrl.sendmsg([b"."], [(socket.SOL_SOCKET, socket.SCM_RIGHTS,
                                            array.array("i", [server.fileno()]))])
                server.close()
                return runpy.run_path(str(HELPER))["authenticated_reply"](client, uid)
            except OSError:
                return False

    def check_monitor(self, mode, expected):
        self.assertEqual(self.run_helper(mode).returncode, 0)
        hints = self.root / "hints"
        self.assertEqual(hints.read_text(), "true\n")
        self.assertTrue(self.proof())
        self.assertFalse(self.proof(sid=self.sid + "x"))
        duplicate = self.run_helper(mode)
        self.assertNotEqual(duplicate.returncode, 0)
        self.assertIn(b"already in progress", duplicate.stderr)
        (self.root / "unlock").touch()
        deadline = time.monotonic() + 2
        while hints.read_text() != expected and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertEqual(hints.read_text(), expected)
        self.assertFalse(self.proof())

    def test_ready_exits_while_locker_and_raise_loop_stay_alive(self):
        self.check_monitor("raise-loop", "true\nfalse\n")

    def test_unexpected_locker_death_and_transient_bus_failure(self):
        self.check_monitor("crash", "true\nfalse\nfalse\n")

    def test_monitor_shutdown_clears_hint_while_locker_remains(self):
        self.assertEqual(self.run_helper("stop-monitor").returncode, 0)
        try:
            os.kill(int((self.root / "monitor").read_text()), signal.SIGTERM)
            hints = self.root / "hints"
            deadline = time.monotonic() + 2
            while hints.read_text() != "true\nfalse\n" and time.monotonic() < deadline:
                time.sleep(.01)
            self.assertEqual(hints.read_text(), "true\nfalse\n")
        finally:
            (self.root / "unlock").touch()

    def test_sigkill_stale_logind_hint_has_no_lock_proof(self):
        self.assertEqual(self.run_helper("kill-monitor").returncode, 0)
        try:
            self.assertTrue(self.proof())
            os.kill(int((self.root / "monitor").read_text()), signal.SIGKILL)
            self.assertFalse(self.proof())
            self.assertEqual((self.root / "hints").read_text(), "true\n")
        finally:
            (self.root / "unlock").touch()

    def test_another_uid_cannot_claim_the_lock(self):
        other = os.getuid() + 1
        if self.named:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as impersonator:
                impersonator.bind(f"\0erm.dm.lock.{other}.{self.sid}")
                impersonator.listen(1)
                self.assertFalse(self.proof(uid=other))
        else:
            client, server = socket.socketpair()
            with client, server:
                server.sendall(b"L")
                self.assertFalse(runpy.run_path(str(HELPER))["authenticated_reply"](client, other))

    def test_missing_locker(self):
        self.locker.unlink()
        result = self.run_helper()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"Install i3lock", result.stderr)
        self.assertFalse((self.root / "hints").exists())

    def test_failed_grab_or_timeout_never_set_locked_hint(self):
        for mode in ("failed-grab", "stuck"):
            with self.subTest(mode=mode):
                self.assertNotEqual(self.run_helper(mode).returncode, 0)
                self.assertFalse((self.root / "hints").exists())

    def test_hint_failure_prevents_success(self):
        self.assertNotEqual(self.run_helper("denied").returncode, 0)
        (self.root / "unlock").touch()


if __name__ == "__main__":
    unittest.main()
