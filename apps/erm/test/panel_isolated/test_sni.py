"""Exercise a real SNI host and mock application on an isolated session bus."""
import os
import sys
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv/herbstluftwm/panel"))
try:
    import sni
except ImportError as error:
    raise unittest.SkipTest("The GTK 3 tray needs PyGObject") from error
from sni import Gio, GLib, Gtk


class IconTests(unittest.TestCase):
    def test_network_argb_and_size(self):
        images = GLib.Variant("a(iiay)", [
            (2, 2, b"bad"), (1, 1, bytes(4)), (2, 2, b"\xff\x11\x22\x33" * 4)])
        icon = sni._pixmap(images, 2)
        self.assertEqual(icon.get_pixels(), b"\x11\x22\x33\xff" * 4)
        self.assertIsNone(sni._pixmap(GLib.Variant("a(iiay)", [(-1, 4, b"")]), 18))

    def test_service_names(self):
        self.assertEqual(sni._endpoint("org.example.Tray"), ("org.example.Tray", "/StatusNotifierItem"))
        self.assertEqual(sni._endpoint(":1.2/item"), (":1.2", "/item"))
        self.assertIsNone(sni._endpoint("invalid/name"))
        self.assertIsNone(sni._endpoint("org.example.Tray//item"))


def private_connection():
    flags = Gio.DBusConnectionFlags
    return Gio.DBusConnection.new_for_address_sync(
        os.environ["DBUS_SESSION_BUS_ADDRESS"],
        flags.AUTHENTICATION_CLIENT | flags.MESSAGE_BUS_CONNECTION, None, None)


def wait(predicate):
    end = time.monotonic() + 3
    ctx = GLib.MainContext.default()
    while time.monotonic() < end:
        ctx.iteration(False)
        if predicate():
            return
        time.sleep(.002)
    raise AssertionError(f"Timed out waiting for {predicate}")


@unittest.skipUnless(os.environ.get("ERM_PANEL_TEST_SESSION") == "1" and os.getenv("DISPLAY")
                     and os.getenv("DBUS_SESSION_BUS_ADDRESS"),
                     "requires a private X display and session bus")
class HostTests(unittest.TestCase):
    def setUp(self):
        self.window = Gtk.Window()
        self.box = Gtk.Box()
        self.window.add(self.box)
        self.window.show_all()
        self.addCleanup(self.window.destroy)
        self.app = private_connection()
        self.addCleanup(lambda: not self.app.is_closed() and self.app.close_sync(None))
        self.calls = []
        self.props = {
            "Status": GLib.Variant("s", "Active"),
            "Title": GLib.Variant("s", "Example"),
            "IconPixmap": GLib.Variant("a(iiay)", [(1, 1, b"\xff\x11\x22\x33")]),
            "Menu": GLib.Variant("o", "/Menu"),
        }
        props = "".join(f'<property name="{k}" type="{v.get_type_string()}" access="read"/>'
                        for k, v in self.props.items())
        item = Gio.DBusNodeInfo.new_for_xml(f"""
            <node><interface name="{sni.ITEM}">{props}
            <method name="Activate"><arg type="i"/><arg type="i"/></method>
            <method name="SecondaryActivate"><arg type="i"/><arg type="i"/></method>
            <method name="Scroll"><arg type="i"/><arg type="s"/></method>
            </interface></node>""")
        menu = Gio.DBusNodeInfo.new_for_xml("""
            <node><interface name="com.canonical.dbusmenu">
            <method name="GetLayout"><arg type="i"/><arg type="i"/><arg type="as"/>
                <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method>
            <method name="GetGroupProperties"><arg type="ai"/><arg type="as"/>
                <arg type="a(ia{sv})" direction="out"/></method>
            <method name="Event"><arg type="i"/><arg type="s"/><arg type="v"/><arg type="u"/></method>
            </interface></node>""")

        def method(conn, sender, path, iface, action, params, request):
            self.calls.append((action, params.unpack()))
            if action == "GetLayout":
                child = GLib.Variant("(ia{sv}av)", (4, {"label": GLib.Variant("s", "Inspect")}, []))
                request.return_value(GLib.Variant("(u(ia{sv}av))", (1, (0, {}, [child]))))
            elif action == "GetGroupProperties":
                ids, _ = params.unpack()
                rows = [(i, {"label": GLib.Variant("s", "Inspect")}) for i in ids]
                request.return_value(GLib.Variant("(a(ia{sv}))", (rows,)))
            else:
                request.return_value(None)

        for path, info in [("/Example", item), ("/StatusNotifierItem", item), ("/Menu", menu)]:
            register = getattr(self.app, "register_object_with_closures2", self.app.register_object)
            register(path, info.interfaces[0], method,
                     lambda *args: self.props[args[-1]], None)

    def start_host(self):
        tray = sni.StatusTray(self.box)
        self.addCleanup(tray.close)
        wait(lambda: tray.owner is not None)
        return tray

    def register(self, name="/Example"):
        replies = []
        sni._call(self.app, sni.WATCHER, sni.ROOT, sni.WATCHER, "RegisterStatusNotifierItem",
                  GLib.Variant("(s)", (name,)), receive=replies.append)
        wait(lambda: replies)
        self.assertIsNotNone(replies[0])

    def test_icon_lifecycle_actions_and_menu(self):
        tray = self.start_host()
        self.register()
        self.register()
        key = self.app.get_unique_name() + "/Example"
        wait(lambda: key in tray.items and tray.items[key].button.get_mapped())
        item = tray.items[key]
        self.assertEqual(len(self.box.get_children()), 1)
        self.assertEqual(item.button.get_accessible().get_name(), "Example")
        self.assertEqual(item.image.get_pixbuf().get_width(), 18)
        item.button.clicked()
        item.action("SecondaryActivate")
        wait(lambda: {"Activate", "SecondaryActivate"} <= {m for m, _ in self.calls})
        if sni.MENU_TYPE:
            wait(lambda: item.menu.get_children())
            first = item.menu.get_children()[0]
            self.assertEqual(first.get_label(), "Inspect")
            first.activate()
            wait(lambda: any(m == "Event" and args[:2] == (4, "clicked") for m, args in self.calls))
        for status, visible in [("Passive", False), ("NeedsAttention", True)]:
            self.props["Status"] = GLib.Variant("s", status)
            self.app.emit_signal(None, "/Example", sni.ITEM, "NewStatus", GLib.Variant("(s)", (status,)))
            wait(lambda: item.button.get_visible() == visible)
        self.assertTrue(item.button.get_style_context().has_class("attention"))
        self.app.close_sync(None)
        wait(lambda: not tray.items and not self.box.get_children())

    def test_named_service_and_release(self):
        tray = self.start_host()
        service = "org.kde.StatusNotifierItem-123-1"
        owned = []
        claim = Gio.bus_own_name_on_connection(
            self.app, service, Gio.BusNameOwnerFlags.DO_NOT_QUEUE, lambda *_: owned.append(True))
        try:
            wait(lambda: owned)
            self.register(service)
            wait(lambda: self.box.get_children() and self.box.get_children()[0].get_mapped())
            self.assertIn(service + "/StatusNotifierItem", tray.items)
        finally:
            Gio.bus_unown_name(claim)
        wait(lambda: not tray.items)

    def test_existing_watcher_and_takeover(self):
        bus = private_connection()
        external = sni._Watcher(bus)
        self.addCleanup(external.close)
        names = []
        claim = Gio.bus_own_name_on_connection(
            bus, sni.WATCHER, Gio.BusNameOwnerFlags.DO_NOT_QUEUE, lambda *args: names.append(args))
        self.addCleanup(Gio.bus_unown_name, claim)
        self.addCleanup(lambda: not bus.is_closed() and bus.close_sync(None))
        wait(lambda: names)
        self.register()
        tray = self.start_host()
        self.assertEqual(tray.owner, bus.get_unique_name())
        wait(lambda: sni.HOST in external.hosts and self.box.get_children())
        bus.close_sync(None)
        wait(lambda: tray.owner == tray.bus.get_unique_name() and not tray.items)
        self.register()
        wait(lambda: self.box.get_children())


if __name__ == "__main__":
    unittest.main()
