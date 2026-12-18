"""Exercise render paths without X, network or a user's desktop directory."""
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import cairo
from gi.repository import GLib
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv" / "desk"))

import art
from main import Desk, background, metrics, primary_index, settings_use_desktop


class DesktopLayout(unittest.TestCase):
    def test_hlwm_primary_follows_physical_geometry(self):
        # GDK order differs from the WM, including a portrait monitor.
        rects = ["0 0 1920 1080", "4480 0 1080 1920", "1920 0 2560 1440", "5560 0 1920 1080"]
        self.assertEqual(primary_index(rects, 0, "1920 0 2560 1440"), 2)
        self.assertEqual(primary_index(rects, 2, "4480 0 1080 1920"), 1)
        self.assertEqual(primary_index(rects, 1, None), 1)
        self.assertEqual(primary_index(rects, 7, "disconnected"), 0)

    @patch("main.hc")
    def test_settings_respect_wm_and_opt_out(self, hc):
        self.assertFalse(settings_use_desktop(False))
        hc.assert_not_called()
        hc.return_value = "on"
        self.assertTrue(settings_use_desktop(True))
        hc.return_value = "off"
        self.assertFalse(settings_use_desktop(True))
        with patch.dict("os.environ", ERM_DESK="on"):
            hc.side_effect = [None, "/opt/erm-user/lib/erm-0.1.0/priv/herbstluftwm"]
            self.assertTrue(settings_use_desktop(True))

    @patch("main.hc", return_value="")
    def test_active_only_after_all_windows_map(self, hc):
        a, b = Mock(), Mock()
        a.get_window.return_value.get_xid.return_value = 17
        b.get_window.return_value.get_xid.return_value = 33
        a.get_mapped.return_value = True
        b.get_mapped.return_value = False
        owner = Mock(hlwm=True, preview=False, published=None, surfaces=[a, b])
        Desk.publish_windows(owner)
        hc.assert_not_called()
        b.get_mapped.return_value = True
        Desk.publish_windows(owner)
        Desk.publish_windows(owner)
        hc.assert_called_once_with("chain", ",", "setenv", "ERM_DESK_WINDOWS", "0x11 0x21",
                                   ",", "setenv", "ERM_DESK_ACTIVE", "1")
        Desk.unpublish_windows(owner)
        self.assertIsNone(owner.published)
        hc.reset_mock()
        owner.preview = True
        Desk.publish_windows(owner)
        hc.assert_not_called()

    def test_portrait_and_landscape(self):
        for w, h in [(320, 568), (360, 720), (390, 844), (540, 960),
                     (720, 360), (800, 480), (1280, 720), (1920, 1080)]:
            vertical, small, pad, rail, cols, rows, tap = metrics(w, h, 54, False)
            self.assertGreaterEqual(min(rows, cols), 1)
            self.assertEqual(vertical, w < 580)
            self.assertEqual(tap, small)
            self.assertLessEqual(cols * (82 if small else 101) + 2*pad +
                                 (0 if vertical else rail+pad), w)
            if h < 500:
                self.assertTrue(small)
            self.assertTrue(metrics(w, h, 0, True)[-1])

    def test_themes(self):
        for width, height in [(320, 568), (740, 360), (1024, 640)]:
            for theme in ["night", "dawn", "dusk"]:
                surface = background(width, height, theme, None, False)
                self.assertEqual((surface.get_width(), surface.get_height()), (width, height))
                self.assertNotEqual(surface.get_data()[:3], surface.get_data()[-4:-1])
                cr = cairo.Context(surface)
                for key in ["home", "documents", "downloads", "trash", "folder", "weather"]:
                    art.draw(cr, key, 44)
                for frame in range(21):
                    art.cat(cr, frame)

    def test_local_backgrounds(self):
        with tempfile.TemporaryDirectory() as tmp:
            picture = Path(tmp) / "A & B.png"
            picture.write_bytes(b"invalid")
            with self.assertRaises((ValueError, TypeError, GLib.Error)):
                background(100, 200, "dusk", str(picture), False)
            source = cairo.ImageSurface(cairo.FORMAT_RGB24, 80, 40)
            cr = cairo.Context(source)
            cr.set_source_rgb(1, 0, 0)
            cr.paint()
            source.write_to_png(str(picture))
            cover = background(100, 200, "dusk", str(picture), False)
            fit = background(100, 200, "dusk", str(picture), True)
            # RGB24 uses four native-endian bytes with an unspecified high byte.
            def rgb(surface, offset):
                return int.from_bytes(surface.get_data()[offset:offset+4], sys.byteorder) & 0xffffff
            self.assertEqual(rgb(cover, 0), 0xff0000)
            self.assertNotEqual(rgb(fit, 0), 0xff0000)
            self.assertEqual(rgb(fit, 40200), 0xff0000)
