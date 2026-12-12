#!/usr/bin/env python3
"""Exercise real erlexec cleanup, with no display or host session changes.

Set ERLEXEC_EBIN to the built project's erlexec/ebin directory. The executable
exec-port must be present in its sibling priv directory. No exec mock is used.
"""
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1]
PROJECT = APP.parents[1]
ERL = shutil.which("erl")
ERLC = shutil.which("erlc")


def dependency():
    if os.environ.get("ERLEXEC_EBIN"):
        return Path(os.environ["ERLEXEC_EBIN"]).resolve()
    candidates = [*PROJECT.glob("_build/*/lib/erlexec/ebin"),
                  *APP.glob("_build/*/lib/erlexec/ebin"),
                  *PROJECT.glob("test/build/erlexec-*/ebin")]
    return next((p for p in candidates if (p / "exec.beam").is_file()), None)


def live(pid):
    try:
        stat = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        return stat[0] != "Z"
    except (FileNotFoundError, ProcessLookupError):
        return False


@unittest.skipUnless(ERL and ERLC and dependency(), "built Erlang and real erlexec required")
class RealLifecycleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="hlwm-real-beams-")
        cls.ebin = Path(cls.build.name)
        cls.exec_ebin = dependency()
        cls.port = cls.exec_ebin.parent / "priv/exec-port"
        if not cls.port.is_file():
            raise unittest.SkipTest(f"build native erlexec port first: {cls.port}")
        result = subprocess.run([ERLC, "-DTEST", "-o", str(cls.ebin),
                                 str(APP / "src/hlwm_events.erl"),
                                 str(APP / "src/erm_window_event_handler.erl"),
                                 str(HERE / "hlwm_real_driver.erl")],
                                capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError(result.stdout + result.stderr)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="hlwm-real-processes-")
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        fixture = self.bin / "herbstclient"
        fixture.write_text((HERE / "fake_herbstclient.py").read_text().replace("#!PYTHON", "#!" + sys.executable, 1))
        fixture.chmod(0o755)
        self.vm = None
        self.output = []

    def tearDown(self):
        if self.vm is not None and self.vm.poll() is None:
            self.vm.terminate()
            try:
                self.vm.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.vm.kill()
                self.vm.wait(timeout=5)
        # Only fixture PIDs recorded inside this test's private directory.
        for pid in self.started():
            if live(pid):
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        if self.vm is not None:
            self.vm.stdin.close()
            self.vm.stdout.close()
        self.temp.cleanup()

    def start_vm(self, ignore_term=False, missing_shell=False, supervisor=""):
        env = {**os.environ, "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
               "SHELL": os.environ.get("SHELL", "/bin/sh"),
               "HLWM_REAL_TEST_ROOT": str(self.root),
               "HLWM_TEST_SUPERVISOR": supervisor,
               "HLWM_FAKE_IGNORE_TERM": "1" if ignore_term else "0"}
        if missing_shell:
            env.pop("SHELL", None)
        self.vm = subprocess.Popen([ERL, "-noshell", "-pa", str(self.ebin),
                                    "-pa", str(self.exec_ebin), "-s", "hlwm_real_driver", "main"],
                                   env=env, cwd=self.root, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                   bufsize=1)
        self.read("HLWM_READY")
        self.wait_for(lambda: len(self.started()) == 1)
        return self.status()[0]

    def read(self, prefix):
        until = time.monotonic() + 10
        while time.monotonic() < until:
            ready, _, _ = select.select([self.vm.stdout], [], [], 0.1)
            if not ready:
                continue
            line = self.vm.stdout.readline().rstrip()
            self.output.append(line)
            if line.startswith(prefix):
                return line
            if self.vm.poll() is not None:
                break
        self.fail(f"no {prefix}: " + "\n".join(self.output))

    def command(self, command, prefix="HLWM_OK"):
        self.vm.stdin.write(command + "\n")
        self.vm.stdin.flush()
        return self.read(prefix)

    def status(self):
        line = self.command("status", "HLWM_STATUS").split()
        return (int(line[1]) if line[1].isdigit() else None,
                int(line[2]), line[3] == "true")

    def started(self):
        path = self.root / "processes.jsonl"
        if not path.exists():
            return []
        return [row["pid"] for line in path.read_text().splitlines()
                if (row := json.loads(line))["kind"] == "start"]

    def wait_for(self, predicate, seconds=8):
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            if predicate():
                return
            time.sleep(0.02)
        self.fail("condition timed out; processes=" + str(self.started()) + "; output=" + str(self.output))

    def test_normal_stop_terminates_listener_that_ignores_stdin_eof(self):
        child = self.start_vm()
        self.assertTrue(live(child))
        self.command("stop_owner")
        self.wait_for(lambda: not live(child))
        self.assertEqual([child], self.started())

    def test_standalone_starts_erlexec_with_missing_shell(self):
        child = self.start_vm(missing_shell=True)
        self.assertTrue(live(child))
        self.command("strict_start_check")
        self.command("stop_owner")
        self.wait_for(lambda: not live(child))

    def test_killed_owner_escalates_for_listener_ignoring_sigterm(self):
        child = self.start_vm(ignore_term=True)
        self.command("kill_owner")
        self.wait_for(lambda: not live(child))
        self.command("start_owner")
        self.wait_for(lambda: len(self.started()) == 2)
        replacement = self.status()[0]
        self.assertNotEqual(child, replacement)
        self.assertEqual([replacement], [p for p in self.started() if live(p)])

    def test_abrupt_vm_death_cleans_listener_without_erlang_terminate(self):
        child = self.start_vm(ignore_term=True)
        self.vm.kill()
        self.vm.wait(timeout=5)
        self.wait_for(lambda: not live(child))

    def test_repeated_owner_restarts_do_not_accumulate_listeners(self):
        child = self.start_vm()
        for count in range(2, 7):
            self.command("kill_owner")
            self.wait_for(lambda: not live(child))
            self.command("start_owner")
            self.wait_for(lambda: len(self.started()) == count)
            child = self.status()[0]
            self.assertEqual([child], [p for p in self.started() if live(p)])

    def test_child_exit_restarts_once_and_transports_real_stdout(self):
        child = self.start_vm()
        (self.root / f"emit-{child}").write_bytes(b"fixture_event\talpha\n")
        self.wait_for(lambda: self.command("events", "HLWM_EVENTS") == "HLWM_EVENTS 1")
        (self.root / f"exit-{child}").touch()
        self.wait_for(lambda: len(self.started()) == 2)
        replacement = self.status()[0]
        self.assertNotEqual(child, replacement)
        time.sleep(0.4)
        self.assertEqual(2, len(self.started()))
        self.assertEqual([replacement], [p for p in self.started() if live(p)])

    def test_legacy_subscriber_reuses_shared_listener_and_detaches(self):
        child = self.start_vm()
        self.command("legacy_start")
        self.wait_for(lambda: self.status()[1] == 1)
        self.assertEqual([child], self.started())
        self.command("legacy_stop")
        self.wait_for(lambda: self.status()[1] == 0)
        self.assertEqual(child, self.status()[0])
        self.assertTrue(live(child))

    def test_dead_subscriber_is_removed_without_restarting_listener(self):
        child = self.start_vm()
        self.command("subscriber_start")
        self.assertEqual(1, self.status()[1])
        self.command("subscriber_kill")
        self.wait_for(lambda: self.status()[1] == 0)
        self.assertEqual([child], self.started())

    def test_legacy_subscriber_reconnects_after_source_death(self):
        child = self.start_vm()
        self.command("legacy_start")
        self.command("kill_owner")
        self.wait_for(lambda: not live(child))
        self.wait_for(lambda: len(self.started()) == 2)
        replacement = self.status()[0]
        self.wait_for(lambda: self.status()[1] == 1)
        (self.root / f"emit-{replacement}").write_bytes(b"fixture_event\tlegacy\n")
        self.wait_for(lambda: self.command("legacy_events", "HLWM_LEGACY_EVENTS") == "HLWM_LEGACY_EVENTS 1")
        self.assertEqual([replacement], [p for p in self.started() if live(p)])

    def test_supervised_creation_restart_and_shutdown_own_listener(self):
        child = self.start_vm(supervisor="supervised")
        self.assertEqual("HLWM_SUPERVISED true", self.command("supervisor_check", "HLWM_SUPERVISED"))
        self.command("strict_start_check")
        self.command("kill_owner")
        self.wait_for(lambda: not live(child))
        self.wait_for(lambda: len(self.started()) == 2)
        replacement = self.status()[0]
        self.assertEqual("HLWM_SUPERVISED true", self.command("supervisor_check", "HLWM_SUPERVISED"))
        self.command("stop_supervisor")
        self.wait_for(lambda: not live(replacement))
        self.assertFalse([p for p in self.started() if live(p)])

    def test_supervisor_boot_gap_does_not_create_standalone_owner(self):
        child = self.start_vm(supervisor="boot_gap")
        self.assertEqual("HLWM_SUPERVISED true", self.command("supervisor_check", "HLWM_SUPERVISED"))
        self.assertEqual([child], self.started())
        self.command("stop_supervisor")
        self.wait_for(lambda: not live(child))

    def test_child_exit_flushes_final_unterminated_event(self):
        child = self.start_vm()
        (self.root / f"emit-{child}").write_bytes(b"fixture_event\tpartial")
        (self.root / f"exit-{child}").touch()
        self.wait_for(lambda: len(self.started()) == 2)
        self.wait_for(lambda: self.command("events", "HLWM_EVENTS") == "HLWM_EVENTS 1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
