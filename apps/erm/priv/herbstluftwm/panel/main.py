"""ERM's X11 shell. One GTK loop, tray and WM subscription per display."""
from __future__ import annotations

import argparse
import fcntl
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

try:
    from widgets import Gdk, GLib, Gtk, MINT, Flyout, Pango, add, button, glyph, label, row, style
    from gi.repository import GdkX11
    from activity import ActivityView, History, Strip
    from desktop import Monitor, Properties, select_tag, snapshot, struts
    from metrics import Sampler, Snapshot
    from world import DEFAULT_ZONES, WorldView, all_locations, city, locations
    from sni import StatusTray
    from xembed import XTray
except (ImportError, OSError, ValueError) as exc:
    print(f"ERM panel dependencies unavailable: {exc}", file=sys.stderr)
    sys.exit(78)

BASE = Path(__file__).resolve().parent
BIN = BASE.parent / "bin"
TAGS = {"#": ("current", "Active here"), "+": ("visible", "Visible here"),
        ":": ("occupied", "Occupied"), ".": ("empty", "Empty"),
        "!": ("urgent", "Needs attention"), "-": ("remote", "On another monitor"),
        "%": ("remote", "Focused on another monitor")}


def launch(argv):
    try:
        # Reap without blocking GTK, including long-running desktop applications.
        GLib.spawn_async([str(a) for a in argv], flags=GLib.SpawnFlags.SEARCH_PATH)
    except GLib.Error as exc:
        print(f"ERM panel could not launch {argv[0]}: {exc}", file=sys.stderr)


def single_instance():
    display = re.sub("[^a-zA-Z0-9_.-]", "_", os.environ["DISPLAY"].removesuffix(".0"))
    base = os.getenv("XDG_RUNTIME_DIR") or os.getenv("XDG_CACHE_HOME") or Path.home() / ".cache"
    path = Path(base) / f"erm-panel-{display}"
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise RuntimeError(f"Unsafe lock directory {path}")
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    for _ in range(40):
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            time.sleep(.05)
    os.close(fd)
    return None


def divider():
    return style(Gtk.Separator(orientation=Gtk.Orientation.VERTICAL, margin_top=10,
                               margin_bottom=10), "divider")


class Bar(Gtk.Window):
    def __init__(self, app, primary):
        super().__init__(title="ERM Panel")
        self.app, self.primary, self.edge = app, primary, app.edge
        self.clock_minute = None
        self.tags, self.flyout, self.hover = (), None, 0
        self.rect = None
        self.set_type_hint(Gdk.WindowTypeHint.DOCK)
        self.set_decorated(False)
        self.set_resizable(False)
        self.set_keep_above(True)
        self.set_skip_taskbar_hint(True)
        self.set_skip_pager_hint(True)
        self.set_focus_on_map(False)
        self.set_accept_focus(False)
        self.stick()
        self.connect("delete-event", lambda *_: True)
        self.connect("configure-event", self.check_position)
        style(self, "erm", "dock", self.edge)
        self.line = style(row(5), "strip")
        self.add(self.line)
        brand = row(8)
        add(brand, glyph("erm", MINT, 19))
        self.wordmark = add(brand, label("ERM"))
        self.logo = add(self.line, button(brand, "ERM applications and session", self.menu, "brand"))
        self.tag_box = add(self.line, row(2))
        self.compact = add(self.line, button(label("", align=.5), "Workspaces", self.tag_menu, "tag"))
        self.title_div = add(self.line, divider())
        self.name = label("", "window-title", clip=True)
        self.name.set_margin_start(5)
        if shutil.which("rofi") and not app.standalone:
            self.title = button(self.name, "Switch windows", lambda: launch([BIN / "window-index", "menu"]))
        else:
            self.title = self.name
        add(self.line, self.title, True)
        self.strip = Strip()
        self.status = add(self.line, button(self.strip, "System activity", self.show_activity))
        self.status.set_tooltip_text("System activity · CPU, memory, network and storage")
        self.tray = add(self.line, row(2))
        self.left = add(self.tray, button(label("‹"), "Previous tray icons",
                                         lambda: self.page(-1), "tray-scroll"))
        self.viewport = add(self.tray, Gtk.ScrolledWindow())
        self.viewport.set_policy(Gtk.PolicyType.EXTERNAL, Gtk.PolicyType.NEVER)
        self.items = row(3)
        self.viewport.add(self.items)
        self.right = add(self.tray, button(label("›"), "More tray icons",
                                          lambda: self.page(1), "tray-scroll"))
        self.items.connect("size-allocate", self.tray_size)
        self.tray_width = 0
        self.tag_width = 0
        self.reservation = None
        self.tray_pending = False
        self.clock_div = add(self.line, divider())
        clock = row(9)
        self.globe = add(clock, glyph("globe", MINT, 17))
        self.away = add(clock, label("", "subtle", clip=True))
        self.away.set_max_width_chars(34)
        self.date = add(clock, label("", "subtle"))
        self.time = add(clock, label("", "time"))
        self.clock = add(self.line, button(clock, "Browse world time zones", self.show_world, tooltip=False))
        self.clock.connect("enter-notify-event", self.enter)
        self.clock.connect("leave-notify-event", self.leave)
        self.connect("destroy", lambda *_: self.close_view())
        self.line.show_all()

    def place(self, monitor):
        self.monitor = monitor
        scale = self.get_scale_factor()
        pixels = monitor.dock(self.edge, self.app.height * scale)
        rect = tuple(n // scale for n in pixels)
        self.usable = monitor.height // scale - self.app.height - 6
        changed = self.rect != rect
        if changed:
            self.close_view()
            self.rect = rect
            self.set_size_request(*rect[2:])
            self.resize(*rect[2:])
            self.move(*rect[:2])
            if not self.get_realized():
                self.realize()
        root = self.get_screen().get_root_window().get_height() * scale
        reservation = struts(pixels, self.edge, root)
        if changed or self.reservation != reservation:
            self.app.props.reserve(self.get_window(), reservation)
            self.reservation = reservation
            self.adapt()
        self.show()

    def check_position(self, _, event):
        if self.rect and (event.x, event.y) != self.rect[:2]:
            self.move(*self.rect[:2])
        return False

    def page(self, direction):
        adj = self.viewport.get_hadjustment()
        adj.set_value(adj.get_value() + direction * max(24, adj.get_page_size() - 12))

    def tray_size(self, *_):
        if self.primary and not self.tray_pending:
            self.tray_pending = True
            GLib.idle_add(self.resize_tray)

    def resize_tray(self):
        self.tray_pending = False
        if self.rect and self.get_visible():
            width = self.items.get_preferred_width().natural_width
            if width != self.tray_width:
                self.tray_width = width
                self.adapt()

    def adapt(self):
        width = self.rect[2]
        cap = max(30, min(260, width // 5))
        overflow = self.tray_width > cap
        self.left.set_visible(overflow)
        self.right.set_visible(overflow)
        # Keep the viewport mapped even before the first client docks.
        tray = min(cap, self.tray_width)
        self.viewport.set_size_request(max(1, tray), -1)
        self.tray.set_visible(self.primary)
        space = width - tray - (40 if overflow else 0)
        self.wordmark.set_visible(space >= 740)
        self.globe.set_visible(space >= 475)
        self.date.set_visible(space >= 620)
        self.away_count = 2 if space >= 1500 else 1 if space >= 1310 else 0
        self.away.set_visible(self.away_count > 0 and bool(self.app.abroad))
        self.title_div.set_visible(space >= 840)
        full = space >= 700 and self.tag_width < space * .42
        self.tag_box.set_visible(full)
        self.compact.set_visible(bool(self.tags) and not full)
        self.clock_div.set_visible(space >= 550)
        self.status.set_visible(space >= 185)
        self.strip.adapt(space - (self.tag_width if full else 55) - 360 - self.away_count * 77)
        self.clock_minute = None
        self.tick(datetime.now(timezone.utc))
        self.refresh()

    def refresh(self):
        self.strip.update(self.app.sample, self.app.history)
        if self.flyout and isinstance(self.content, ActivityView):
            self.content.update()

    def tick(self, instant):
        if self.flyout and isinstance(self.content, WorldView):
            self.content.update(instant)
        minute = int(instant.timestamp()) // 60
        if self.clock_minute == minute:
            return
        self.clock_minute = minute
        here = instant.astimezone()
        self.date.set_text(here.strftime("%a, %d %b"))
        self.time.set_text(here.strftime("%H:%M"))
        self.clock.get_accessible().set_name(here.strftime("%A %d %B, %H:%M %Z. World clock"))
        if self.away.get_visible():
            self.away.set_text("    ".join(f"{city(z)[:14]}  {instant.astimezone(z):%H:%M}"
                                          for z in self.app.abroad[:self.away_count]) + "   ·")

    def update_tags(self, tags, title):
        current = next((name for mark, name in tags if mark in "#+"), "")
        focused = any(mark == "#" for mark, _ in tags)
        name = (title if focused else "") or ("Workspace " + current if current else "ERM Desktop")
        self.name.set_text(name)
        self.title.set_tooltip_text(name + ("\nSwitch windows" if self.title != self.name else ""))
        if tags == self.tags:
            return
        self.tags = tags
        for child in self.tag_box.get_children():
            child.destroy()
        self.compact.get_child().set_text(current[:5] + " ▾")
        self.compact.get_accessible().set_name("Workspaces · " + current)
        for mark, name in tags:
            css, desc = TAGS[mark]
            caption = label(name, align=.5)
            caption.set_max_width_chars(10)
            caption.set_ellipsize(Pango.EllipsizeMode.END)
            item = button(caption, f"{name} · {desc}", lambda n=name: self.use(n), "tag")
            add(self.tag_box, style(item, css))
        self.tag_box.show_all()
        self.tag_width = self.tag_box.get_preferred_width().natural_width
        self.adapt()

    def use(self, name):
        launch(select_tag(self.monitor.number, name))

    def popup_menu(self, anchor, items):
        self.close_view()
        menu = style(Gtk.Menu(), "erm", "menu")
        if not self.get_screen().is_composited():
            style(menu, "square")
        menu.set_reserve_toggle_size(False)
        menu.set_size_request(186, -1)
        for entry in items:
            if entry:
                text, callback = entry
                item = Gtk.MenuItem.new_with_label(text)
                item.connect("activate", lambda _, action=callback: action())
            else:
                item = Gtk.SeparatorMenuItem()
            menu.append(item)
        menu.attach_to_widget(anchor)
        menu.connect("selection-done", lambda popup: popup.destroy())
        menu.show_all()
        side = (Gdk.Gravity.SOUTH_WEST, Gdk.Gravity.NORTH_WEST)
        menu.popup_at_widget(anchor, *(side if self.edge == "top" else side[::-1]), Gtk.get_current_event())

    def tag_menu(self):
        self.popup_menu(self.compact, [(f"{n}    {TAGS[m][1]}", lambda t=n: self.use(t))
                                      for m, n in self.tags])

    def menu(self):
        entries = [("Terminal", lambda: launch([BIN / "term.sh", "--plain"]))]
        if shutil.which("rofi"):
            entries.insert(0, ("All applications", lambda: launch([BIN / "app-menu.sh", os.getenv("TOUCH_MODE", "0")])))
        if shutil.which("erm"):
            entries.append(None)
            for title, arg in [("ECAI Chat", "chat"), ("Voice", "voice"), ("Maps", "maps"),
                               ("Media", "player"), ("ECDJ", "dj"), ("Shop", "shop")]:
                entries.append((title, lambda a=arg: launch(["erm", a])))
        if not self.app.standalone:
            entries.extend([None, ("Session…", lambda: launch([BIN / "session-menu"]))])
        self.popup_menu(self.logo, entries)

    def enter(self, *_):
        if not self.hover and not self.flyout:
            self.hover = GLib.timeout_add(320, self.preview)

    def leave(self, *_):
        if self.hover:
            GLib.source_remove(self.hover)
            self.hover = 0

    def preview(self):
        self.hover = 0
        if not self.flyout and not Gtk.grab_get_current():
            self.show_world(False)

    def close_view(self):
        self.leave()
        if self.flyout:
            self.flyout.dismiss()

    def show_world(self, pin=True):
        if self.flyout and isinstance(self.content, WorldView) and not self.flyout.pinned:
            self.flyout.pin()
        else:
            self.open_view(self.clock, WorldView, pin)

    def show_activity(self):
        self.open_view(self.status, ActivityView, True)

    def open_view(self, anchor, kind, pin):
        toggle = self.flyout and isinstance(self.content, kind)
        for bar in self.app.bars:
            bar.close_view()
        if toggle:
            return
        self.content = kind(self)
        child = self.content
        if self.usable < 575:
            child = Gtk.ScrolledWindow()
            child.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
            child.set_size_request(self.content.width, max(80, self.usable - 4))
            child.add(self.content)
        self.flyout = Flyout(self, anchor, child, getattr(self.content, "find", None))
        self.flyout.open(pin)


class Panel:
    def __init__(self, options):
        self.standalone, self.edge = options.standalone, options.edge
        self.height = options.height
        self.primary = options.primary
        self.display = Gdk.Display.get_default()
        self.props = Properties(self.display)
        self.bars, self.services = [], []
        self.zones, self.pins = [], locations(options.zones.split(","))
        local_id = os.getenv("TZ") or str(Path("/etc/localtime").resolve()).partition("/zoneinfo/")[2]
        self.abroad = [z for z in self.pins if z.key != local_id.lstrip(":")]
        self.sample, self.history = Snapshot(), History()
        self.history.push(self.sample)
        self.pool = ThreadPoolExecutor(max_workers=3, thread_name_prefix="panel")
        self.sampler = Sampler()
        self.busy = set()
        self.pending = self.dirty = False
        self.running = True
        self.hooks = None
        self.hook_buf = b""
        screen = self.display.get_default_screen()
        for name in ("monitors-changed", "size-changed"):
            screen.connect(name, self.schedule)
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, sig, self.stop)
        if not self.standalone:
            self.hooks = subprocess.Popen(["herbstclient", "--idle", "--print0"],
                                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL)
            fd = self.hooks.stdout.fileno()
            os.set_blocking(fd, False)
            GLib.io_add_watch(fd, GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, self.event)
        self.schedule()
        self.poll()
        self.task(all_locations, self.set_zones)
        GLib.timeout_add_seconds(1, self.poll)
        GLib.timeout_add_seconds(10, self.schedule)

    def task(self, fn, complete):
        if fn in self.busy:
            return
        self.busy.add(fn)

        def done(future):
            self.busy.remove(fn)
            if not self.running:
                return
            try:
                value = future.result()
            except Exception as exc:
                print(f"ERM panel {fn.__name__}: {exc}", file=sys.stderr)
            else:
                complete(value)
            if fn == snapshot and self.dirty:
                self.schedule()

        self.pool.submit(fn).add_done_callback(lambda future: GLib.idle_add(done, future))

    def set_zones(self, zones):
        self.zones = zones

    def poll(self):
        self.task(self.sampler.sample, self.readings)
        instant = datetime.now(timezone.utc)
        for bar in self.bars:
            bar.tick(instant)
        return True

    def readings(self, value):
        self.sample = value
        self.history.push(value)
        for bar in self.bars:
            bar.refresh()

    def event(self, fd, condition):
        try:
            data = os.read(fd, 65536)
        except BlockingIOError:
            return True
        if not data:
            self.stop()
            return False
        *lines, self.hook_buf = (self.hook_buf + data).split(b"\0")
        for line in lines:
            event = line.partition(b"\t")[0]
            if event == b"reload" or line == b"quit_panel":
                self.stop()
                return False
            if event == b"erm_panel" and self.bars:
                bar = next((b for b in self.bars if any(m == "#" for m, _ in b.tags)), self.bars[0])
                command = {b"clock": bar.show_world, b"activity": bar.show_activity}.get(
                    line.partition(b"\t")[2])
                if command:
                    command()
            if event.startswith(b"tag_") or event in (b"focus_changed",
                                                       b"window_title_changed", b"urgent"):
                self.schedule()
        return True

    def schedule(self, *_):
        if not self.pending:
            self.pending = True
            GLib.timeout_add(75, self.request)
        return True

    def request(self):
        self.pending = False
        if self.standalone:
            screens = []
            for i in range(self.display.get_n_monitors()):
                mon = self.display.get_monitor(i)
                g, s = mon.get_geometry(), mon.get_scale_factor()
                screens.append(Monitor(i, g.x * s, g.y * s, g.width * s, g.height * s))
            self.layout((screens, {}, ""))
        else:
            self.dirty = snapshot in self.busy
            self.task(snapshot, self.layout)

    def layout(self, state):
        screens, tags, title = state
        if not screens:
            return
        primary = self.display.get_primary_monitor()
        index = self.primary
        if primary:
            g, scale = primary.get_geometry(), primary.get_scale_factor()
            index = next((m.number for m in screens if (m.x, m.y) == (g.x * scale, g.y * scale)), index)
        # Retain the first (tray-owning) window when RandR renumbers outputs.
        screens.sort(key=lambda m: m.number != index)
        while len(self.bars) > len(screens):
            self.bars.pop().destroy()
        for i, monitor in enumerate(screens):
            if i == len(self.bars):
                self.bars.append(Bar(self, i == 0))
            bar = self.bars[i]
            bar.place(monitor)
            bar.update_tags(tags.get(monitor.number, ()), title)
            bar.tick(datetime.now(timezone.utc))
        if not self.services:
            box = self.bars[0].items
            size = min(self.height - 12, 22)
            self.services = [XTray(box, size), StatusTray(box, size - 2)]

    def stop(self):
        if self.running:
            self.running = False
            Gtk.main_quit()
        return False

    def close(self):
        self.running = False
        for service in self.services:
            service.close()
        for bar in self.bars:
            bar.destroy()
        if self.hooks:
            self.hooks.terminate()
            try:
                self.hooks.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.hooks.kill()
                self.hooks.wait()
            self.hooks.stdout.close()
        self.pool.shutdown(wait=False, cancel_futures=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--edge", choices=("top", "bottom"), default="top")
    parser.add_argument("--height", type=int, default=38)
    parser.add_argument("--primary", type=int, default=0)
    parser.add_argument("--zones", default=DEFAULT_ZONES)
    parser.add_argument("--standalone", action="store_true", help="Use RandR without herbstclient")
    options = parser.parse_args()
    options.height = min(80, max(34, options.height))
    GLib.set_prgname("erm-panel")
    if not isinstance(Gdk.Display.get_default(), GdkX11.X11Display):
        print("ERM panel requires an X11 display", file=sys.stderr)
        return 78
    lock = single_instance()
    if lock is None:
        return 0
    css = Gtk.CssProvider()
    css.load_from_path(str(BASE / "panel.css"))
    Gtk.StyleContext.add_provider_for_screen(Gdk.Screen.get_default(), css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
    app = Panel(options)
    try:
        Gtk.main()
    finally:
        app.close()
        os.close(lock)
    return 0


if __name__ == "__main__":
    sys.exit(main())
