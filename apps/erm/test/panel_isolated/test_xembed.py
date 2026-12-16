"""Run only in an isolated X server. These tests acquire its tray selection."""
import os
from pathlib import Path
import subprocess
import sys
import time
import unittest


CLIENT = """
import gi
gi.require_version('Gtk', '3.0')
from gi.repository import Gtk
icon = Gtk.StatusIcon.new_from_icon_name('dialog-warning')
icon.set_visible(True)
Gtk.main()
"""


@unittest.skipUnless(os.environ.get("ERM_PANEL_TEST_SESSION") == "1" and os.getenv("DISPLAY"),
                     "requires a private X11 display and ERM_PANEL_TEST_SESSION=1")
class XEmbedTests(unittest.TestCase):
    def setUp(self):
        sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv/herbstluftwm/panel"))
        self.addCleanup(sys.path.pop, 0)
        import xembed
        self.x = xembed
        self.window = xembed.Gtk.Window()
        self.addCleanup(self.window.destroy)
        self.box = xembed.Gtk.Box()
        self.window.add(self.box)
        self.window.show_all()

    def tray(self):
        tray = self.x.XTray(self.box, 22)
        self.addCleanup(tray.close)
        return tray

    def until(self, predicate):
        context = self.x.GLib.MainContext.default()
        end = time.monotonic() + 3
        while not predicate():
            self.assertLess(time.monotonic(), end, "tray event timed out")
            context.iteration(False)
            time.sleep(.002)

    def test_external_client_survives_restart_and_unplugs_cleanly(self):
        tray = self.tray()
        with subprocess.Popen([sys.executable, "-Wignore::DeprecationWarning", "-c", CLIENT]) as client:
            try:
                self.until(lambda: len(tray.icons) == 1)
                xid, socket = next(iter(tray.icons.items()))
                self.assertEqual(socket.get_plug_window().get_xid(), xid)
                self.until(lambda: socket.get_allocated_width() == 22)
                tray._dock(xid)
                self.assertEqual(self.box.get_children(), [socket])
                tray.close()
                self.assertFalse(self.box.get_children())
                tray = self.tray()
                self.until(lambda: len(tray.icons) == 1)
                self.assertIsNone(client.poll())
            finally:
                client.terminate()
        self.until(lambda: not tray.icons)
        self.assertFalse(self.box.get_children())

    def test_no_stealing_and_no_docking_stale_or_ordinary_windows(self):
        tray = self.tray()
        owner = tray.manager.get_window().get_xid()
        rival = self.tray()
        self.assertIsNone(rival.manager)
        self.assertEqual(self.x._owner(tray.conn, tray.selection), owner)
        rival.close()
        tray._dock(0xffffffff)
        tray._dock(self.window.get_window().get_xid())
        self.assertFalse(tray.icons)
        tray.close()
        self.assertFalse(self.x._owner(tray.conn, tray.selection))

    def test_yield_to_another_client_and_recover_when_it_leaves(self):
        tray = self.tray()
        other = self.x.Gdk.Display.open(tray.display.get_name())
        self.addCleanup(other.close)
        manager = self.x.Gtk.Invisible.new_for_screen(other.get_default_screen())
        self.addCleanup(manager.destroy)
        xid = manager.get_window().get_xid()
        conn = self.x._display(self.x._pointer(other.__gpointer__, None))
        self.x._set_owner(conn, tray.selection, xid, 0)
        other.sync()
        self.until(lambda: tray.manager is None)
        self.assertEqual(self.x._owner(tray.conn, tray.selection), xid)
        manager.destroy()
        other.sync()
        context = self.x.GLib.MainContext.default()
        context.find_source_by_id(tray.retry).set_ready_time(0)
        self.until(lambda: tray.manager is not None)
        self.assertEqual(self.x._owner(tray.conn, tray.selection), tray.manager.get_window().get_xid())
