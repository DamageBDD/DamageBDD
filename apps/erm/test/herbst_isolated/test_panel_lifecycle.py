#!/usr/bin/env python3
"""Panel ownership regressions with fake HC/dzen; no desktop or X server used."""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

PANEL = Path(__file__).resolve().parents[2] / "priv" / "herbstluftwm" / "panel.sh"
PROGRAM = r'''
import json, os, pathlib, signal, sys, time
kind = pathlib.Path(sys.argv[0]).name
root = pathlib.Path(os.environ['PANEL_TEST_ROOT'])
if kind == 'herbstclient' and '--idle' not in sys.argv:
    command = sys.argv[1:]
    if command[:1] == ['monitor_rect']:
        print('0 0 1920 1080')
    elif command[:1] == ['tag_status']:
        print('#1\t:2\t.3')
    elif command[:1] == ['attr']:
        print('Fixture application')
    elif command[:1] == ['emit_hook']:
        with (root / 'hooks').open('a') as stream:
            stream.write('\t'.join(command[1:]) + '\n')
    sys.exit(0)
kind = 'idle' if kind == 'herbstclient' else 'dzen'
with (root / 'children').open('a') as stream:
    stream.write(json.dumps({'kind': kind, 'pid': os.getpid(), 'ppid': os.getppid(),
                             'argv': sys.argv[1:]}) + '\n')
if os.environ.get('PANEL_TEST_IGNORE_TERM') == '1':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
if kind == 'idle':
    with (root / 'hooks').open() as hooks:
        hooks.seek(0, 2)
        print('panel_ready', flush=True)
        while True:
            line = hooks.readline()
            if line:
                try:
                    print(line, end='', flush=True)
                except BrokenPipeError:
                    if os.environ.get('PANEL_TEST_IGNORE_TERM') != '1':
                        sys.exit(0)
            else:
                time.sleep(0.01)
else:
    if os.environ.get('PANEL_TEST_DZEN_FAIL') == '1':
        sys.exit(1)
    for line in sys.stdin:
        with (root / 'rendered').open('a') as stream:
            stream.write(line)
    if os.environ.get('PANEL_TEST_IGNORE_TERM') == '1':
        while True:
            time.sleep(0.05)
'''


def alive(pid):
    try:
        # Exited children may briefly be zombies while their owner reaps them.
        status = Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()[0]
        return status not in ("Z", "X")
    except FileNotFoundError:
        return False


class PanelLifecycleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm panel ")
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.runtime = self.root / "runtime"
        self.runtime.mkdir(mode=0o700)
        (self.root / "hooks").touch()
        for name in ("bash", "env", "tr", "hostname", "uname", "timeout", "flock",
                     "mkdir", "chmod", "date", "ls", "head", "cat", "sleep", "awk"):
            (self.bin / name).symlink_to(shutil.which(name))
        for name in ("herbstclient", "dzen2"):
            path = self.bin / name
            path.write_text("#!" + sys.executable + "\n" + PROGRAM)
            path.chmod(0o755)
        for name, code in (("pgrep", "exit 1"), ("nmcli", "exit 0")):
            path = self.bin / name
            path.write_text("#!/bin/sh\n" + code + "\n")
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.bin), HOME=str(self.root),
                        XDG_RUNTIME_DIR=str(self.runtime), DISPLAY=":77",
                        ERM_HLWM_PLATFORM="desktop", PANEL_TEST_ROOT=str(self.root))
        self.panels = []
        self.errors = (self.root / "stderr").open("w+")

    def tearDown(self):
        # Each test-created panel has its own group solely for failure cleanup.
        # Production code is explicitly forbidden from killing inherited groups.
        for process in self.panels:
            try: os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError: pass
            process.wait(timeout=3)
        self.errors.close()
        self.tmp.cleanup()

    def start(self, monitor="0", **env):
        process = subprocess.Popen([str(PANEL), monitor], env=dict(self.env, **env),
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                   stderr=self.errors, start_new_session=True)
        self.panels.append(process)
        return process

    def records(self):
        path = self.root / "children"
        if not path.exists(): return []
        return [json.loads(line) for line in path.read_text().splitlines() if line]

    def children(self, process):
        return [row for row in self.records() if row["ppid"] == process.pid]

    def wait_for(self, condition, timeout=4):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if condition(): return
            time.sleep(0.02)
        self.errors.flush()
        self.fail("condition timed out; panel stderr: " + (self.root / "stderr").read_text())

    def ready(self, process):
        self.wait_for(lambda: len(self.children(process)) == 2)
        self.wait_for(lambda: (self.root / "rendered").exists())
        self.assertIsNone(process.poll())
        return self.children(process)

    def emit(self, *args):
        with (self.root / "hooks").open("a") as stream:
            stream.write("\t".join(args) + "\n")

    def assert_stopped(self, process, timeout=4):
        self.wait_for(lambda: process.poll() is not None, timeout)
        for child in self.children(process):
            self.assertFalse(alive(child["pid"]), child)
            # The owner must wait(), not merely leave terminated zombies behind.
            self.assertFalse(Path(f'/proc/{child["pid"]}').exists(), child)

    def test_direct_children_and_appearance_preserved(self):
        process = self.start()
        children = self.ready(process)
        self.assertEqual({"idle", "dzen"}, {row["kind"] for row in children})
        dzen = next(row for row in children if row["kind"] == "dzen")
        self.assertEqual(["-dock", "-ta", "l", "-x", "0", "-y", "0", "-w", "1920",
                          "-h", "28", "-fn", "Noto Sans:bold:size=9", "-bg", "#111418",
                          "-fg", "#D7DDE4"], dzen["argv"])
        rendered = (self.root / "rendered").read_text()
        self.assertIn("ERM / herbstluftwm", rendered)
        self.assertIn("^bg(#365C1F)", rendered)
        for child in children:
            targets = []
            for fd in Path(f'/proc/{child["pid"]}/fd').iterdir():
                try: targets.append(os.readlink(fd))
                except FileNotFoundError: pass
            self.assertFalse(any("panel-0.lock" in target for target in targets), targets)

    def test_global_quit_stops_removed_monitor(self):
        process = self.start("3")
        self.ready(process)
        self.emit("quit_panel")
        self.assert_stopped(process)

    def test_reload_stops_all_monitors(self):
        first = self.start("0")
        self.ready(first)
        second = self.start("1")
        self.ready(second)
        self.emit("reload")
        self.assert_stopped(first)
        self.assert_stopped(second)

    def test_targeted_quit_keeps_other_monitor_running(self):
        first = self.start("0")
        self.ready(first)
        second = self.start("1")
        self.ready(second)
        self.emit("quit_panel", "0")
        self.assert_stopped(first)
        self.assertIsNone(second.poll())
        self.assertTrue(all(alive(row["pid"]) for row in self.children(second)))

    def test_parent_term_cleans_children_without_next_hook(self):
        process = self.start()
        self.ready(process)
        process.terminate()
        self.assert_stopped(process)
        self.assertEqual(143, process.returncode)

    def test_dzen_crash_cleans_listener_while_desktop_is_idle(self):
        process = self.start()
        children = self.ready(process)
        dzen = next(row["pid"] for row in children if row["kind"] == "dzen")
        os.kill(dzen, signal.SIGKILL)
        self.assert_stopped(process)

    def test_hook_eof_cleans_dzen(self):
        process = self.start()
        children = self.ready(process)
        listener = next(row["pid"] for row in children if row["kind"] == "idle")
        os.kill(listener, signal.SIGKILL)
        self.assert_stopped(process)

    def test_failed_dzen_start_does_not_leave_listener(self):
        process = self.start(PANEL_TEST_DZEN_FAIL="1")
        self.assert_stopped(process)
        self.assertTrue(any(row["kind"] == "idle" for row in self.children(process)))

    def test_stubborn_children_are_killed_and_reaped_within_bound(self):
        process = self.start(PANEL_TEST_IGNORE_TERM="1")
        self.ready(process)
        started = time.monotonic()
        process.terminate()
        self.assert_stopped(process, timeout=3)
        self.assertLess(time.monotonic() - started, 2.5)

    def test_replacements_do_not_accumulate_old_children(self):
        previous = self.start()
        self.ready(previous)
        for _ in range(3):
            current = self.start()
            self.ready(current)
            self.assert_stopped(previous)
            self.assertEqual(1, sum(row["kind"] == "idle" and alive(row["pid"])
                                    for row in self.records()))
            previous = current

    def test_concurrent_start_keeps_single_listener(self):
        first = self.start()
        second = self.start()
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            active = [row for row in self.records() if row["kind"] == "idle" and alive(row["pid"])]
            self.assertLessEqual(len(active), 1, active)
            if len(active) == 1 and (first.poll() is not None or second.poll() is not None):
                break
            time.sleep(0.02)
        self.assertEqual(1, sum(p.poll() is None for p in (first, second)))
        self.assertEqual(1, sum(row["kind"] == "idle" and alive(row["pid"])
                                for row in self.records()))

    def test_display_screen_alias_shares_monitor_lock(self):
        previous = self.start(DISPLAY=":77.0")
        self.ready(previous)
        current = self.start(DISPLAY=":77")
        self.ready(current)
        self.assert_stopped(previous)
        locks = list(self.runtime.glob("herbstluftwm-panels-*/panel-0.lock"))
        self.assertEqual(1, len(locks))

    def test_owned_existing_state_directory_becomes_private(self):
        state_dir = self.runtime / "herbstluftwm-panels-_77"
        state_dir.mkdir()
        state_dir.chmod(0o777)
        process = self.start()
        self.ready(process)
        self.assertEqual(0o700, state_dir.stat().st_mode & 0o777)

    def test_symlink_state_directory_rejected_before_subscribing(self):
        outside = self.root / "outside"
        outside.mkdir()
        (self.runtime / "herbstluftwm-panels-_77").symlink_to(outside)
        process = self.start()
        self.wait_for(lambda: process.poll() is not None)
        self.assertEqual(1, process.returncode)
        self.assertEqual([], self.children(process))


if __name__ == "__main__": unittest.main()
