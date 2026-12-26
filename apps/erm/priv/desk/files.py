"""Local Desktop items and installed XDG launchers. No GTK calls in scan paths."""
from dataclasses import dataclass
import os
from pathlib import Path
import re
import stat

from gi.repository import Gio, GLib


MAX_ITEMS = 256
_MAX_ENTRY_BYTES = 512 * 1024
_BUNDLED = Path(__file__).resolve().parents[1] / "applications"
_LAUNCHER_NOTICE = "For safety, add this app from Applications instead of opening a desktop file."


@dataclass(frozen=True)
class Item:
    key: str
    name: str
    icon: Gio.Icon
    path: Path | None
    kind: str


def _special(directory, fallback):
    raw = GLib.get_user_special_dir(directory)
    home = Path.home()
    path = Path(raw) if raw else home / fallback
    # xdg-user-dirs uses "$HOME/" for a disabled directory. Never enumerate
    # the whole home directory if the user has turned off Desktop.
    if not path.is_absolute() or path == home or path == path.parent:
        return None
    try:
        if path.samefile(home):
            return None
    except OSError:
        pass
    return path


def desktop_dir():
    return _special(GLib.UserDirectory.DIRECTORY_DESKTOP, "Desktop")


def places():
    icon = Gio.ThemedIcon.new
    items = [Item("home", "Home", icon("user-home"), Path.home(), "place")]
    for key, label, user_dir, theme in (
        ("documents", "Documents", GLib.UserDirectory.DIRECTORY_DOCUMENTS, "folder-documents"),
        ("downloads", "Downloads", GLib.UserDirectory.DIRECTORY_DOWNLOAD, "folder-download"),
    ):
        path = _special(user_dir, label)
        if path and path.is_dir() and all(i.path != path for i in items):
            items.append(Item(key, label, icon(theme), path, "place"))
    items.append(Item("trash", "Trash", icon("user-trash"), None, "place"))
    return items


def _label(text):
    return " ".join(text.split())[:256]


def _desktop_label(path, name, icon):
    # Only metadata from local launchers. Avoid following links, blocking on
    # pipes or loading user-supplied icon paths into GTK during enumeration.
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            status = os.fstat(fd)
            if not stat.S_ISREG(status.st_mode) or status.st_size > _MAX_ENTRY_BYTES:
                return name, icon
            data = stream.read(_MAX_ENTRY_BYTES + 1)
        if len(data) > _MAX_ENTRY_BYTES or b"\0" in data:
            return name, icon
        entry = GLib.KeyFile.new()
        entry.load_from_bytes(GLib.Bytes.new(data), GLib.KeyFileFlags.NONE)
        name = _label(entry.get_locale_string("Desktop Entry", "Name")) or name
        theme = entry.get_locale_string("Desktop Entry", "Icon")
        if re.fullmatch(r"[\w+.-]{1,128}", theme):
            icon = Gio.ThemedIcon.new(theme)
    except (GLib.Error, OSError, UnicodeError):
        pass
    return name, icon


def _item(file, info):
    path = Path(file.get_path())
    name = _label(info.get_display_name()) or path.name
    icon = info.get_icon() or Gio.ThemedIcon.new("text-x-generic")
    if info.get_file_type() == Gio.FileType.DIRECTORY:
        kind, icon = "folder", Gio.ThemedIcon.new("folder")
    elif info.get_is_symlink():
        kind = "link"
    elif info.get_file_type() != Gio.FileType.REGULAR:
        return None
    elif path.name.lower().endswith(".desktop"):
        kind = "desktop"
        name, icon = _desktop_label(path, name, icon)
    else:
        kind = "file"
    return Item(file.get_uri(), name, icon, path, kind)


def scan(folder, show_hidden=False):
    if folder is None:
        return []
    directory = Gio.File.new_for_path(os.fspath(folder))
    attrs = ("standard::name,standard::display-name,standard::type,standard::icon,"
             "standard::is-hidden,standard::is-backup,standard::is-symlink")
    try:
        entries = directory.enumerate_children(attrs, Gio.FileQueryInfoFlags.NOFOLLOW_SYMLINKS)
    except GLib.Error as exc:
        if exc.matches(Gio.io_error_quark(), Gio.IOErrorEnum.NOT_FOUND):
            return []
        raise
    items = []
    try:
        for info in entries:
            if not show_hidden and (info.get_is_hidden() or info.get_is_backup()):
                continue
            item = _item(entries.get_child(info), info)
            if item:
                items.append(item)
            if len(items) == MAX_ITEMS:
                break
    finally:
        entries.close()
    return sorted(items, key=lambda i: (i.kind != "folder", i.name.casefold(), i.key))


def _bundled_app(key):
    # Match erm_appmenu: even a Hidden=true override masks the bundled copy.
    path = _BUNDLED / key
    if not os.path.isfile(path):
        return None
    for root in (GLib.get_user_data_dir(), *GLib.get_system_data_dirs()):
        if os.path.lexists(Path(root) / "applications" / key):
            return None
    try:
        return Gio.DesktopAppInfo.new_from_filename(str(path))
    except TypeError:  # PyGObject constructor returned NULL, e.g. TryExec failed
        return None


def _lookup(key):
    if not isinstance(key, str) or not key.endswith(".desktop") or "/" in key or "\0" in key:
        return None
    try:
        app = Gio.DesktopAppInfo.new(key)
    except UnicodeError:
        return None
    except TypeError:
        app = _bundled_app(key)
    return app if app and app.should_show() else None


def _application(key, app):
    return Item(key, _label(app.get_display_name()),
                app.get_icon() or Gio.ThemedIcon.new("application-x-executable"), None, "app")


def applications():
    apps = {a.get_id(): _application(a.get_id(), a) for a in Gio.AppInfo.get_all()
            if a.get_id() and a.should_show()}
    for path in _BUNDLED.glob("*.desktop"):
        if path.name not in apps:
            app = _bundled_app(path.name)
            if app and app.should_show():
                apps[path.name] = _application(path.name, app)
    # Show one lab in the app picker. Explicit user pins still resolve by ID.
    if "erm-robotics.desktop" in apps:
        apps.pop("ecai-junior-robotics.desktop", None)
    return sorted(apps.values(), key=lambda i: (i.name.casefold(), i.key))


def pinned(ids):
    items = []
    for key in dict.fromkeys(k for k in ids if isinstance(k, str)):
        app = _lookup(key)
        if app:
            items.append(_application(key, app))
    return items


def launch(item, context=None):
    if item.kind == "app":
        app = _lookup(item.key)
        if not app:
            raise ValueError("This application is no longer installed or visible.")
        ok = app.launch([], context)
    elif item.kind == "place" and item.key == "trash":
        manager = Gio.AppInfo.get_default_for_type("inode/directory", True)
        ok = (manager.launch_uris(["trash:///"], context) if manager
              else Gio.AppInfo.launch_default_for_uri("trash:///", context))
    else:
        if item.kind == "desktop":
            raise ValueError(_LAUNCHER_NOTICE)
        target = Path(os.path.realpath(item.path, strict=True))
        file = Gio.File.new_for_path(str(target))
        info = file.query_info("standard::type,standard::content-type",
                               Gio.FileQueryInfoFlags.NOFOLLOW_SYMLINKS)
        if info.get_file_type() == Gio.FileType.REGULAR:
            if (target.name.lower().endswith(".desktop") or
                    item.path.name.lower().endswith(".desktop") or
                    info.get_content_type() == "application/x-desktop"):
                raise ValueError(_LAUNCHER_NOTICE)
        elif info.get_file_type() != Gio.FileType.DIRECTORY:
            raise ValueError("Only files and folders can be opened.")
        ok = Gio.AppInfo.launch_default_for_uri(file.get_uri(), context)
    if not ok:
        raise OSError("No application could open this item.")


def _child(folder, name):
    if folder is None:
        raise ValueError("The XDG Desktop directory is disabled.")
    if not name.strip() or name in (".", "..") or "/" in name or "\0" in name:
        raise ValueError("Enter a file name without a path.")
    return Path(folder) / name


def _editable(item):
    if item.kind not in ("file", "folder", "desktop", "link") or item.path is None:
        raise ValueError("Only Desktop files and folders can be changed.")
    return Gio.File.new_for_path(str(item.path))


def create_folder(folder, name):
    target = _child(folder, name)
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    target.mkdir(mode=0o700)
    return target


def rename(item, name):
    source = _editable(item)
    target = _child(item.path.parent, name)
    if target != item.path:
        flags = Gio.FileCopyFlags.NO_FALLBACK_FOR_MOVE | Gio.FileCopyFlags.NOFOLLOW_SYMLINKS
        source.move(Gio.File.new_for_path(str(target)), flags)
    return target


def trash(item):
    # Intentionally no delete fallback when the filesystem lacks Trash support.
    if not _editable(item).trash():
        raise OSError("This item could not be moved to Trash.")
