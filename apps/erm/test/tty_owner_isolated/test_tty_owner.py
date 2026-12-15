#!/usr/bin/env python3
"""Compile-only/negative tests plus an opt-in-capability PTY integration smoke."""
import errno
import json
import fcntl
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
SOURCE = Path(__file__).resolve().parents[2] / "c_src" / "erm_tty_owner.c"

FAKE_XORG = r'''#!PYTHON
import ctypes, json, os, signal, sys
from pathlib import Path
libc = ctypes.CDLL(None)
record = dict(argv=sys.argv[1:], pid=os.getpid(), sid=os.getsid(0),
              ctty_sid=libc.tcgetsid(0), tty=os.ttyname(0),
              pgrp=os.getpgrp(), foreground=os.tcgetpgrp(0),
              home=os.environ.get("HOME"), cwd=os.getcwd(),
              home_marker=os.environ.get("ERM_DM_DESKTOP_HOME"))
base = Path(os.environ["TTY_TEST_DIR"])
(base / "observed.json").write_text(json.dumps(record))
print(json.dumps(record), flush=True)
print("fake-xorg-stderr", file=sys.stderr, flush=True)
if sys.argv[1] in (":43", ":44"):
    (base / "active.pid").write_text(str(os.getpid()))
    while True: signal.pause()
sys.exit(7)
'''

BEAM_DRIVER = r'''
import json, os, subprocess, sys, time
from pathlib import Path
base = Path(os.environ["TTY_TEST_DIR"])
binary, mode = sys.argv[1:]
authority = str(base / "Xauthority with spaces")
vt = os.environ["XDG_VTNR"]
assert vt == "7", vt
assert Path(os.environ["ERM_DM_TTY_SOCKET"]).is_socket()
expected_sid, expected_tty = os.getsid(0), os.ttyname(0)
expected_home = os.environ["ERM_DM_DESKTOP_HOME"]
def client(display, authority_path=authority, vt_arg=vt):
    return subprocess.Popen([binary, "--xorg", display, authority_path, vt_arg],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            start_new_session=True)
def finish(process):
    out, err = process.communicate(timeout=7)
    return process.returncode, out, err
def running(pid):
    try: os.kill(pid, 0); return True
    except ProcessLookupError: return False
def wait_gone(pid):
    until = time.monotonic() + 5
    while running(pid) and time.monotonic() < until: time.sleep(.02)
    assert not running(pid), ("Xorg not reaped", pid)
def wait_pid():
    path = base / "active.pid"
    until = time.monotonic() + 5
    while not path.exists() and time.monotonic() < until: time.sleep(.02)
    return int(path.read_text())
if mode == "exit_cleanup":
    process = client(":44")
    pid = wait_pid()
    (base / "cleanup.pid").write_text(str(pid))
    os._exit(23)
code, out, err = finish(client(":42"))
assert code == 7, (code, out, err)
record = json.loads(out.splitlines()[0])
assert record["sid"] == expected_sid == record["ctty_sid"], record
assert record["tty"] == expected_tty, record
assert record["pgrp"] == record["foreground"], record
assert record["home"] == expected_home == record["cwd"], record
assert record["home_marker"] is None, record
assert record["argv"] == [":42", "-auth", authority, "-nolisten", "tcp", "-keeptty", "-novtswitch", "vt7"], record
assert b"fake-xorg-stderr" in out
assert finish(client(":42", vt_arg="8"))[0] == 125
link = base / "authority-link"
link.symlink_to(authority)
assert finish(client(":42", authority_path=str(link)))[0] == 125
process = client(":43")
pid = wait_pid()
assert finish(client(":42"))[0] == 125, "concurrent Xorg accepted"
process.terminate()
finish(process)
wait_gone(pid)
assert finish(client(":42"))[0] == 7, "broker could not be reused after disconnect"
print("tty-owner smoke passed", flush=True)
sys.exit(37)
'''


class TtyOwnerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        compiler = shutil.which("cc")
        if not compiler:
            raise unittest.SkipTest("C compiler unavailable")
        cls.build = tempfile.TemporaryDirectory(prefix="erm-tty-build-")
        cls.binary = Path(cls.build.name) / "erm_tty_owner"
        cls.fork_harness = Path(cls.build.name) / "fork_harness"
        subprocess.run([compiler, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-fstack-protector-strong", "-D_FORTIFY_SOURCE=2",
                        str(SOURCE), "-o", str(cls.binary)], check=True)
        subprocess.run([compiler, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
                        str(Path(__file__).with_name("fork_harness.c")), "-o", str(cls.fork_harness)],
                       check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def call(self, *args):
        return subprocess.run([str(self.binary), *args], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)

    def test_usage_and_fixed_argument_shape(self):
        self.assertEqual(self.call().returncode, 2)
        self.assertEqual(self.call("--xorg", ":1", "/tmp/no-auth", "7", "-ac").returncode, 2)
        self.assertEqual(self.call("--host", "Xorg", "--", "/bin/true").returncode, 125)

    def test_host_requires_original_controlling_tty(self):
        result = self.call("--host", "/bin/true", "--", "/bin/true")
        self.assertEqual(result.returncode, 125)
        self.assertIn(b"controlling terminal", result.stderr)

    def test_client_rejects_untrusted_display_vt_and_authority(self):
        with tempfile.TemporaryDirectory(prefix="erm-tty-check-") as temp:
            auth = Path(temp) / "Xauthority"
            auth.write_bytes(b"test fixture")
            auth.chmod(0o600)
            for display, vt in (("localhost:0", "7"), (":1;bad", "7"), (":65536", "7"),
                                (":0", "0"), (":0", "64"), (":0", "vt7")):
                with self.subTest(display=display, vt=vt):
                    self.assertIn(b"invalid display", self.call("--xorg", display, str(auth), vt).stderr)
            auth.chmod(0o644)
            self.assertIn(b"private authority", self.call("--xorg", ":1", str(auth), "7").stderr)
            auth.chmod(0o600)
            link = Path(temp) / "link"
            link.symlink_to(auth)
            self.assertIn(b"private authority", self.call("--xorg", ":1", str(link), "7").stderr)

    def check_sockets(self):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM):
                pass
        except OSError as error:
            if error.errno in (errno.EPERM, errno.EACCES, errno.EAFNOSUPPORT):
                self.skipTest(f"AF_UNIX unavailable: {error}")
            raise

    def run_pty_smoke(self, mode):
        if mode not in ("fork_only", "duplicate"):
            self.check_sockets()
        with tempfile.TemporaryDirectory(prefix="erm-tty-smoke-") as temp:
            base = Path(temp)
            lock_dir = base / "erm-dm"
            lock_dir.mkdir(mode=0o700)
            # Model another running desktop for the same UID.
            if mode == "duplicate":
                fd = os.open(lock_dir, os.O_RDONLY)
                self.addCleanup(os.close, fd)
                fcntl.flock(fd, fcntl.LOCK_EX)
            fake = base / "fake-Xorg"
            fake.write_text(FAKE_XORG.replace("PYTHON", sys.executable, 1))
            fake.chmod(0o700)
            driver = base / "beam-driver.py"
            driver.write_text(BEAM_DRIVER)
            auth = base / "Xauthority with spaces"
            auth.write_bytes(b"test fixture")
            auth.chmod(0o600)
            desktop_home, cookie_home = base / "desktop-home", base / "cookie-home"
            desktop_home.mkdir(mode=0o700)
            cookie_home.mkdir(mode=0o700)
            pid, master = pty.fork()
            if pid == 0:
                os.environ.update(XDG_RUNTIME_DIR=temp, XDG_VTNR="007", TTY_TEST_DIR=temp,
                                  HOME=str(cookie_home), ERM_DM_DESKTOP_HOME=str(desktop_home))
                os.chdir(cookie_home)
                if mode == "fork_only":
                    os.execv(str(self.fork_harness), [str(self.fork_harness), str(fake), str(auth)])
                os.execv(str(self.binary), [str(self.binary), "--host", str(fake), "--",
                                           sys.executable, str(driver), str(self.binary), mode])
            chunks, status = [], None
            deadline = time.monotonic() + 20
            try:
                while time.monotonic() < deadline:
                    ready, _, _ = select.select([master], [], [], .1)
                    if ready:
                        try:
                            data = os.read(master, 8192)
                        except OSError as error:
                            if error.errno != errno.EIO:
                                raise
                            data = b""
                        if data:
                            chunks.append(data)
                    child, result = os.waitpid(pid, os.WNOHANG)
                    if child:
                        status = result
                        break
                if status is None:
                    os.kill(pid, signal.SIGTERM)
                    _, status = os.waitpid(pid, 0)
                    self.fail("tty host timed out: " + b"".join(chunks).decode(errors="replace"))
            finally:
                os.close(master)
            output = b"".join(chunks).decode(errors="replace")
            self.assertTrue(os.WIFEXITED(status), output)
            if mode == "duplicate":
                self.assertEqual(os.WEXITSTATUS(status), 125, output)
                self.assertIn("cannot claim this account", output)
                self.assertFalse((base / "observed.json").exists())
                return
            self.assertEqual(os.WEXITSTATUS(status), 23 if mode == "exit_cleanup" else 37, output)
            self.assertFalse(list(base.glob("erm-tty-*")), "broker socket directory leaked")
            if mode == "exit_cleanup":
                xpid = int((base / "cleanup.pid").read_text())
                with self.assertRaises(ProcessLookupError):
                    os.kill(xpid, 0)
            elif mode == "fork_only":
                record = json.loads((base / "observed.json").read_text())
                self.assertEqual(record["sid"], pid)
                self.assertEqual(record["ctty_sid"], pid)
                self.assertEqual(record["pgrp"], record["foreground"])
                self.assertEqual(record["argv"], [":42", "-auth", str(auth), "-nolisten",
                                                   "tcp", "-keeptty", "-novtswitch", "vt7"])
                self.assertEqual(record["home"], str(desktop_home))
                self.assertEqual(record["cwd"], str(desktop_home))
                self.assertIsNone(record["home_marker"])
                self.assertIn("fake-xorg-stderr", output)
                self.assertIn("tty-owner fork passed", output)
            else:
                self.assertIn("tty-owner smoke passed", output)

    def test_second_session_for_same_uid_is_refused_before_xorg(self):
        self.run_pty_smoke("duplicate")

    def test_real_xorg_fork_preserves_controlling_tty_and_desktop_home(self):
        self.run_pty_smoke("fork_only")

    def test_pty_session_output_status_and_client_disconnect(self):
        self.run_pty_smoke("exercise")

    def test_beam_exit_terminates_and_reaps_xorg(self):
        self.run_pty_smoke("exit_cleanup")


if __name__ == "__main__":
    unittest.main(verbosity=2)
