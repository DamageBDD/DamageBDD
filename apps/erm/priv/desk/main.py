"""Native GTK / GIO renderer for erm_desk. Port messages are newline JSON."""
from datetime import datetime
import tempfile
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import threading

import cairo
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("GdkX11", "3.0")
gi.require_foreign("cairo")
from gi.repository import Gtk, Gdk, GdkX11, GdkPixbuf, Gio, GLib, Pango

import controls as ui
import files
import scenery


def hc(*args):
    """Optional, bounded IPC on the renderer's own authenticated X display."""
    try:
        return subprocess.check_output(["herbstclient", *args], stdin=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL, timeout=1, text=True).strip()
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return None


def primary_index(rects, index, geometry):
    # HLWM numbers physical rectangles. GDK can enumerate them in another
    # order and reports logical pixels on scaled screens.
    if geometry and geometry in rects:
        return rects.index(geometry)
    return index if 0 <= index < len(rects) else 0


def settings_use_desktop(hlwm):
    if not hlwm:
        return False
    policy = hc("getenv", "ERM_DESK_POLICY")
    if policy:
        return policy == "on"
    # Older ERM sessions have not published policy until their first reload.
    return os.getenv("ERM_DESK") != "off" and bool(hc("getenv", "HLWM_CONFIG"))


def background(width, height, theme, path, fit):
    """Rasterise once per size/theme. Limit custom image formats and allocations."""
    if path:
        info = os.stat(path)
        if not stat.S_ISREG(info.st_mode) or info.st_size > 64 * 1024 * 1024:
            raise ValueError("Choose a local PNG or JPEG up to 64 MiB.")
        fmt, w, h = GdkPixbuf.Pixbuf.get_file_info(path)
        if not fmt or fmt.get_name() not in ("png", "jpeg") or not 0 < w*h <= 50000000:
            raise ValueError("Choose a PNG or JPEG up to 50 megapixels.")
        scale = (min if fit else max)(width/w, height/h)
        pix = GdkPixbuf.Pixbuf.new_from_file_at_scale(
            path, min(w, math.ceil(w*scale)), min(h, math.ceil(h*scale)), True)
        pix = pix.apply_embedded_orientation()
        surface = cairo.ImageSurface(cairo.FORMAT_RGB24, width, height)
        cr = cairo.Context(surface)
        cr.set_source_rgb(.04, .07, .12)
        cr.paint()
        w, h = pix.get_width(), pix.get_height()
        scale = (min if fit else max)(width/w, height/h)
        cr.translate((width-w*scale)/2, (height-h*scale)/2)
        cr.scale(scale, scale)
        Gdk.cairo_set_source_pixbuf(cr, pix, 0, 0)
        cr.get_source().set_extend(cairo.EXTEND_PAD if not fit else cairo.EXTEND_NONE)
        cr.paint()
        return surface
    return scenery.render(width, height, theme)


def number(raw, default, low, high):
    try:
        return max(low, min(high, int(raw)))
    except (TypeError, ValueError):
        return default


def metrics(width, height, panel, touch):
    """All measurements are logical GTK pixels. Also handle short landscape phones."""
    usable = max(1, height - panel)
    portrait = width < 580
    small = portrait or width < 820 or usable < 520
    pad = 10 if small else 28
    rail = min(250, max(176, width//3)) if small else 254
    tile = 84 if small else 102
    available = width - pad*2 - (0 if portrait else rail + pad)
    columns = max(1, available//tile)
    rows = max(1, (usable - 62 - pad*3)//(90 if small else 108))
    return portrait, small, pad, rail, columns, rows, touch or small


def scroller():
    w = Gtk.ScrolledWindow()
    w.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
    w.set_kinetic_scrolling(True)
    return w


class Surface(Gtk.ApplicationWindow):
    def __init__(self, app, rect, primary):
        super().__init__(application=app, title="ECAI Desktop")
        self.app, self.primary = app, primary
        self.width, self.height = rect.width, rect.height
        self.usable = self.height
        self.minute = self.pending = self.notice_id = 0
        self.surface = self.request = self.rendering = self.content = None
        self.tiles = {}
        self.closed = False
        self.layer = Gtk.Overlay()
        self.canvas = Gtk.DrawingArea()
        self.canvas.connect("draw", self.paint)
        self.layer.add(self.canvas)
        self.add(self.layer)
        ui.style(self, "desk")
        if app.preview:
            if app.sample:
                self.set_title("ECAI Desktop · Preview")
            self.set_default_size(min(rect.width, 1100), min(rect.height, 680))
            self.set_size_request(240, 180)
            self.connect("size-allocate", self.allocated)
        else:
            self.set_decorated(False)
            self.set_type_hint(Gdk.WindowTypeHint.DESKTOP)
            self.set_skip_pager_hint(True)
            self.set_skip_taskbar_hint(True)
            self.set_keep_below(True)
            self.set_focus_on_map(False)
            self.stick()
            self.move(rect.x, rect.y)
            self.set_default_size(rect.width, rect.height)
            self.connect("map-event", self.mapped)
            self.connect("focus-in-event", self.lower)
            self.connect("delete-event", lambda *_: True)
        self.connect("destroy", self.cleanup)
        self.connect("key-press-event", self.key)
        self.connect("button-press-event", self.pressed)
        self.notice_label = ui.style(Gtk.Label(), "notice")
        self.notice_label.set_line_wrap(True)
        self.notice_label.set_line_wrap_mode(Pango.WrapMode.WORD_CHAR)
        self.notice_label.set_valign(Gtk.Align.END)
        self.notice_label.set_halign(Gtk.Align.CENTER)
        self.notice_label.set_no_show_all(True)
        self.reflow()
        self.layer.add_overlay(self.notice_label)
        self.show_all()

    def mapped(self, *_):
        self.lower()
        self.app.publish_windows()
        return False

    def lower(self, *_):
        self.get_window().lower()
        return False

    def cleanup(self, *_):
        self.closed = True
        for tag in (self.minute, self.pending, self.notice_id):
            if tag:
                GLib.source_remove(tag)

    def allocated(self, _, area):
        if (area.width, area.height) != (self.width, self.height):
            self.width, self.height = area.width, area.height
            if self.pending:
                GLib.source_remove(self.pending)
            self.pending = GLib.timeout_add(80, self.resize_content)

    def resize_content(self):
        self.pending = 0
        return self.reflow()

    def paint(self, _, cr):
        if self.surface:
            cr.scale(self.width/self.surface.get_width(), self.height/self.surface.get_height())
            cr.set_source_surface(self.surface)
        else:
            cr.set_source_rgb(.06, .11, .19)
        cr.paint()

    def wallpaper(self):
        prefs = self.app.prefs
        self.request = (self.width, self.height, prefs["theme"], prefs["image"], prefs["fit"])
        if self.rendering is not None or self.request == getattr(self, "rendered", None):
            return
        args = self.rendering = self.request

        def draw():
            try:
                return background(*args), None
            except (GLib.Error, OSError, ValueError, TypeError, OverflowError) as exc:
                return scenery.render(*args[:3]), str(exc)

        def ready(result):
            if self.closed:
                return
            self.rendering = None
            if args != self.request:
                self.wallpaper()
                return
            self.surface, error = result
            self.rendered = args
            self.canvas.queue_draw()
            if error and self.primary:
                self.app.notice(error)
        self.app.work(draw, ready)

    def reflow(self):
        if self.pending:
            GLib.source_remove(self.pending)
            self.pending = 0
        self.wallpaper()
        if not self.primary:
            return False
        if self.minute:
            GLib.source_remove(self.minute)
            self.minute = 0
        previous = 0
        if self.content:
            previous = self.scroll.get_vadjustment().get_value()
            self.content.destroy()
        self.tiles = {}
        app = self.app
        panel = 0 if app.preview else app.panel
        portrait, self.small, pad, rail, self.columns, self.rows, self.tap = metrics(
            self.width, self.height, panel, app.touch)
        self.usable = self.height-panel
        self.portrait = portrait
        self.notice_label.set_max_width_chars(max(14, min(60, self.width//11)))
        self.notice_label.set_margin_bottom(92 + (panel if app.bottom else 0))
        root = self.content = ui.box(True, pad, "small" if self.small else "wide")
        root.set_margin_top(pad + (0 if app.bottom else panel))
        root.set_margin_bottom(pad + (panel if app.bottom else 0))
        root.set_margin_start(pad)
        root.set_margin_end(pad)
        self.layer.add_overlay(root)
        area = ui.box(gap=pad)
        root.pack_start(area, True, True, 0)
        self.scroll = scroller()
        self.stack = ui.box(True, 12)
        self.scroll.add(self.stack)
        area.pack_start(self.scroll, True, True, 0)
        if portrait:
            self.stack.add(ui.widgets(self, True))
        self.grid = Gtk.Grid(column_homogeneous=True, row_homogeneous=True)
        self.grid.set_halign(Gtk.Align.CENTER if self.small else Gtk.Align.START)
        self.grid.set_valign(Gtk.Align.START)
        self.stack.add(self.grid)
        self.populate()
        if not portrait:
            side = scroller()
            side.set_size_request(rail, -1)
            column = ui.box(True, 10)
            column.add(ui.widgets(self, False))
            side.add(column)
            area.add(side)
        dock = ui.box()
        dock.set_center_widget(ui.toolbar(app, self.small))
        if app.prefs["cat"]:
            if not self.small or (not portrait and self.width >= 620):
                dock.pack_end(ui.pet(), False, False, 0)
            elif self.width >= 316:
                # Keep the four primary targets centred as a group beside the cat.
                bar = dock.get_center_widget()
                dock.remove(bar)
                dock.set_halign(Gtk.Align.CENTER)
                dock.add(bar)
                dock.add(ui.pet())
            else:
                self.stack.add(ui.pet())
        root.add(dock)
        root.show_all()
        if previous:
            # A weather update must not jump the file list to its first row.
            adjustment = self.scroll.get_vadjustment()

            def restore(_, area):
                if area.height > previous:
                    self.stack.disconnect(handler)
                    adjustment.set_value(previous)
            handler = self.stack.connect("size-allocate", restore)
        if self.notice_label.get_parent():
            self.layer.reorder_overlay(self.notice_label, -1)
        return False

    def populate(self):
        selected = self.app.selection
        self.tiles = {}
        for w in self.grid.get_children():
            w.destroy()
        if not self.app.prefs["icons"] or not self.app.selected_item():
            self.app.selection = None
        if not self.app.prefs["icons"]:
            return
        for n, item in enumerate(self.app.items):
            if self.small:
                row, col = divmod(n, self.columns)
            else:
                col, row = divmod(n, self.rows)
                if col >= self.columns:
                    row, col = divmod(n, self.columns)
            tile = self.tile(item)
            self.grid.attach(tile, col, row, 1, 1)
            self.tiles[item.key] = tile
            if selected == item.key:
                ui.style(tile, "selected")
        self.grid.show_all()

    def tile(self, item):
        stack = ui.box(True, 5)
        stack.add(ui.image_for(item, 44 if self.small else 54))
        name = ui.label(item.name, "filename", True)
        name.set_max_width_chars(1)
        stack.pack_start(name, True, True, 0)
        w = ui.style(Gtk.Button(), "tile")
        w.set_size_request(*((82, 88) if self.small else (101, 106)))
        w.set_tooltip_text(item.name)
        w.get_accessible().set_name(item.name)
        w.add(stack)
        w.held = False
        w.connect("button-press-event", self.icon_pressed, item)
        w.connect("focus-in-event", lambda *_: self.select(item.key))
        w.connect("clicked", self.clicked, item)
        w.hold = Gtk.GestureLongPress.new(w)
        w.hold.set_touch_only(True)
        w.hold.connect("pressed", self.long_press, w, item)
        return w

    def long_press(self, gesture, x, y, w, item):
        gesture.set_state(Gtk.EventSequenceState.CLAIMED)
        w.held = True
        self.select(item.key)
        ui.menu(self.app, item)

    def icon_pressed(self, w, event, item):
        w.held = False
        if event.button == 1 and event.type == Gdk.EventType.BUTTON_PRESS:
            self.focus_click(event)
            w.grab_focus()
        self.select(item.key)
        if event.button == 3:
            ui.menu(self.app, item)
            return True
        if event.button == 1 and event.type == Gdk.EventType.DOUBLE_BUTTON_PRESS:
            w.held = True
            if not self.one_click(event):
                self.app.open(item)
            return True
        return False

    def one_click(self, event):
        dev = event.get_source_device() if event else None
        return (self.tap or self.app.prefs["single"] or
                (dev and dev.get_source() == Gdk.InputSource.TOUCHSCREEN))

    def clicked(self, w, item):
        if not w.held:
            self.select(item.key)
            event = Gtk.get_current_event()
            if self.one_click(event) or not event or event.type in (
                    Gdk.EventType.KEY_PRESS, Gdk.EventType.KEY_RELEASE):
                self.app.open(item)

    def select(self, key):
        if self.app.selection in self.tiles:
            self.tiles[self.app.selection].get_style_context().remove_class("selected")
        self.app.selection = key
        if key in self.tiles:
            ui.style(self.tiles[key], "selected")
        return False

    def focus_click(self, event):
        if not self.app.preview and not self.has_toplevel_focus():
            self.app.send("focus", xid=self.get_window().get_xid(), time=event.time)

    def pressed(self, _, e):
        if e.button == 3:
            ui.menu(self.app)
            return True
        if e.button == 1:
            self.focus_click(e)
            self.select(None)
        return False

    def key(self, _, e):
        item = self.app.selected_item()
        ctrl = bool(e.state & Gdk.ModifierType.CONTROL_MASK)
        if e.keyval == Gdk.KEY_Escape:
            self.select(None)
        elif e.keyval == Gdk.KEY_F5:
            self.app.refresh()
        elif ctrl and e.keyval in (Gdk.KEY_n, Gdk.KEY_N):
            ui.edit(self.app)
        elif ctrl and e.keyval == Gdk.KEY_h:
            self.app.change(hidden=not self.app.prefs["hidden"])
        elif e.keyval in (Gdk.KEY_Menu, Gdk.KEY_F10):
            ui.menu(self.app, item)
        elif item and item.kind not in ("place", "app") and e.keyval == Gdk.KEY_F2:
            ui.edit(self.app, item)
        elif item and item.kind not in ("place", "app") and e.keyval == Gdk.KEY_Delete:
            ui.remove(self.app, item)
        elif item and e.keyval in (Gdk.KEY_Return, Gdk.KEY_KP_Enter) and self.get_focus() in self.tiles.values():
            self.app.open(item)
        else:
            return False
        return True


class Desk(Gtk.Application):
    def __init__(self, mode):
        self.preview = mode == "preview"
        self.sample = None
        if self.preview:
            self.sample = tempfile.TemporaryDirectory(prefix="erm-desk-preview-")
            (Path(self.sample.name) / "Projects").mkdir()
        self.mode = mode
        self.display = Gdk.Display.get_default()
        if not self.display:
            raise SystemExit("ECAI Desktop needs an X11 display.")
        screen = Gdk.Screen.get_default()
        self.hlwm = isinstance(screen, GdkX11.X11Screen) and screen.get_window_manager_name() == "herbstluftwm"
        self.published = None
        key = hashlib.sha256(self.display.get_name().removesuffix(".0").encode()).hexdigest()[:16]
        app_id = "org.erm.Desk.d" + key
        flags = Gio.ApplicationFlags.DEFAULT_FLAGS
        if self.preview:
            flags |= Gio.ApplicationFlags.NON_UNIQUE
        super().__init__(application_id=app_id, flags=flags)
        self.surfaces = []
        self.primary = self.dialog = self.results = self.redraw_apps = None
        self.timer = (1500, False)
        self.forecast, self.stale, self.last_update = None, False, ""
        self.folder = self.monitor = self.selection = None
        self.items, self.prefs = [], {}
        self.rescan = self.layout = 0
        self.scanning = self.dirty = False
        self.started = False
        self.launching = set()

    def do_startup(self):
        Gtk.Application.do_startup(self)
        css = Gtk.CssProvider()
        css.load_from_path(str(Path(__file__).with_name("style.css")))
        Gtk.StyleContext.add_provider_for_screen(Gdk.Screen.get_default(), css, 800)
        remote = Gio.SimpleAction.new("request", GLib.VariantType.new("(sbibi)"))
        remote.connect("activate", self.remote)
        self.add_action(remote)
        self.display.connect("monitor-added", self.schedule_layout)
        self.display.connect("monitor-removed", self.schedule_layout)
        Gdk.Screen.get_default().connect("monitors-changed", self.schedule_layout)

    def remote(self, action, parameter):
        mode, touch, height, bottom, index = parameter.unpack()
        if mode == "stop":
            self.quit()
        elif mode == "settings":
            if self.primary:
                ui.settings(self)
            else:
                self.mode = mode
        elif mode == "start" and 0 <= height <= 80 and 0 <= index <= 65535:
            changed = (touch, height, bottom, index) != (self.touch, self.panel, self.bottom, self.index)
            self.touch, self.panel, self.bottom, self.index = touch, height, bottom, index
            if changed or self.preview:
                if self.preview and self.prefs:
                    self.hold()
                self.preview = False
                self.schedule_layout()
            else:
                for window in self.surfaces:
                    window.lower()
                self.publish_windows(force=True)
            if self.prefs:
                self.refresh()

    def publish_windows(self, force=False):
        if not self.hlwm or self.preview or not self.surfaces:
            return
        if not all(w.get_mapped() for w in self.surfaces):
            return
        ids = " ".join(hex(w.get_window().get_xid()) for w in self.surfaces)
        if not force and ids == self.published:
            return
        result = hc("chain", ",", "setenv", "ERM_DESK_WINDOWS", ids,
                    ",", "setenv", "ERM_DESK_ACTIVE", "1")
        if result is not None:
            self.published = ids

    def unpublish_windows(self):
        if self.published:
            hc("chain", ",", "unsetenv", "ERM_DESK_ACTIVE", ",", "unsetenv", "ERM_DESK_WINDOWS")
            self.published = None

    def do_shutdown(self):
        self.unpublish_windows()
        Gtk.Application.do_shutdown(self)

    def do_activate(self):
        if self.started:
            return
        self.touch, self.panel, self.bottom, self.index = environment()
        if not self.preview:
            # GApplication transports reloads over the login bus. Also prevent
            # duplicates in minimal WM sessions without a bus.
            root = Path(GLib.get_user_runtime_dir())
            root.mkdir(mode=0o700, parents=True, exist_ok=True)
            self.lock = os.open(root/self.get_application_id(), os.O_RDWR | os.O_CREAT |
                                os.O_NOFOLLOW, 0o600)
            try:
                fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print("ECAI Desktop is already running. Session D-Bus is unavailable.", file=sys.stderr)
                self.quit()
                return
        if self.mode == "settings":
            # Opening the app menu first in ERM must not tile the wallpaper.
            # Keep standalone settings windowed on other desktops or opt-out.
            self.preview = not settings_use_desktop(self.hlwm)
        self.started = True
        self.hold()
        self.buffer = b""
        GLib.io_add_watch(in_fd, GLib.PRIORITY_DEFAULT, GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, self.read)
        self.send("ready")

    def schedule_layout(self, *_):
        if self.layout:
            GLib.source_remove(self.layout)
        self.layout = GLib.timeout_add(140, self.rebuild)

    def rebuild(self):
        self.layout = 0
        if not self.prefs:
            return False
        self.dismiss()
        for window in self.surfaces:
            window.destroy()
        self.surfaces, self.primary = [], None
        rects, physical = [], []
        for i in range(self.display.get_n_monitors()):
            monitor = self.display.get_monitor(i)
            rect = monitor.get_geometry()
            if not any(r.equal(rect) for r in rects) and rect.width and rect.height:
                rects.append(rect)
                scale = monitor.get_scale_factor()
                physical.append(" ".join(str(v * scale) for v in (rect.x, rect.y, rect.width, rect.height)))
        if self.preview:
            rects = rects[:1]
        geometry = hc("monitor_rect", str(self.index)) if self.hlwm and len(rects) > 1 else None
        selected = 0 if self.preview else primary_index(physical, self.index, geometry)
        for i, rect in enumerate(rects):
            primary = i == selected
            win = Surface(self, rect, primary)
            self.surfaces.append(win)
            if primary:
                self.primary = win
        if not rects:
            self.unpublish_windows()
        return False

    def read(self, fd, condition):
        chunk = os.read(fd, 65536)
        if not chunk:
            self.quit()
            return False
        *lines, self.buffer = (self.buffer + chunk).split(b"\n")
        for line in lines:
            self.message(json.loads(line))
        return True

    def send(self, op, **data):
        protocol.write(json.dumps(dict(op=op, **data), ensure_ascii=False) + "\n")

    def change(self, **data):
        self.send("set", values=data)

    def message(self, msg):
        if "prefs" in msg:
            old, self.prefs = self.prefs, msg["prefs"]
            if not old:
                self.rebuild()
                if self.preview:
                    self.release()
                self.refresh()
                if self.primary and self.mode == "settings":
                    ui.settings(self)
            elif self.primary:
                if old["city"] != self.prefs["city"] or not self.prefs["weather"]:
                    self.forecast, self.stale = None, False
                if old["pins"] != self.prefs["pins"] and self.redraw_apps:
                    self.redraw_apps()
                self.primary.reflow()
                for window in self.surfaces:
                    if window != self.primary:
                        window.wallpaper()
                if any(old[k] != self.prefs[k] for k in ("pins", "hidden", "icons")):
                    self.refresh()
        if "seconds" in msg:
            self.timer = (msg["seconds"], msg["running"])
            if self.primary and self.prefs["focus"]:
                ui.timer(self.primary)
        if msg.get("done"):
            self.notice("Focus complete. Time for a break.")
            if self.get_dbus_connection():
                self.send_notification("focus", Gio.Notification.new("Focus complete. Time for a break."))
        if "results" in msg and self.results:
            self.results(msg["query"], msg["results"])
        if "weather" in msg:
            self.stale = not msg["weather"]
            if msg["weather"]:
                self.forecast = msg["weather"]
                self.last_update = datetime.now().strftime("%a %H:%M")
            if self.primary:
                self.primary.reflow()
        if "error" in msg:
            self.notice(msg["error"])

    def dismiss(self):
        if self.dialog:
            self.dialog.destroy()
        self.redraw_apps = None

    def work(self, task, complete, failed=None):
        def run():
            try:
                value = task()
            except Exception as exc:
                GLib.idle_add(failed or self.notice, str(exc))
                return
            GLib.idle_add(complete, value)
        threading.Thread(target=run, daemon=True).start()

    def notice(self, text):
        win = self.primary
        if not win:
            return
        if win.notice_id:
            GLib.source_remove(win.notice_id)

        def hide():
            win.notice_label.hide()
            win.notice_id = 0
            return False
        win.notice_label.set_text(text[:200])
        win.notice_label.show()
        win.notice_id = GLib.timeout_add(4200, hide)

    def refresh(self, *_):
        if not self.rescan:
            self.rescan = GLib.timeout_add(150, self.scan)

    def scan(self):
        self.rescan = 0
        if self.scanning:
            self.dirty = True
            return False
        self.scanning = True
        prefs = self.prefs

        def load():
            folder, entries, items, errors = None, [], [], []
            for source in (files.places, lambda: files.pinned(prefs["pins"])):
                try:
                    items.extend(source())
                except Exception as exc:
                    errors.append(str(exc))
            try:
                folder = Path(self.sample.name) if self.sample else files.desktop_dir()
                if prefs["icons"]:
                    entries = files.scan(folder, prefs["hidden"])
            except Exception as exc:
                errors.append(str(exc))
            return folder, items + entries, len(entries) == files.MAX_ITEMS, errors

        def ready(result):
            self.scanning = False
            if self.dirty:
                self.dirty = False
                self.refresh()
                return
            self.folder, self.items, truncated, errors = result
            if errors:
                self.notice(errors[0])
            if self.primary:
                self.primary.populate()
            if truncated:
                self.notice("Showing 256 items. Open the Desktop folder for the full list.")
            if self.monitor:
                self.monitor.cancel()
                self.monitor = None
            if self.folder and prefs["icons"]:
                try:
                    f = Gio.File.new_for_path(str(self.folder))
                    self.monitor = f.monitor_directory(Gio.FileMonitorFlags.WATCH_MOVES, None)
                    self.monitor.connect("changed", self.refresh)
                except GLib.Error:
                    pass  # F5 and the Desktop menu are always available.
        self.work(load, ready)
        return False

    def selected_item(self):
        return next((item for item in self.items if item.key == self.selection), None)

    def open(self, item):
        if item.key in self.launching or len(self.launching) >= 4:
            return
        self.launching.add(item.key)

        def finish(error):
            self.launching.discard(item.key)
            if error:
                self.notice(error)
        self.work(lambda: files.launch(item), finish, finish)

    def open_folder(self):
        if self.folder:
            self.open(files.Item("desktop-folder", "Desktop", Gio.ThemedIcon.new("folder"),
                                 self.folder, "place"))
        else:
            self.notice("The XDG Desktop folder is disabled.")

    def pin(self, item):
        keys = self.prefs["pins"].copy()
        if item.key in keys:
            keys.remove(item.key)
        elif len(keys) < 48:
            keys.append(item.key)
        else:
            self.notice("Unpin an application first. The limit is 48.")
            return
        self.change(pins=keys, icons=True)


def environment():
    platform = os.environ.get("PLATFORM")
    touch = os.getenv("TOUCH_MODE") == "1" or platform in ("surface", "pinephone")
    size = {"surface":48, "pinephone":54}.get(platform, 38)
    height = number(os.getenv("ERM_PANEL_HEIGHT"), size, 34, 80)
    if os.getenv("ERM_PANEL") == "off":
        height = 0
    return [touch, height, os.getenv("ERM_PANEL_EDGE") == "bottom",
            number(os.getenv("ERM_PANEL_PRIMARY"), 0, 0, 65535)]


if __name__ == "__main__":
    # GIO may spawn long-lived children. Keep protocol descriptors private.
    in_fd = os.dup(0)
    protocol = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
    with open(os.devnull, "rb") as empty:
        os.dup2(empty.fileno(), 0)
    os.dup2(2, 1)
    os.environ.pop("ERM_HLWM_SESSION_TOKEN", None)
    GLib.set_prgname("erm-desk")
    GLib.set_application_name("ECAI Desktop")
    app = Desk(sys.argv[1])
    GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, lambda: app.quit() or False)
    app.register(None)
    if app.get_is_remote():
        # Avoid forwarding either of the private port descriptors via D-Bus.
        app.activate_action("request", GLib.Variant("(sbibi)", (sys.argv[1], *environment())))
        app.get_dbus_connection().flush_sync(None)
    elif sys.argv[1] != "stop":
        sys.exit(app.run([sys.argv[0]]))
