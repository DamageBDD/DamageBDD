"""Small GTK widgets shared by the dock and the two detail views."""
from __future__ import annotations

import io
import math

import cairo
import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkX11", "3.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gtk, Pango


MINT = "#81ebc4"
BLUE = "#83c5ff"
IRIS = "#b9acff"
AMBER = "#ffca78"
DIM = "#91a2b9"
TRACK = "#354155"


def style(widget, *classes):
    for name in classes:
        if name:
            widget.get_style_context().add_class(name)
    return widget


def label(text="", css="", align=0, clip=False):
    obj = style(Gtk.Label(label=text, xalign=align), css)
    if clip:
        obj.set_ellipsize(Pango.EllipsizeMode.END)
        obj.set_max_width_chars(1)
        obj.set_single_line_mode(True)
    return obj


def row(gap=0):
    return Gtk.Box(spacing=gap)


def column(gap=0):
    return Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=gap)


def add(box, child, expand=False):
    box.pack_start(child, expand, True, 0)
    return child


def button(child, description, action, css="", tooltip=True):
    obj = style(Gtk.Button(relief=Gtk.ReliefStyle.NONE), css)
    obj.add(child)
    obj.get_accessible().set_name(description)
    if tooltip:
        obj.set_tooltip_text(description)
    obj.connect("clicked", lambda _: action())
    return obj


def rgb(color):
    return tuple(n / 255 for n in bytes.fromhex(color.lstrip("#")))


def picture(width, height, paint):
    """Render small transparent graphics without a separate GI Cairo binding."""
    image = cairo.ImageSurface(cairo.FORMAT_ARGB32, width, height)
    cr = cairo.Context(image)
    cr.set_line_cap(cairo.LINE_CAP_ROUND)
    cr.set_line_join(cairo.LINE_JOIN_ROUND)
    paint(cr)
    # Cairo's ARGB is premultiplied and native-endian, unlike GdkPixbuf RGBA.
    buf = io.BytesIO()
    image.write_to_png(buf)
    loader = GdkPixbuf.PixbufLoader.new_with_type("png")
    loader.write(buf.getvalue())
    loader.close()
    return loader.get_pixbuf()


def glyph(name, color=DIM, size=18):
    def draw(cr):
        cr.scale(size / 20, size / 20)
        cr.set_source_rgb(*rgb(color))
        cr.set_line_width(1.55)
        if name == "erm":
            for x, y, n in [(3, 3, 16), (1, 9, 12), (0, 15, 16)]:
                cr.move_to(x, y)
                cr.rel_line_to(n, 0)
                cr.rel_line_to(-1.6, 3)
                cr.rel_line_to(-n, 0)
                cr.fill()
        elif name == "globe":
            cr.arc(10, 10, 8, 0, math.tau)
            cr.stroke()
            cr.save()
            cr.translate(10, 10)
            cr.scale(.46, 1)
            cr.arc(0, 0, 8, 0, math.tau)
            cr.restore()
            cr.move_to(2, 10)
            cr.line_to(18, 10)
            cr.stroke()
        elif name == "pulse":
            for x, y in [(1, 10), (5, 10), (8, 3), (12, 17), (15, 10), (19, 10)]:
                cr.line_to(x, y)
            cr.stroke()
        elif name == "battery":
            cr.rectangle(1.5, 5, 15, 10)
            cr.move_to(19, 9)
            cr.line_to(19, 11)
            cr.stroke()
        elif name == "windows":
            cr.rectangle(2, 3, 16, 14)
            cr.move_to(8, 3)
            cr.line_to(8, 17)
            cr.stroke()
        elif name in ("day", "night"):
            if name == "day":
                cr.arc(10, 10, 4, 0, math.tau)
                cr.fill()
                cr.translate(10, 10)
                for _ in range(8):
                    cr.rotate(math.pi / 4)
                    cr.move_to(6.5, 0)
                    cr.line_to(8.5, 0)
                    cr.stroke()
            else:
                cr.arc(10, 10, 8, .24, 4.47)
                cr.curve_to(5, 9, 11, 15, 17.8, 11.9)
                cr.fill()
    return Gtk.Image.new_from_pixbuf(picture(size, size, draw))


class Flyout(Gtk.Window):
    """Preview on hover without focus. An explicit click enables keyboard use."""
    def __init__(self, bar, anchor, content, focus=None):
        super().__init__(type=Gtk.WindowType.POPUP)
        self.set_transient_for(bar)
        self.set_type_hint(Gdk.WindowTypeHint.POPUP_MENU)
        self.set_resizable(False)
        self.bar, self.anchor, self.focus_widget = bar, anchor, focus
        self.pinned = False
        self.outside = 0
        style(self, "erm", "flyout")
        screen = self.get_screen()
        if screen.is_composited() and screen.get_rgba_visual():
            self.set_visual(screen.get_rgba_visual())
        else:
            style(self, "square")
        self.add(content)
        self.connect("key-press-event", self.on_key)
        self.connect("button-press-event", self.on_press)
        self.connect("grab-broken-event", lambda *_: self.dismiss())
        self.connect("size-allocate", self.place)
        self.connect("destroy", self.cleanup)

    def place(self, *_):
        x, y = self.bar.get_position()
        w, h = self.get_size()
        width, height = self.bar.get_size()
        ax, _ = self.anchor.translate_coordinates(self.bar, 0, 0)
        self.move(x + max(0, min(ax + self.anchor.get_allocated_width() - w, width - w - 6)),
                  y + height if self.bar.edge == "top" else y - h)

    def open(self, pin):
        self.show_all()
        self.place()
        if pin:
            self.pin()
        else:
            GLib.timeout_add(100, self.watch_pointer)

    def pin(self):
        if self.pinned:
            return
        self.seat = self.get_display().get_default_seat()
        status = self.seat.grab(self.get_window(), Gdk.SeatCapabilities.ALL,
                                True, None, None, None, None)
        if status != Gdk.GrabStatus.SUCCESS:
            self.dismiss()
            return
        self.grab_add()
        self.pinned = True
        if self.focus_widget:
            self.focus_widget.grab_focus()

    def on_key(self, _, event):
        if event.keyval == Gdk.KEY_Escape:
            self.dismiss()
            return True
        return False

    def on_press(self, _, event):
        x, y = self.get_position()
        w, h = self.get_size()
        if not (x <= event.x_root < x + w and y <= event.y_root < y + h):
            self.dismiss()
            return True
        self.pin()
        return False

    def watch_pointer(self):
        if self.bar.flyout != self or self.pinned:
            return False
        _, px, py = self.get_display().get_default_seat().get_pointer().get_position()
        x, y = self.get_position()
        w, h = self.get_size()
        bx, by = self.bar.get_position()
        ax, _ = self.anchor.translate_coordinates(self.bar, 0, 0)
        inside = (x <= px < x + w and y <= py < y + h) or (
            bx + ax <= px < bx + ax + self.anchor.get_allocated_width()
            and by <= py < by + self.bar.get_allocated_height())
        self.outside = 0 if inside else self.outside + 1
        if self.outside >= 3:
            self.dismiss()
            return False
        return True

    def dismiss(self):
        self.destroy()

    def cleanup(self, *_):
        if self.pinned:
            self.pinned = False
            self.grab_remove()
            self.seat.ungrab()
        self.bar.flyout = self.bar.content = None
