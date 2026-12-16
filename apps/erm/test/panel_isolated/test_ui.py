"""Interact with the dock on an isolated Xvfb display using real XTest events."""
import ctypes
from datetime import datetime, timezone
import os
from pathlib import Path
import sys
import time
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv/herbstluftwm/panel"))


@unittest.skipUnless(os.environ.get("ERM_PANEL_TEST_SESSION") == "1" and os.getenv("DISPLAY"),
                     "requires an isolated X server")
class InterfaceTest(unittest.TestCase):
    def test_preview_search_keyboard_dismissal_and_overflow(self):
        from main import (Gdk, GLib, Gtk, BASE, Bar, History, Properties, Snapshot,
                          ActivityView, WorldView, Monitor, all_locations, locations)
        from desktop import tag_list
        from unittest.mock import patch
        lib = ctypes.CDLL("libXtst.so.6")
        display = Gdk.Display.get_default()
        conn = ctypes.c_void_p(hash(display.get_xdisplay()))
        style = Gtk.CssProvider()
        style.load_from_path(str(BASE / "panel.css"))
        screen = Gdk.Screen.get_default()
        Gtk.StyleContext.add_provider_for_screen(screen, style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        self.addCleanup(Gtk.StyleContext.remove_provider_for_screen, screen, style)

        def pump(seconds=.1):
            limit = time.monotonic() + seconds
            while time.monotonic() < limit:
                GLib.MainContext.default().iteration(False)
                time.sleep(.002)

        def motion(widget):
            x, y = widget.translate_coordinates(bar, 0, 0)
            lib.XTestFakeMotionEvent(conn, -1, x + widget.get_allocated_width() // 2, y + 12, 0)
            display.flush()
            pump()

        def key(name):
            k = Gdk.Keymap.get_for_display(display).get_entries_for_keyval(Gdk.keyval_from_name(name))
            for pressed in (1, 0):
                lib.XTestFakeKeyEvent(conn, k.keys[0].keycode, pressed, 0)
            display.flush()
            pump(.04)

        def click():
            for pressed in (1, 0):
                lib.XTestFakeButtonEvent(conn, 1, pressed, 0)
            display.flush()
            pump()

        app = SimpleNamespace(standalone=False, edge="top", height=38, bars=[],
                              props=Properties(display), history=History(), sample=Snapshot(),
                              pins=locations(["Asia/Kolkata", "Australia/Sydney"]),
                              abroad=[], zones=all_locations())
        app.history.push(app.sample)
        bar = Bar(app, True)
        self.addCleanup(bar.destroy)
        app.bars.append(bar)
        bar.place(Monitor(0, 0, 0, 1280, 720))
        bar.update_tags(tag_list("#1\t:two words\t!3"), "Editor")
        for i in range(22):
            item = Gtk.Button.new_with_label(str(i))
            bar.items.pack_start(item, False, False, 0)
            item.show()
        pump(.25)
        self.assertEqual(tuple(bar.get_size()), (1280, 38))
        self.assertTrue(bar.right.get_visible())
        motion(bar.right)
        click()
        self.assertGreater(bar.viewport.get_hadjustment().get_value(), 0)
        with patch("main.launch") as start:
            motion(bar.tag_box.get_children()[1])
            click()
            self.assertEqual(start.call_args[0][0][-1], "two words")
        motion(bar.clock)
        pump(.44)
        self.assertIsInstance(bar.content, WorldView)
        self.assertFalse(bar.flyout.pinned)
        self.assertEqual(len(bar.content.model), len(app.zones))
        motion(bar.logo)
        pump(.45)
        self.assertIsNone(bar.flyout)
        motion(bar.clock)
        click()
        self.assertTrue(bar.flyout.pinned)
        for char in "kolkata":
            key(char)
        pump(.22)
        self.assertEqual([x[0] for x in bar.content.model], ["Asia/Kolkata"])
        bar.content.update(datetime(2026, 1, 1, 21, 30, tzinfo=timezone.utc))
        self.assertEqual(bar.content.model[0][3], "03:00")
        key("Escape")
        self.assertIsNone(bar.flyout)
        motion(bar.status)
        click()
        self.assertIsInstance(bar.content, ActivityView)
        self.assertTrue(bar.flyout.pinned)
        key("Escape")
        self.assertIsNone(bar.flyout)
        for item in bar.items.get_children():
            item.destroy()
        pump(.22)
        self.assertFalse(bar.right.get_visible())
        bar.place(Monitor(0, 0, 0, 360, 640))
        pump(.2)
        self.assertTrue(bar.compact.get_visible())
        self.assertEqual(tuple(bar.get_size()), (360, 38))
