"""Offline XDG tests. All file changes, including Trash, use a temporary home."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

DESK = Path(__file__).resolve().parents[2] / "priv" / "desk"
sys.path.insert(0, str(DESK))
import files
from gi.repository import Gio, GLib

ENTRY = ("[Desktop Entry]\nType=Application\nName=Example\nName[fr]=Exemple\n"
         "Exec=/bin/true %U\nIcon=utilities-terminal\n")


class DesktopFiles(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.folder = self.root / "Bureau"

    def test_missing_and_disabled_desktop(self):
        for folder in [None, self.folder]:
            self.assertEqual(files.scan(folder), [])
        self.assertFalse(self.folder.exists())
        with self.assertRaises(ValueError):
            files.create_folder(None, "unsafe")
        with patch.object(GLib, "get_user_special_dir", return_value=str(Path.home()) + "/"):
            self.assertIsNone(files.desktop_dir())

    def test_create_rename_and_collisions(self):
        for bad in ["", " ", ".", "..", "../escape", "/outside", "a/b", "a\0b"]:
            with self.assertRaises(ValueError):
                files.create_folder(self.folder, bad)
        self.assertFalse(self.folder.exists())
        original = files.create_folder(self.folder, "Photos")
        with self.assertRaises(FileExistsError):
            files.create_folder(self.folder, "Photos")
        item, = files.scan(self.folder)
        self.assertEqual(item.kind, "folder")
        self.assertEqual(item.icon.get_names()[0], "folder")
        for name in ["../oops", "..", "a/b", ""]:
            with self.assertRaises(ValueError):
                files.rename(item, name)
        existing = self.folder / "existing"
        existing.mkdir()
        broken = self.folder / "broken"
        broken.symlink_to("does-not-exist")
        for name in [existing.name, broken.name]:
            with self.assertRaises(GLib.Error):
                files.rename(item, name)
        self.assertTrue(broken.is_symlink())
        self.assertTrue(existing.is_dir())
        target = files.rename(item, "A & B 🌙")
        self.assertTrue(target.is_dir())
        self.assertFalse(original.exists())

    def test_scan_is_bounded_and_filters_backups(self):
        for name in ["z.txt", "A.txt", ".private", "file~"]:
            (self.root / name).touch()
        self.folder.mkdir()
        self.assertEqual([i.name for i in files.scan(self.root)], ["Bureau", "A.txt", "z.txt"])
        self.assertEqual(len(files.scan(self.root, show_hidden=True)), 5)
        with patch.object(files, "MAX_ITEMS", 2):
            self.assertEqual(len(files.scan(self.root)), 2)

    def test_untrusted_entry_and_symlink_are_inert(self):
        entry = self.root / "example.desktop"
        entry.write_text(ENTRY.replace("utilities-terminal", "/tmp/icon"))
        entry.chmod(0o755)
        (self.root / "shortcut").symlink_to(entry)
        with patch.object(Gio.AppInfo, "launch_default_for_uri") as default, \
             patch.object(Gio.DesktopAppInfo, "launch") as app:
            by_kind = {i.kind: i for i in files.scan(self.root)}
            self.assertEqual(set(by_kind), {"desktop", "link"})
            self.assertNotIsInstance(by_kind["desktop"].icon, Gio.FileIcon)
            for item in by_kind.values():
                with self.assertRaisesRegex(ValueError, "Applications"):
                    files.launch(item)
            default.assert_not_called()
            app.assert_not_called()

    def test_invalid_desktop_files_fall_back_to_filename(self):
        for name, contents in (("broken.desktop", b"bad"), ("nul.desktop", b"x\0"),
                               ("large.desktop", ENTRY.encode() + b"x" * 524288)):
            (self.root / name).write_bytes(contents)
        for item in files.scan(self.root):
            self.assertEqual(item.name, item.path.name)
            self.assertEqual(item.kind, "desktop")

    def test_file_launch_passes_a_uri_without_shell_interpolation(self):
        document = self.root / "file $(false) #1 &.txt"
        document.touch()
        item, = files.scan(self.root)
        with patch.object(Gio.AppInfo, "launch_default_for_uri", return_value=True) as default:
            files.launch(item)
            default.assert_called_once_with(item.key, None)
            self.assertEqual(Gio.File.new_for_uri(item.key).get_path(), str(document))

    def test_cannot_mutate_places(self):
        with patch.object(Path, "home", return_value=self.root), \
             patch.object(GLib, "get_user_special_dir", return_value=None):
            items = files.places()
        for item in items:
            with self.assertRaises(ValueError):
                files.rename(item, "new-name")
            with self.assertRaises(ValueError):
                files.trash(item)

    def test_malformed_pins_cannot_break_the_grid(self):
        self.assertEqual(files.pinned([{}, None, "\udcfe.desktop", "x" * 4096 + ".desktop",
                                       "/tmp/a.desktop", "../b.desktop", "a\0.desktop"]), [])

    def test_robotics_upgrade_keeps_pins_and_hides_only_the_redundant_shortcut(self):
        old = "ecai-junior-robotics.desktop"
        lab = "erm-robotics.desktop"
        with patch.object(files, "_BUNDLED", self.root), \
             patch.object(GLib, "get_user_data_dir", return_value=str(self.root)), \
             patch.object(GLib, "get_system_data_dirs", return_value=[]), \
             patch.object(Gio.DesktopAppInfo, "new", side_effect=TypeError), \
             patch.object(Gio.AppInfo, "get_all", return_value=[]):
            (self.root / old).write_text(ENTRY)
            self.assertEqual([item.key for item in files.applications()], [old])
            (self.root / lab).write_text(ENTRY)
            self.assertEqual([item.key for item in files.applications()], [lab])
            self.assertEqual([item.key for item in files.pinned([old])], [old])

    def test_xdg_apps_locales_and_trash_in_private_home(self):
        # Start fresh so GLib has never cached host XDG values. Real GIO
        # lookup and Trash paths are exercised, all launches intercepted.
        config, data, system = [self.root / name for name in ("config", "data", "system")]
        config.mkdir()
        (config / "user-dirs.dirs").write_text(
            'XDG_DESKTOP_DIR="$HOME/Bureau"\nXDG_DOWNLOAD_DIR="$HOME/Reçus"\n')
        (self.root / "Reçus").mkdir()
        (self.root / "bundled").mkdir()
        for name in ("mask", "extra"):
            (self.root / "bundled" / (name + ".desktop")).write_text(ENTRY)
        self.folder.mkdir()
        (self.folder / "drop.desktop").write_text(ENTRY)
        for base in (data, system):
            (base / "applications").mkdir(parents=True)
        (system / "applications" / "mask.desktop").write_text(ENTRY)
        for name, extra in [("visible", "OnlyShowIn=ERM;"), ("mask", "Hidden=true"),
                            ("quiet", "NoDisplay=true"), ("missing", "TryExec=/never-available"),
                            ("excluded", "NotShowIn=ERM;")]:
            (data / "applications" / (name + ".desktop")).write_text(ENTRY + extra + "\n")
        env = dict(os.environ, HOME=str(self.root), XDG_CONFIG_HOME=str(config),
                   XDG_DATA_HOME=str(data), XDG_DATA_DIRS=str(system), XDG_CURRENT_DESKTOP="ERM",
                   LANGUAGE="fr", LC_ALL="C.UTF-8", GIO_USE_VFS="local")
        subprocess.run([sys.executable, "-B", "-c", """
from pathlib import Path
from unittest.mock import patch
import files
from gi.repository import Gio
home = Path.home()
files._BUNDLED = home / "bundled"
assert files.desktop_dir() == home / "Bureau"
assert [i.key for i in files.places()] == ["home", "downloads", "trash"]
extra, app = files.applications()
assert extra.key == "extra.desktop" and files.pinned([extra.key])[0].key == extra.key
assert app.name == "Exemple" and app.key == "visible.desktop"
pin, = files.pinned([app.key, "mask.desktop", "quiet.desktop", "../Bureau/drop.desktop",
                     "drop.desktop", app.key, "excluded.desktop", "missing.desktop"])
assert pin.key == app.key and pin.kind == "app"
with patch.object(Gio.DesktopAppInfo, "launch", return_value=True) as launch:
    files.launch(pin)
    launch.assert_called_once_with([], None)
item, = files.scan(files.desktop_dir())
assert item.name == "Exemple" and "utilities-terminal" in item.icon.get_names()
files.trash(item)
assert not item.path.exists()
assert (home / "data" / "Trash" / "files" / "drop.desktop").is_file()
"""], cwd=DESK, env=env, check=True, timeout=15)


if __name__ == "__main__":
    unittest.main()
