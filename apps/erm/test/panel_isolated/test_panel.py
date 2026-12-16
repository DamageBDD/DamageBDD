"""Geometry, time zones and full X11 session tests for the packaged panel."""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

HLWM = Path(__file__).resolve().parents[2] / "priv/herbstluftwm"
PANEL = HLWM / "panel"
sys.path.insert(0, str(PANEL))
import desktop
from world import all_locations, locations, times


class PanelModelTest(unittest.TestCase):
    def test_root_relative_struts_and_inclusive_spans(self):
        monitor = desktop.Monitor(1, 1920, 80, 2560, 1440)
        top = monitor.dock("top", 38)
        bottom = monitor.dock("bottom", 38)
        self.assertEqual(top, (1920, 80, 2560, 38))
        self.assertEqual(bottom, (1920, 1482, 2560, 38))
        self.assertEqual(desktop.struts(top, "top", 1920),
                         [0, 0, 118, 0, 0, 0, 0, 0, 1920, 4479, 0, 0])
        self.assertEqual(desktop.struts(bottom, "bottom", 1920),
                         [0, 0, 0, 438, 0, 0, 0, 0, 0, 0, 1920, 4479])

    def test_status_title_and_names_are_data(self):
        def hc(*args):
            if args == ("list_monitors",):
                return '0: 1920x1080+0+0 with tag "one two"\n2: 900x1600+1920+0 with tag "3"'
            mark = args[args.index("echo") + 1]
            return mark.join(["\t#one two\t!3\t", "\n%one two\t+3\t", "\n<x>\tA\nB"])
        with patch.object(desktop, "hc", hc):
            screens, tags, title = desktop.snapshot()
        self.assertEqual([s.number for s in screens], [0, 2])
        self.assertEqual(tags[0], (("#", "one two"), ("!", "3")))
        self.assertEqual(tags[2][0][0], "%")
        self.assertEqual(title, "<x> A B")
        self.assertNotEqual(desktop.select_tag(0, ",")[2], ",")
        self.assertEqual(desktop.select_tag(2, "$(ignored) space")[-1], "$(ignored) space")

    def test_real_offsets_dst_and_rollover(self):
        zones = locations(["Australia/Sydney", "Asia/Kathmandu", "America/New_York",
                           "../bad", "Australia/Sydney", "Nowhere/Nothing"])
        self.assertEqual(len(zones), 3)
        def rows(month):
            instant = datetime(2026, month, 16, 0, 5, tzinfo=timezone.utc)
            return list(times(zones, instant))
        self.assertEqual(rows(12)[0][1:4], ("UTC+11:00", "Wed", "11:05"))
        self.assertEqual(rows(6)[0][1:4], ("UTC+10:00", "Tue", "10:05"))
        self.assertEqual(rows(12)[1][1:4], ("UTC+05:45", "Wed", "05:50"))
        self.assertEqual(rows(12)[2][1:4], ("UTC−05:00", "Tue", "19:05"))
        self.assertTrue(set(zones).issubset(all_locations()))

    def test_disabled_mode_never_pads_or_runs_tray(self):
        script = """set -eu
exists() { return 1; }
hc() { echo "$@"; }
run_once() { echo "external $@"; }
PLATFORM=desktop
ERM_PANEL=off
source "$1"
"""
        result = subprocess.check_output(["bash", "-c", script, "_", HLWM / "conf.d/80-session.sh"],
                                         text=True)
        self.assertEqual(result.strip(), "emit_hook quit_panel")


def until(check, timeout=5):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(.045)
    raise AssertionError(f"Timed out waiting for {check}")


# A recorded herbstclient, but real GTK, X11 properties, lock and hook pipe.
CLIENT = r"""
import os, pathlib, sys, time
dir = pathlib.Path(os.environ["XDG_RUNTIME_DIR"])
args = sys.argv[1:]
if args == ["--idle", "--print0"]:
    with (dir / "idle").open("a") as output:
        print(os.getpid(), file=output)
    with (dir / "hooks").open("rb") as stream:
        while True:
            data = stream.read(4096)
            if data:
                os.write(1, data)
            time.sleep(.02)
elif args == ["-n", "list_monitors"]:
    print((dir / "monitors").read_text())
elif args[:2] == ["-n", "chain"]:
    for i, a in enumerate(args):
        if a == "echo":
            print("\t#1\t:2\t.3\t-4\t!5\t" + args[i + 1])
    print("Example window")
else:
    sys.exit(1)
"""

PRIVATE = os.getenv("ERM_PANEL_TEST_SESSION") == "1" and os.getenv("DISPLAY")


@unittest.skipUnless(PRIVATE, "requires a private X server")
class DockTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.env = dict(os.environ, XDG_RUNTIME_DIR=tmp.name, HLWM_CONFIG=str(HLWM),
                        PATH=tmp.name + os.pathsep + os.environ["PATH"], GDK_SCALE="1")
        self.log = (self.base / "log").open("w+")
        self.addCleanup(self.log.close)
        self.hooks = self.base / "hooks"
        self.hooks.touch()
        self.monitors = self.base / "monitors"
        self.monitors.write_text("0: 800x600+0+0 with tag 1\n1: 640x720+800+0 with tag 2")
        client = self.base / "herbstclient"
        client.write_text("#!/usr/bin/python3\n" + CLIENT)
        client.chmod(0o755)
        info = subprocess.check_output(["xwininfo", "-root"], text=True)
        self.root_height = int(re.search(r"Height: (\d+)", info)[1])
        self.addCleanup(self.send, "quit_panel")

    def send(self, data):
        with self.hooks.open("ab") as stream:
            stream.write(data.encode() + b"\0")

    def windows(self):
        tree = subprocess.check_output(["xwininfo", "-root", "-tree"], text=True)
        return re.findall(r'(0x[0-9a-f]+) "ERM Panel".*? (\d+x\d+\+\d+\+\d+)', tree)

    def check_dock(self, xid, expected):
        props = subprocess.check_output(["xprop", "-id", xid, "_NET_WM_WINDOW_TYPE",
                                         "_NET_WM_STATE", "_NET_WM_STRUT",
                                         "_NET_WM_STRUT_PARTIAL"], text=True)
        for flag in ("WINDOW_TYPE_DOCK", "STATE_SKIP_TASKBAR", "STATE_SKIP_PAGER", "STATE_ABOVE"):
            self.assertIn("_NET_WM_" + flag, props)
        for key, values in [("STRUT", expected[:4]), ("STRUT_PARTIAL", expected)]:
            self.assertIn(f"_NET_WM_{key}(CARDINAL) = " + ", ".join(map(str, values)), props)

    def session(self, edge):
        script = """
exists() { return 1; }
hc() { [[ $* == "emit_hook quit_panel" ]] || exit 2; }
run_once() { exit 3; }
monitor_ids=(0 1)
PLATFORM=desktop
ERM_PANEL_EDGE=$1
ERM_PANEL_HEIGHT=42
source "$HLWM_CONFIG/conf.d/80-session.sh"
wait
"""
        process = subprocess.Popen(["bash", "-c", script, "erm-test", edge], env=self.env,
                                   stdout=self.log, stderr=self.log)
        self.addCleanup(self.reap, process)
        self.addCleanup(self.send, "quit_panel")
        return process

    def reap(self, proc):
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()

    def test_session_hotplug_reload_and_both_edges(self):
        for edge in ("top", "bottom"):
            self.hooks.write_bytes(b"")
            process = self.session(edge)
            # XQueryTree includes unmapped windows. Wait for GTK to publish
            # both final geometries before checking the actual properties.
            def ready():
                docks = self.windows()
                if len(docks) == 2 and all("x42+" in geometry for _, geometry in docks):
                    return docks
            for xid, geometry in until(ready):
                screen = 0 if geometry.startswith("800x") else 1
                rect = [(0, 0, 800, 600), (800, 0, 640, 720)][screen]
                m = desktop.Monitor(screen, *rect)
                x, y, w, h = dock = m.dock(edge, 42)
                self.assertEqual(geometry, f"{w}x{h}+{x}+{y}")
                self.check_dock(xid, desktop.struts(dock, edge, self.root_height))
            self.monitors.write_text("0: 1440x720+0+0 with tag 1")
            self.send("window_title_changed\t0x4\ntitle\nreload")
            self.send("tag_changed\t1\t0")
            until(lambda: len(self.windows()) == 1 and "1440x42" in self.windows()[0][1])
            self.send("reload")
            self.assertEqual(process.wait(timeout=4), 0)
            until(lambda: not self.windows())
            self.monitors.write_text("0: 800x600+0+0 with tag 1\n1: 640x720+800+0 with tag 2")
        self.assertEqual(len((self.base / "idle").read_text().splitlines()), 2)
        self.log.seek(0)
        self.assertNotIn("Traceback", self.log.read())

    @unittest.skipUnless(shutil.which("herbstluftwm") and shutil.which("herbstclient"),
                         "real herbstluftwm not installed")
    def test_native_wm_releases_padding(self):
        # Called under a private xvfb-run only. Use the real WM and herbstclient.
        wm = subprocess.Popen(["herbstluftwm", "--autostart", "/bin/true"],
                              stdout=self.log, stderr=self.log)
        self.addCleanup(self.reap, wm)
        self.addCleanup(wm.terminate)

        def hc(*args):
            return subprocess.run(["herbstclient", *args], capture_output=True,
                                  timeout=2, text=True).stdout.split()

        until(lambda: hc("list_monitors"))
        hc("set", "auto_detect_panels", "true")
        for edge, expect in [("top", ["38", "0", "0", "0"]), ("bottom", ["0", "0", "38", "0"])]:
            proc = subprocess.Popen([sys.executable, "-B", PANEL / "main.py", "--edge", edge],
                                    stdout=self.log, stderr=self.log)
            self.addCleanup(self.reap, proc)
            self.addCleanup(proc.terminate)
            until(lambda: hc("list_padding", "0") == expect)
            self.assertEqual(hc("get_attr", "panels.count"), ["1"])
            hc("emit_hook", "quit_panel")
            self.assertEqual(proc.wait(timeout=4), 0)
            until(lambda: hc("list_padding", "0") == ["0"] * 4)


if __name__ == "__main__":
    unittest.main()
