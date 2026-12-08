#!/usr/bin/env python3
"""Private FIFO boundary tests plus a real OTP PTY attach/reconnect exercise.

Set ERM_TEST_OTP_ROOT to an Erlang installation containing lib/ and erts-*/.
The native test uses no distribution, EPMD, network sockets or systemd manager.
"""
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ERM = Path(__file__).resolve().parents[2]
LAUNCHER = ERM / "packaging" / "userspace" / "erm-user"


class ConsoleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm console '$literal; ")
        self.root = Path(self.tmp.name)
        self.bin = self.root / "erts-test" / "bin"
        self.bin.mkdir(parents=True)
        (self.root / "bin").mkdir()
        self.launcher = self.root / "bin" / "erm-user"
        shutil.copy2(LAUNCHER, self.launcher)
        self.rel = self.root / "releases" / "test"
        self.rel.mkdir(parents=True)
        self.rel.joinpath("start.boot").touch()
        (self.root / "releases" / "start_erl.data").write_text("test test")
        self.runtime = self.root / "runtime"
        self.runtime.mkdir(mode=0o700)
        self.console = self.runtime / "console"
        self.console.mkdir(mode=0o700)
        self.state = self.root / "state"
        self.logs = self.state / "erm" / "console"
        self.logs.mkdir(parents=True, mode=0o700)
        self.env = {**os.environ, "ERM_USER_RUNTIME_DIR": str(self.runtime),
                    "XDG_STATE_HOME": str(self.state), "TERM": "xterm-256color"}
        for name in ("run_erl", "to_erl", "erlexec"):
            file = self.bin / name
            file.write_text("#!/bin/sh\nexit 0\n")
            file.chmod(0o755)
        self.children = []
        self.fds = []

    def tearDown(self):
        for child in self.children:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=3)
        for fd in self.fds:
            os.close(fd)
        self.tmp.cleanup()

    def invoke(self, *args, **env):
        return subprocess.run([str(self.launcher), *args], env={**self.env, **env},
                              text=True, capture_output=True, timeout=5)

    def attach(self, *args):
        master, slave = pty.openpty()
        child = subprocess.Popen([str(self.launcher), "shell", *args], env=self.env,
                                 stdin=slave, stdout=slave, stderr=slave,
                                 start_new_session=True)
        os.close(slave)
        self.fds.append(master)
        self.children.append(child)
        return child, master

    def read_until(self, fd, marker, timeout=8):
        data = b""
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if select.select([fd], [], [], min(.2, end - time.monotonic()))[0]:
                try:
                    more = os.read(fd, 65536)
                except OSError:
                    break
                if not more:
                    break
                data += more
                if marker in data:
                    return data
        self.fail(f"Did not receive {marker!r}: {data!r}")

    def test_shell_requires_a_terminal(self):
        result = self.invoke("shell")
        self.assertEqual(result.returncode, 64)
        self.assertIn("interactive terminal", result.stderr)

    def test_launcher_captures_desktop_path_before_erlexec(self):
        erlexec = self.bin / "erlexec"
        erlexec.write_text("#!" + sys.executable + "\nimport json, os\n"
                          "print(json.dumps({name: os.environ.get(name) for name in "
                          "['PATH', 'ERM_USER_DESKTOP_PATH', 'ROOTDIR', 'BINDIR']}))\n")
        erlexec.chmod(0o755)
        runner = self.bin / "run_erl"
        runner.write_text('#!/bin/sh\nexec /bin/sh -c "$3"\n')
        runner.chmod(0o755)
        path = str(self.root / "custom tools with spaces") + ":/usr/local/bin:/usr/bin:/bin"
        for action in ("check", "credentials", "foreground"):
            with self.subTest(action=action):
                result = self.invoke(action, PATH=path, ERM_USER_DESKTOP_PATH="stale inherited marker")
                self.assertEqual(result.returncode, 0, result.stderr)
                report = json.loads(result.stdout)
                self.assertEqual(path, report["PATH"])
                self.assertEqual(path, report["ERM_USER_DESKTOP_PATH"])
                self.assertEqual(str(self.root), report["ROOTDIR"])
                self.assertEqual(str(self.bin), report["BINDIR"])

    def test_missing_service_does_not_create_runtime(self):
        shutil.rmtree(self.runtime)
        client, fd = self.attach()
        self.read_until(fd, b"not running")
        self.assertEqual(client.wait(timeout=3), 69)
        self.assertFalse(self.runtime.exists())

    def test_shell_rejects_public_runtime(self):
        self.runtime.chmod(0o755)
        client, fd = self.attach()
        self.read_until(fd, b"unsafe ERM runtime")
        self.assertEqual(client.wait(timeout=3), 73)

    def test_foreground_refuses_to_remove_unrelated_file_at_fifo_path(self):
        marker = self.console / "erlang.pipe.r"
        marker.write_text("keep this content")
        result = self.invoke("foreground")
        self.assertEqual(result.returncode, 73)
        self.assertEqual(marker.read_text(), "keep this content")

    def test_foreground_rejects_symlink_service_lock(self):
        target = self.root / "unrelated"
        target.write_text("keep this content")
        (self.console / "service.lock").symlink_to(target)
        self.assertEqual(self.invoke("foreground").returncode, 73)
        self.assertEqual(target.read_text(), "keep this content")

    def test_logs_select_latest_rotation_by_time_instead_of_suffix(self):
        old = self.logs / "erlang.log.5"
        new = self.logs / "erlang.log.1"
        old.write_text("old generation\n")
        new.write_text("new generation\n")
        os.utime(old, ns=(1_000_000, 1_000_000))
        os.utime(new, ns=(2_000_000, 2_000_000))
        result = self.invoke("logs")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "new generation\n")
        self.assertIn(str(new), result.stderr)

    def test_logs_refuse_public_log_directory(self):
        self.logs.chmod(0o755)
        self.assertEqual(self.invoke("logs").returncode, 69)

    def test_shell_does_not_attach_to_recycled_or_dead_owner(self):
        (self.console / "owner").write_text(f"{os.getpid()} 0\n")
        (self.console / "owner").chmod(0o600)
        for suffix in ("r", "w"):
            os.mkfifo(self.console / f"erlang.pipe.{suffix}", 0o600)
        client, fd = self.attach()
        self.read_until(fd, b"not running")
        self.assertEqual(client.wait(timeout=3), 69)


class NativeConsoleTests(ConsoleTests):
    # Inherit the helpers, not the fixture-only test cases.
    for _test in tuple(name for name in ConsoleTests.__dict__ if name.startswith("test_")):
        locals()[_test] = None

    def setUp(self):
        otp = os.environ.get("ERM_TEST_OTP_ROOT")
        if not otp:
            self.skipTest("set ERM_TEST_OTP_ROOT for the real OTP PTY test")
        self.otp = Path(otp).resolve()
        erts = sorted(self.otp.glob("erts-*/bin/run_erl"))
        if not erts:
            self.skipTest("OTP installation lacks run_erl")
        self.erts = erts[-1].parent.parent
        super().setUp()
        shutil.rmtree(self.bin.parent)
        (self.root / self.erts.name).symlink_to(self.erts, target_is_directory=True)
        self.bin = self.root / self.erts.name / "bin"
        (self.root / "lib").symlink_to(self.otp / "lib", target_is_directory=True)
        (self.root / "releases" / "start_erl.data").write_text(
            self.erts.name.removeprefix("erts-") + " test")
        shutil.copyfile(self.otp / "bin" / "start_clean.boot", self.rel / "start.boot")
        (self.rel / "sys.config").write_text("[].\n")
        (self.rel / "vm.args").write_text("+S 2:2\n+A 2\n-start_epmd false\n")
        self.servers = []
        self.beam_pids = {}

    def start_service(self):
        # Keep diagnostics on disk so inherited pipe handles cannot hold up a
        # test's communicate() after run_erl starts its separate PTY session.
        log = open(self.root / "service.stderr", "ab")
        try:
            server = subprocess.Popen([str(self.launcher), "foreground"], env=self.env,
                                      stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                      start_new_session=True)
        finally:
            log.close()
        self.servers.append(server)
        for _ in range(100):
            if server.poll() is not None:
                self.fail((self.root / "service.stderr").read_text())
            if (self.console / "erlang.pipe.r").is_fifo():
                return server
            time.sleep(.02)
        self.fail("Service did not create its console FIFO")

    def stop_service(self, server):
        children = Path(f"/proc/{server.pid}/task/{server.pid}/children")
        if server.poll() is None:
            # Model systemd KillMode=control-group: TERM both runner and VM.
            pids = children.read_text().split() if children.exists() else []
            if server.pid in self.beam_pids:
                pids.append(self.beam_pids[server.pid])
            for pid in pids:
                try:
                    os.kill(int(pid), signal.SIGTERM)
                except ProcessLookupError:
                    pass
            server.terminate()
        try:
            server.wait(timeout=3)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait(timeout=3)

    def tearDown(self):
        for server in self.servers:
            if server.poll() is None:
                self.stop_service(server)
        super().tearDown()

    def test_attach_same_vm_detach_exclusive_owner_and_reconnect(self):
        client, fd = self.attach("--reconnect")
        self.read_until(fd, b"Waiting for the ERM service")
        server = self.start_service()
        self.read_until(fd, b"1> ")
        os.write(fd, b'io:format("ERM_~s:~s~n", ["PID", os:getpid()]).\n')
        first = self.read_until(fd, b"ERM_PID:")
        beam_pid = re.search(rb"ERM_PID:(\d+)", first).group(1)
        self.beam_pids[server.pid] = int(beam_pid)
        os.write(fd, b'persistent_term:put(erm_shell_probe, 47001).\n')
        self.read_until(fd, b"ok")
        competing, competing_fd = self.attach()
        self.read_until(competing_fd, b"already attached")
        self.assertEqual(competing.wait(timeout=3), 75)
        self.assertIsNone(client.poll(), "A second client stole the console")
        duplicate = self.invoke("foreground")
        self.assertEqual(duplicate.returncode, 75, duplicate.stderr)
        os.write(fd, b"\x04")
        self.read_until(fd, b"[Quit]")
        self.assertEqual(client.wait(timeout=3), 0)
        self.assertIsNone(server.poll(), "Ctrl-D stopped the service")

        again, again_fd = self.attach("--reconnect")
        self.read_until(again_fd, b"Attaching to")
        os.write(again_fd, b'io:format("ERM_~s:~s:~p~n", ["STATE", os:getpid(), persistent_term:get(erm_shell_probe)]).\n')
        same = self.read_until(again_fd, b"ERM_STATE:")
        self.assertIn(b"ERM_STATE:" + beam_pid + b":47001", same)
        logs = self.invoke("logs")
        self.assertIn("ERM_STATE:", logs.stdout)

        self.stop_service(server)
        self.read_until(again_fd, b"Waiting for the ERM service")
        restarted = self.start_service()
        self.read_until(again_fd, b"1> ")
        os.write(again_fd, b'io:format("ERM_~s:~s~n", ["RESTART", os:getpid()]).\n')
        new = self.read_until(again_fd, b"ERM_RESTART:")
        new_pid = re.search(rb"ERM_RESTART:(\d+)", new).group(1)
        self.beam_pids[restarted.pid] = int(new_pid)
        self.assertNotEqual(new_pid, beam_pid)
        self.assertIsNone(restarted.poll())
        os.write(again_fd, b"\x04")
        self.read_until(again_fd, b"[Quit]")
        self.assertEqual(again.wait(timeout=3), 0)


if __name__ == "__main__":
    unittest.main()
