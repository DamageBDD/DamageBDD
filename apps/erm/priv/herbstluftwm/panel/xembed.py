"""X11 tray manager. GTK3 owns XEmbed client layout, input and focus."""
import ctypes as C

import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkX11", "3.0")
from gi.repository import Gdk, GdkX11, GLib, Gtk


# GDK3 does not expose raw X event filters or ClientMessage to introspection.
# Use the existing GDK connection so GTK's X error traps also cover races with
# disappearing client windows. Keep calls on the GTK main loop.
_ptr, _int, _id = C.c_void_p, C.c_int, C.c_ulong
_gdk = C.CDLL("libgdk-3.so.0")
_x11 = C.CDLL("libX11.so.6")


def _bind(lib, name, result, *args):
    fn = getattr(lib, name)
    fn.argtypes, fn.restype = args, result
    return fn


_pointer = _bind(C.pythonapi, "PyCapsule_GetPointer", _ptr, C.py_object, _ptr)
_display = _bind(_gdk, "gdk_x11_display_get_xdisplay", _ptr, _ptr)
_filter = C.CFUNCTYPE(_int, _ptr, _ptr, _ptr)
_add = _bind(_gdk, "gdk_window_add_filter", None, _ptr, _filter, _ptr)
_remove = _bind(_gdk, "gdk_window_remove_filter", None, _ptr, _filter, _ptr)
_owner = _bind(_x11, "XGetSelectionOwner", _id, _ptr, _id)
_set_owner = _bind(_x11, "XSetSelectionOwner", _int, _ptr, _id, _id, _id)
_send = _bind(_x11, "XSendEvent", _int, _ptr, _id, _int, C.c_long, _ptr)
_change = _bind(_x11, "XChangeProperty", _int, _ptr, _id, _id, _id, _int, _int, _ptr, _int)
_get = _bind(_x11, "XGetWindowProperty", _int, _ptr, _id, _id, C.c_long, C.c_long,
             _int, _id, _ptr, _ptr, _ptr, _ptr, _ptr)
_free = _bind(_x11, "XFree", _int, _ptr)
_background = _bind(_x11, "XSetWindowBackground", _int, _ptr, _id, _id)
_clear = _bind(_x11, "XClearArea", _int, _ptr, _id, _int, _int, _int, _int, _int)
_visual = _bind(_x11, "XDefaultVisual", _ptr, _ptr, _int)
_visual_id = _bind(_x11, "XVisualIDFromVisual", _id, _ptr)


class _Message(C.Structure):
    # XSelectionClearEvent shares this prefix through the selection atom.
    _fields_ = [("type", _int), ("serial", _id), ("send_event", _int),
                ("display", _ptr), ("window", _id), ("atom", _id),
                ("format", _int), ("data", C.c_long * 5)]


class _Event(C.Union):
    _fields_ = [("message", _Message), ("pad", C.c_long * 24)]


CLIENT_MESSAGE, SELECTION_CLEAR = 33, 29
STRUCTURE_NOTIFY_MASK = 1 << 17
REQUEST_DOCK = 0


class _Socket(Gtk.Socket):
    """A tray client cannot enlarge the dock with its WM_NORMAL_HINTS."""

    def __init__(self, size):
        super().__init__(valign=Gtk.Align.CENTER)
        self.size = size

    def do_get_preferred_height(self):
        return self.size, self.size

    do_get_preferred_width = do_get_preferred_height


class XTray:
    """Manage a single XEmbed tray shared by all monitors on one X screen."""

    def __init__(self, box: Gtk.Box, size: int = 20):
        self.box, self.size = box, size
        self.icons = {}
        self.display = box.get_display()
        if not isinstance(self.display, GdkX11.X11Display):
            raise RuntimeError("XEmbed requires the GTK X11 backend")
        self.screen = box.get_screen()
        self.conn = _display(_pointer(self.display.__gpointer__, None))
        self.number = self.screen.get_screen_number()
        self.selection = self._atom(f"_NET_SYSTEM_TRAY_S{self.number}")
        self.opcode = self._atom("_NET_SYSTEM_TRAY_OPCODE")
        self.info = self._atom("_XEMBED_INFO")
        self.manager = self.retry = None
        self.callback = _filter(self._event)
        if self._claim():
            self.retry = GLib.timeout_add_seconds(5, self._claim)

    def _atom(self, name):
        return GdkX11.x11_get_xatom_by_name_for_display(self.display, name)

    def _claim(self):
        if _owner(self.conn, self.selection):
            return GLib.SOURCE_CONTINUE

        manager = Gtk.Invisible.new_for_screen(self.screen)
        manager.add_events(Gdk.EventMask.PROPERTY_CHANGE_MASK)
        window = manager.get_window()
        xid = window.get_xid()
        when = GdkX11.x11_get_server_time(window)
        for key, kind, value in (
            ("ORIENTATION", "CARDINAL", 0),
            ("ICON_SIZE", "CARDINAL", self.size * self.box.get_scale_factor()),
            ("VISUAL", "VISUALID", _visual_id(_visual(self.conn, self.number))),
        ):
            _change(self.conn, xid, self._atom("_NET_SYSTEM_TRAY_" + key),
                    self._atom(kind), 32, 0, C.byref(_id(value)), 1)

        # GTK's X11 tray color extension uses 16-bit R/G/B components for
        # foreground, error, warning and success in that order.
        colors = (_id * 12)(*(v * 257 for v in bytes.fromhex("e8eef6 ff967f ffca78 81ebc4")))
        _change(self.conn, xid, self._atom("_NET_SYSTEM_TRAY_COLORS"),
                self._atom("CARDINAL"), 32, 0, colors, 12)

        # Serialize check + set, even when another panel starts concurrently.
        self.display.grab()
        try:
            if not _owner(self.conn, self.selection):
                _set_owner(self.conn, self.selection, xid, when)
            owned = _owner(self.conn, self.selection) == xid
        finally:
            self.display.ungrab()
        if not owned:
            manager.destroy()
            return GLib.SOURCE_CONTINUE

        self.manager, self.retry = manager, None
        self.window = _pointer(window.__gpointer__, None)
        _add(self.window, self.callback, None)
        root = self.screen.get_root_window().get_xid()
        notice = _Event(message=_Message(type=CLIENT_MESSAGE, window=root,
                                        atom=self._atom("MANAGER"), format=32))
        notice.message.data[:3] = when, self.selection, xid
        _send(self.conn, root, False, STRUCTURE_NOTIFY_MASK, C.byref(notice))
        self.display.flush()
        return GLib.SOURCE_REMOVE

    def _event(self, raw, _event, _user):
        # GTK widget changes are deferred until outside GDK's event filter.
        message = _Message.from_address(raw)
        if message.type == SELECTION_CLEAR and message.atom == self.selection:
            GLib.idle_add(self._lost)
        elif (message.type == CLIENT_MESSAGE and message.atom == self.opcode
              and message.format == 32 and message.data[1] == REQUEST_DOCK):
            GLib.idle_add(self._dock, message.data[2] & 0xffffffff)
            return Gdk.FilterReturn.REMOVE
        return Gdk.FilterReturn.CONTINUE

    def _is_plug(self, xid):
        # A dock message must never turn an ordinary application into a tray icon.
        kind, fmt, count, remaining, data = _id(), _int(), _id(), _id(), _ptr()
        status = _get(self.conn, xid, self.info, 0, 2, False, self.info,
                      C.byref(kind), C.byref(fmt), C.byref(count), C.byref(remaining),
                      C.byref(data))
        if data:
            _free(data)
        return status == 0 and kind.value == self.info and fmt.value == 32 and count.value == 2

    def _dock(self, xid):
        if not self.manager or not xid or xid in self.icons:
            return
        if _owner(self.conn, self.selection) != self.manager.get_window().get_xid():
            return
        self.display.error_trap_push()
        try:
            if not self._is_plug(xid):
                return
            plug = GdkX11.X11Window.foreign_new_for_display(self.display, xid)
            if not plug or plug.get_window_type() != Gdk.WindowType.FOREIGN:
                return
            socket = _Socket(self.size)
            socket.set_visual(plug.get_visual())
            socket.connect("destroy", lambda _s: self.icons.pop(xid, None))
            self.icons[xid] = socket
            self.box.pack_start(socket, False, False, 0)
            socket.show()
            socket.connect_after("size-allocate", lambda obj, _: GLib.idle_add(self._redraw, obj))
            socket.add_id(xid)
            if not socket.get_plug_window():
                socket.destroy()
        finally:
            self.display.error_trap_pop_ignored()

    def _redraw(self, socket):
        # An XEmbed plug may request a parent-relative background. Without a
        # compositor, moving over an old label can leave its pixels in place.
        if not self.manager or not socket.get_realized() or socket.is_composited():
            return
        plug = socket.get_plug_window()
        if plug:
            self.display.error_trap_push()
            try:
                _background(self.conn, plug.get_xid(), 0xff11171f)
                _clear(self.conn, plug.get_xid(), 0, 0, 0, 0, True)
            finally:
                self.display.error_trap_pop_ignored()

    def _lost(self):
        if self.manager and _owner(self.conn, self.selection) != self.manager.get_window().get_xid():
            self.close()
            self.retry = GLib.timeout_add_seconds(5, self._claim)

    def close(self):
        if self.retry:
            GLib.source_remove(self.retry)
            self.retry = None
        if self.manager:
            _remove(self.window, self.callback, None)
            # GtkSocket unrealize unmaps and reparents the foreign X window
            # to the root. Never destroy the application-owned window.
            for socket in list(self.icons.values()):
                socket.destroy()
            self.manager.destroy()
            self.manager = None
            self.display.flush()
