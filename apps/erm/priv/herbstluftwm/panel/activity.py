"""Compact live activity strip and a larger, shared history view."""
from __future__ import annotations

from collections import deque

import cairo

from widgets import (AMBER, BLUE, DIM, IRIS, MINT, TRACK, Gtk, add, column, glyph,
                     label, picture, rgb, row, style)

SAMPLES = 60


def pct(n):
    return "—" if n is None else f"{n:.0f}%"


def quantity(n):
    if n is None:
        return "—"
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return f"{n:.0f} {unit}" if n >= 100 or float(n).is_integer() else f"{n:.1f} {unit}"
        n /= 1024


def rate(n):
    return quantity(n) + "/s" if n is not None else "—"


def uptime(n):
    if n is None:
        return "—"
    days, rem = divmod(int(n), 86400)
    return (f"{days}d " if days else "") + f"{rem // 3600}h {rem % 3600 // 60}m"


def meter(value, colour=IRIS):
    def paint(cr):
        for i in range(12):
            cr.set_source_rgb(*rgb(colour if value is not None and i < round(value * .12) else TRACK))
            cr.rectangle(i * 4, 2, 2.5, 13)
            cr.fill()
    return picture(47, 17, paint)


def chart(series, width, height, limit=None):
    """Shared scale for overlaid rates. Never draw through a missing sample."""
    peak = limit or max(1, max((v for data, _ in series for v in data if v is not None), default=1))

    def paint(cr):
        cr.set_line_width(1)
        cr.set_source_rgb(*rgb(TRACK))
        for i in (range(1, 4) if height > 24 else (3,)):
            y = int((height - 3) * i / 3) + .5
            cr.move_to(0, y)
            cr.line_to(width, y)
        cr.stroke()
        cr.set_line_width(1.6)
        for data, colour in series:
            tint = cairo.LinearGradient(0, 0, 0, height)
            tint.add_color_stop_rgba(0, *rgb(colour), .34)
            tint.add_color_stop_rgba(1, *rgb(colour), .015)
            first = None
            for i, value in enumerate([*data, None]):
                if value is not None:
                    x = width - 1 - (len(data) - i - 1) * (width - 2) / (SAMPLES - 1)
                    if first is None:
                        first = x
                    cr.line_to(x, height - 3 - (height - 5) * value / peak)
                elif first is not None:
                    line = cr.copy_path()
                    cr.line_to(x, height - 2)
                    cr.line_to(first, height - 2)
                    cr.set_source(tint)
                    cr.fill()
                    cr.append_path(line)
                    cr.set_source_rgb(*rgb(colour))
                    cr.stroke()
                    first = None
    return picture(width, height, paint)


class History:
    def __init__(self):
        self.data = {name: deque(maxlen=SAMPLES) for name in ("cpu", "rx", "tx", "read", "write")}

    def push(self, sample):
        for name, points in self.data.items():
            points.append(getattr(sample, name))
        self.cpu = chart([(self.data["cpu"], MINT)], 56, 19, 100)
        self.memory = meter(sample.memory)
        self.net = chart([(self.data["tx"], AMBER), (self.data["rx"], BLUE)], 54, 19)


class Strip(Gtk.Box):
    def __init__(self):
        super().__init__(spacing=12)
        self.pulse = add(self, glyph("pulse", MINT))
        self.cpu_group = add(self, row(5))
        add(self.cpu_group, label("CPU", "kicker"))
        self.cpu = add(self.cpu_group, label("", "mint"))
        self.cpu.set_width_chars(4)
        self.graph = add(self.cpu_group, Gtk.Image())
        self.ram_group = add(self, row(5))
        add(self.ram_group, label("RAM", "kicker"))
        self.ram = add(self.ram_group, label("", "iris"))
        self.ram.set_width_chars(4)
        self.memory = add(self.ram_group, Gtk.Image())
        self.net_group = add(self, row(6))
        self.net = add(self.net_group, Gtk.Image())
        self.down = add(self.net_group, label("", "sky"))
        self.down.set_width_chars(12)
        self.up = add(self.net_group, label("", "amber"))
        self.up.set_width_chars(12)
        self.temp = add(self, label("", "subtle"))
        self.power = add(self, row(5))
        add(self.power, glyph("battery", MINT, 16))
        self.charge = add(self.power, label("", "strong"))

    def update(self, s, history):
        self.cpu.set_text(pct(s.cpu))
        self.ram.set_text(pct(s.memory))
        self.graph.set_from_pixbuf(history.cpu)
        self.memory.set_from_pixbuf(history.memory)
        self.net.set_from_pixbuf(history.net)
        self.down.set_text("↓ " + rate(s.rx))
        self.up.set_text("↑ " + rate(s.tx))
        self.temp.set_text("" if s.temperature is None else f"{s.temperature:.0f}°C")
        self.charge.set_text(("+" if s.battery_status == "Charging" else "") + pct(s.battery))
        ctx = self.charge.get_style_context()
        low = s.battery is not None and s.battery < 20 and s.battery_status == "Discharging"
        (ctx.add_class if low else ctx.remove_class)("low")
        self.power.set_visible(s.battery is not None and self.room >= 150)
        self.temp.set_visible(s.temperature is not None and self.room >= 680)
        self.net_group.set_visible(bool(s.interfaces) and self.room >= 390)

    def adapt(self, room):
        self.room = room
        self.pulse.set_visible(room < 115)
        self.cpu_group.set_visible(room >= 115)
        self.graph.set_visible(room >= 210)
        self.ram_group.set_visible(room >= 310)
        self.memory.set_visible(room >= 470)
        self.net.set_visible(room >= 560)
        self.up.set_visible(room >= 620)


class ActivityView(Gtk.Box):
    def __init__(self, bar):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        style(self, "sheet")
        self.bar = bar
        self.width = min(414, bar.rect[2] - 18)
        self.set_size_request(self.width, -1)
        head = add(self, row(9))
        add(head, glyph("pulse", MINT, 21))
        add(head, label("System activity", "heading"), True)
        self.since = add(head, label("", "subtle"))
        box = add(self, column(10))
        self.values, self.charts = {}, {}
        for title, key, css in [("Processor", "cpu", "mint"), ("Memory", "ram", "iris"),
                                ("Network", "net", "sky"), ("Storage", "disk", "amber")]:
            group = add(box, style(column(7), "inset"))
            line = add(group, row(6))
            add(line, label(title, "strong"), True)
            self.values[key] = add(line, label("", "iris" if key == "disk" else css))
            if key in ("net", "disk"):
                self.values[key + "_second"] = add(line, label("", "amber"))
            self.charts[key] = add(group, Gtk.Image())
            self.values[key + "_info"] = add(group, label("", "subtle", clip=True))
        self.foot = add(self, label("", "subtle", clip=True))
        self.update()

    def update(self):
        s, data = self.bar.app.sample, self.bar.app.history.data
        self.since.set_text("Up " + uptime(s.uptime))
        self.values["cpu"].set_text(pct(s.cpu) + (f"    {s.temperature:.0f}°C" if s.temperature else ""))
        load = "   ".join(f"{n:.2f}" for n in s.load) if s.load else "—"
        self.values["cpu_info"].set_text("Load   1 / 5 / 15 min      " + load)
        self.values["ram"].set_text(pct(s.memory))
        self.values["ram_info"].set_text(f"{quantity(s.mem_available)} available of {quantity(s.mem_total)}")
        self.values["net"].set_text(f"↓ {rate(s.rx)}")
        self.values["net_second"].set_text(f"↑ {rate(s.tx)}")
        self.values["net_info"].set_text(", ".join(s.interfaces) or "No active network interface")
        self.values["disk"].set_text(f"Read {rate(s.read)}")
        self.values["disk_second"].set_text(f"Write {rate(s.write)}")
        self.values["disk_info"].set_text(f"Root   {pct(s.disk)} used     {quantity(s.disk_free)} free of {quantity(s.disk_total)}")
        extra = f"     Battery {pct(s.battery)}  {s.battery_status or ''}" if s.battery is not None else ""
        self.foot.set_text(f"Last {len(data['cpu'])} samples" + extra)
        def usage(cr):
            for i in range(50):
                filled = s.memory is not None and i < round(s.memory / 2)
                cr.set_source_rgb(*rgb(IRIS if filled else TRACK))
                step = (self.width - 64) / 50
                cr.rectangle(round(i * step), 0, round(step) - 2, 9)
                cr.fill()

        self.charts["ram"].set_from_pixbuf(picture(self.width - 64, 9, usage))
        h = max(14, min(54, (self.bar.usable - 430) // 3))
        for key, lines in [("cpu", [("cpu", MINT)]), ("net", [("tx", AMBER), ("rx", BLUE)]),
                           ("disk", [("write", AMBER), ("read", IRIS)])]:
            art = chart([(data[name], c) for name, c in lines], self.width - 64, h,
                        100 if key == "cpu" else None)
            self.charts[key].set_from_pixbuf(art)
