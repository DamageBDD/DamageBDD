"""StatusNotifier host for the ERM panel. Participate in an existing watcher
or provide one on desktops without it. Never take another watcher's name.
"""
import ctypes
import os

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, GObject, Gtk

WATCHER = "org.kde.StatusNotifierWatcher"
ROOT = "/StatusNotifierWatcher"
ITEM = "org.kde.StatusNotifierItem"
PROPS = "org.freedesktop.DBus.Properties"
HOST = f"org.kde.StatusNotifierHost-{os.getpid()}"
XML = Gio.DBusNodeInfo.new_for_xml(f"""
<node><interface name="{WATCHER}">
  <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
  <method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
  <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
  <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
  <property name="ProtocolVersion" type="i" access="read"/>
  <signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
  <signal name="StatusNotifierItemUnregistered"><arg type="s"/></signal>
  <signal name="StatusNotifierHostRegistered"/>
  <signal name="StatusNotifierHostUnregistered"/>
</interface></node>""")

# Use libdbusmenu for dynamic submenus, checkboxes and remote Event dispatch.
# The runtime library is also usable without its optional Python typelib.
try:
    _menu_lib = ctypes.CDLL("libdbusmenu-gtk3.so.4")
    _menu_lib.dbusmenu_gtkmenu_get_type.restype = ctypes.c_size_t
    _menu_lib.dbusmenu_gtkmenu_get_type()
    MENU_TYPE = GObject.type_from_name("DbusmenuGtkMenu")
except (OSError, AttributeError, RuntimeError):
    MENU_TYPE = None


def _call(bus, service, path, interface, method, args, reply="()", receive=None):
    def finish(conn, result):
        try:
            value = conn.call_finish(result)
        except GLib.Error:
            value = None
        if receive:
            receive(value)

    bus.call(service, path, interface, method, args, GLib.VariantType.new(reply),
             Gio.DBusCallFlags.NO_AUTO_START, 2000, None, finish)


def _endpoint(key):
    service, sep, suffix = key.partition("/")
    path = "/" + suffix if sep else "/StatusNotifierItem"
    if Gio.dbus_is_name(service) and GLib.Variant.is_object_path(path):
        return service, path
    return None


class _Watcher:
    def __init__(self, bus):
        self.bus = bus
        self.items = {}
        self.hosts = {}
        registry = getattr(bus, "register_object_with_closures2", bus.register_object)
        self.obj = registry(ROOT, XML.interfaces[0], self.register, self.prop, None)

    def prop(self, bus, sender, path, interface, prop):
        if prop == "RegisteredStatusNotifierItems":
            return GLib.Variant("as", list(self.items))
        if prop == "IsStatusNotifierHostRegistered":
            return GLib.Variant("b", True)  # This process is itself a host.
        return GLib.Variant("i", 0)

    def register(self, bus, sender, path, interface, method, params, request):
        name, = params.unpack()
        is_item = method == "RegisterStatusNotifierItem"
        if name.startswith("/") and is_item:
            name = sender + name
        endpoint = _endpoint(name)
        if not endpoint or (not is_item and "/" in name):
            request.return_dbus_error("org.freedesktop.DBus.Error.InvalidArgs", "Invalid service")
            return
        service, obj = endpoint
        key = service + obj if is_item else service
        group = self.items if is_item else self.hosts
        kind = "Item" if is_item else "Host"
        args = GLib.Variant("(s)", (key,)) if is_item else None

        def emit(action):
            if bus.is_closed():
                return
            bus.emit_signal(None, ROOT, WATCHER, f"StatusNotifier{kind}{action}", args)
            if is_item:
                changed = {"RegisteredStatusNotifierItems": GLib.Variant("as", list(group))}
                bus.emit_signal(None, ROOT, PROPS, "PropertiesChanged",
                                GLib.Variant("(sa{sv}as)", (WATCHER, changed, [])))

        def vanished(*_):
            if key in group:
                Gio.bus_unwatch_name(group.pop(key))
                emit("Unregistered")

        if key not in group:
            group[key] = Gio.bus_watch_name_on_connection(
                bus, service, Gio.BusNameWatcherFlags.NONE, None, vanished)
            emit("Registered")
        request.return_value(None)

    def close(self):
        self.bus.unregister_object(self.obj)
        for group in (self.items, self.hosts):
            for watch in group.values():
                Gio.bus_unwatch_name(watch)
            group.clear()


def _pixmap(images, size):
    """Read SNI network-order ARGB without expanding pixels into Python ints."""
    if images is None:
        return None
    choices = []
    for idx in range(min(images.n_children(), 64)):
        variant = images.get_child_value(idx)
        w = variant.get_child_value(0).get_int32()
        h = variant.get_child_value(1).get_int32()
        data = variant.get_child_value(2)
        if 0 < w <= 1024 and 0 < h <= 1024 and data.get_size() == 4 * w * h:
            choices.append((w, h, data))
    if not choices:
        return None
    w, h, data = min(choices, key=lambda v: abs(max(v[:2]) - size))
    argb = data.get_data_as_bytes().get_data()
    rgba = bytearray(len(argb))
    for pos in range(4):
        rgba[pos::4] = argb[(pos + 1) % 4::4]
    pixbuf = GdkPixbuf.Pixbuf.new_from_bytes(GLib.Bytes.new(bytes(rgba)),
                                            GdkPixbuf.Colorspace.RGB, True, 8, w, h, 4 * w)
    return pixbuf.scale_simple(size, size, GdkPixbuf.InterpType.BILINEAR)


def _icon(props, attention, size):
    theme = Gtk.IconTheme.get_default()
    search = props.lookup_value("IconThemePath", GLib.VariantType.new("s"))
    if search and os.path.isdir(search.get_string()):
        theme = Gtk.IconTheme.new()
        theme.prepend_search_path(search.get_string())
    for prefix in (["AttentionIcon", "Icon"] if attention else ["Icon"]):
        name = props.lookup_value(prefix + "Name", GLib.VariantType.new("s"))
        if name is not None and name.get_string():
            key = name.get_string()
            try:
                if os.path.isabs(key) and os.path.isfile(key):
                    return GdkPixbuf.Pixbuf.new_from_file_at_scale(key, size, size, True)
                info = theme.lookup_icon(key, size, Gtk.IconLookupFlags.FORCE_SIZE)
                if info and info.is_symbolic():
                    foreground = Gdk.RGBA()
                    foreground.parse("#e8eef6")
                    return info.load_symbolic(foreground, None, None, None)[0]
                if info:
                    return info.load_icon()
            except GLib.Error:
                pass
        pixmap = props.lookup_value(prefix + "Pixmap", GLib.VariantType.new("a(iiay)"))
        icon = _pixmap(pixmap, size)
        if icon:
            return icon
    return None


class _Item:
    def __init__(self, tray, service, path):
        self.bus, self.size = tray.bus, tray.size
        self.service, self.path = service, path
        self.button = Gtk.Button(relief=Gtk.ReliefStyle.NONE)
        self.button.get_style_context().add_class("tray-icon")
        self.button.set_no_show_all(True)
        self.button.set_focus_on_click(False)
        self.button.add_events(Gdk.EventMask.SCROLL_MASK)
        self.button.connect("clicked", self.activate)
        self.button.connect("button-press-event", self.press)
        self.button.connect("scroll-event", self.scroll)
        self.image = Gtk.Image()
        self.button.add(self.image)
        self.image.show()
        tray.box.pack_start(self.button, False, False, 0)
        self.menu = self.menu_path = None
        self.menu_only = self.closed = self.pending = self.dirty = False
        self.signal = self.bus.signal_subscribe(
            service, None, None, path, None, Gio.DBusSignalFlags.NONE, self.changed)
        self.refresh()

    def changed(self, bus, sender, path, interface, signal, args):
        if interface == ITEM or (interface == PROPS and signal == "PropertiesChanged"):
            self.refresh()

    def refresh(self):
        if self.pending:
            self.dirty = True
        elif not self.closed:
            self.pending = True
            _call(self.bus, self.service, self.path, PROPS, "GetAll",
                  GLib.Variant("(s)", (ITEM,)), "(a{sv})", self.render)

    def render(self, result):
        if self.closed:
            return
        self.pending = False
        if self.dirty:
            self.dirty = False
            self.refresh()
        if result is None:
            return
        props = result.get_child_value(0)

        def get(key, signature="s"):
            value = props.lookup_value(key, GLib.VariantType.new(signature))
            return value.unpack() if value is not None else None

        status = get("Status")
        attention = status == "NeedsAttention"
        style = self.button.get_style_context()
        (style.add_class if attention else style.remove_class)("attention")
        pixbuf = _icon(props, attention, self.size)
        if pixbuf:
            self.image.set_from_pixbuf(pixbuf)
        else:
            self.image.set_from_icon_name("application-x-executable-symbolic", Gtk.IconSize.MENU)
            self.image.set_pixel_size(self.size)
        tip = props.lookup_value("ToolTip", GLib.VariantType.new("(sa(iiay)ss)"))
        title = tip.get_child_value(2).get_string() if tip is not None else ""
        body = tip.get_child_value(3).get_string() if tip is not None else ""
        title = title or get("Title") or get("Id") or self.service
        text = ("Needs attention · " if attention else "") + title
        self.button.get_accessible().set_name(text)
        self.button.set_tooltip_text((text + "\n" + body).strip()[:512])
        self.menu_only = get("ItemIsMenu", "b")
        path = get("Menu", "o")
        if path != self.menu_path:
            if self.menu:
                self.menu.destroy()
            self.menu_path, self.menu = path, None
            if MENU_TYPE and path not in (None, "/", "/NO_DBUSMENU"):
                self.menu = GObject.new(MENU_TYPE, dbus_name=self.service, dbus_object=path)
        self.button.set_visible(status != "Passive")

    def action(self, name, receive=None):
        top = self.button.get_toplevel()
        _, x, y = top.get_window().get_origin()
        left, upper = self.button.translate_coordinates(top, 0, 0)
        x += left + self.button.get_allocated_width() // 2
        y += upper + self.button.get_allocated_height() // 2
        _call(self.bus, self.service, self.path, ITEM, name,
              GLib.Variant("(ii)", (x, y)), receive=receive)

    def popup(self, event):
        if self.menu:
            self.menu.popup_at_widget(self.button, Gdk.Gravity.SOUTH_EAST,
                                      Gdk.Gravity.NORTH_EAST, event)
        else:
            self.action("ContextMenu")

    def activate(self, button):
        event = Gtk.get_current_event()
        if self.menu_only:
            self.popup(event)
        else:
            # Some AppIndicators export a menu but no Activate method.
            def fallback(reply):
                if reply is None and not self.closed and self.menu:
                    self.popup(event)
            self.action("Activate", fallback)

    def press(self, button, event):
        if event.button == 3:
            self.popup(event)
        elif event.button == 2:
            self.action("SecondaryActivate")
        else:
            return False
        return True

    def scroll(self, button, event):
        direction = event.direction
        if direction == Gdk.ScrollDirection.SMOOTH:
            _, dx, dy = event.get_scroll_deltas()
            horizontal = abs(dx) > abs(dy)
            delta = round(120 * (dx if horizontal else -dy))
        else:
            horizontal = direction in (Gdk.ScrollDirection.LEFT, Gdk.ScrollDirection.RIGHT)
            delta = 120 if direction in (Gdk.ScrollDirection.UP, Gdk.ScrollDirection.RIGHT) else -120
        if delta:
            _call(self.bus, self.service, self.path, ITEM, "Scroll",
                  GLib.Variant("(is)", (delta, "horizontal" if horizontal else "vertical")))
        return True

    def close(self):
        self.closed = True
        self.bus.signal_unsubscribe(self.signal)
        if self.menu:
            self.menu.destroy()
        self.button.destroy()


class StatusTray:
    """One session-bus host per panel process, attached to the primary tray."""
    def __init__(self, box, size=18):
        self.box, self.size = box, size
        self.items = {}
        self.bus = self.owner = self.watcher = None
        self.signal = self.watch = self.claim = 0
        self.host = Gio.bus_own_name(Gio.BusType.SESSION, HOST, Gio.BusNameOwnerFlags.NONE,
                                     None, self.ready, None)

    def ready(self, bus, name):
        self.bus = bus
        self.watcher = _Watcher(bus)
        # Queue behind any pre-existing watcher, taking over only if it quits.
        self.claim = Gio.bus_own_name_on_connection(bus, WATCHER, Gio.BusNameOwnerFlags.NONE)
        self.watch = Gio.bus_watch_name_on_connection(
            bus, WATCHER, Gio.BusNameWatcherFlags.NONE, self.appeared, self.reset)

    def appeared(self, bus, name, owner):
        self.reset()
        self.owner = owner
        self.signal = bus.signal_subscribe(owner, WATCHER, None, ROOT, None,
                                           Gio.DBusSignalFlags.NONE, self.changed)
        _call(bus, owner, ROOT, WATCHER, "RegisterStatusNotifierHost",
              GLib.Variant("(s)", (HOST,)))

        def existing(reply):
            if reply is not None and self.owner == owner:
                items = reply.get_child_value(0).get_variant()
                if items.get_type_string() == "as":
                    for key in items.unpack():
                        self.add(key)

        _call(bus, owner, ROOT, PROPS, "Get",
              GLib.Variant("(ss)", (WATCHER, "RegisteredStatusNotifierItems")), "(v)", existing)

    def changed(self, bus, sender, path, interface, member, params):
        if sender != self.owner or params.get_type_string() != "(s)":
            return
        key, = params.unpack()
        if member == "StatusNotifierItemRegistered":
            self.add(key)
        elif member == "StatusNotifierItemUnregistered" and key in self.items:
            self.items.pop(key).close()

    def add(self, key):
        endpoint = _endpoint(key)
        if endpoint and key not in self.items:
            self.items[key] = _Item(self, *endpoint)

    def reset(self, *_):
        if self.signal:
            self.bus.signal_unsubscribe(self.signal)
            self.signal = 0
        self.owner = None
        for item in self.items.values():
            item.close()
        self.items.clear()

    def close(self):
        self.reset()
        if self.watch:
            Gio.bus_unwatch_name(self.watch)
            Gio.bus_unown_name(self.claim)
            self.watcher.close()
            self.watch = 0
        if self.host:
            Gio.bus_unown_name(self.host)
            self.host = 0
