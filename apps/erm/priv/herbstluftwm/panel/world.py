"""World clocks share a single instant, including during a DST transition."""
from __future__ import annotations

from datetime import datetime, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError, available_timezones

from widgets import AMBER, IRIS, MINT, Gtk, Pango, add, column, glyph, label, row, style

DEFAULT_ZONES = "Australia/Sydney,Asia/Kolkata,Europe/London,America/New_York"


def locations(names):
    zones = []
    for name in dict.fromkeys(n.strip() for n in names):
        try:
            zones.append(ZoneInfo(name))
        except (OSError, ZoneInfoNotFoundError, ValueError):
            continue
    return zones


def all_locations():
    # Includes the installed tzdata aliases, e.g. US/Eastern.
    return locations(sorted(available_timezones() | {"UTC"}))


def offset(dt):
    minutes = int(dt.utcoffset().total_seconds() // 60)
    h, m = divmod(abs(minutes), 60)
    return f"UTC{'+' if minutes >= 0 else '−'}{h:02d}:{m:02d}"


def city(zone):
    return zone.key.split("/")[-1].replace("_", " ")


def daylight(dt):
    # A day/night cue for local civil time, not a solar calculation.
    return 6 <= dt.hour < 18


def times(zones, instant):
    for zone in zones:
        there = instant.astimezone(zone)
        text = zone.key.replace("_", " ")
        delta = offset(there)
        terms = f"{text} {there.tzname()} {delta}".casefold().replace("−", "-")
        yield (text, delta, there.strftime("%a"), there.strftime("%H:%M"), terms)


class WorldView(Gtk.Box):
    def __init__(self, bar):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        self.bar = bar
        self.width = min(406, bar.rect[2] - 16)
        self.set_size_request(self.width, -1)
        style(self, "sheet")
        heading = add(self, row(10))
        add(heading, glyph("globe", MINT, 21))
        add(heading, label("World clock", "heading"), True)
        self.local = add(heading, label("", "accent"))
        self.pins = add(self, style(column(6), "inset"))
        self.find = add(self, Gtk.SearchEntry())
        self.find.set_placeholder_text("Search city, region or UTC offset")
        self.find.get_accessible().set_name("Filter time zones")
        self.find.connect("search-changed", self.filter_rows)
        self.find.connect("stop-search", lambda *_: self.bar.close_view())
        self.summary = add(self, label("", "kicker"))
        self.scroll = add(self, Gtk.ScrolledWindow(), True)
        self.scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        self.model = Gtk.ListStore(str, str, str, str)
        self.table = Gtk.TreeView(model=self.model, headers_visible=False, enable_search=False)
        self.table.get_accessible().set_name("Time zones, UTC offsets, weekdays and times")
        self.scroll.add(self.table)
        for idx, (size, colour) in enumerate([
                (0, "#e6edf6"), (90, "#aabaCF"), (44, "#aabacf"), (54, MINT)]):
            cell = Gtk.CellRendererText(foreground=colour, xalign=1.0 if idx else 0.0,
                                        ypad=6, xpad=3, weight=600 if idx == 3 else 400)
            if not idx:
                cell.set_property("ellipsize", Pango.EllipsizeMode.MIDDLE)
            field = Gtk.TreeViewColumn("", cell, text=idx)
            field.set_sizing(Gtk.TreeViewColumnSizing.FIXED)
            field.set_fixed_width(size or 24)
            field.set_expand(not size)
            self.table.append_column(field)
        self.table.set_has_tooltip(True)
        self.table.connect("query-tooltip", self.tooltip)
        self.find.connect("activate", self.focus_list)
        self.find.connect("button-press-event", lambda *_: self.bar.flyout.pin())
        self.minute = None
        self.update(datetime.now(timezone.utc))

    def tooltip(self, tree, x, y, keyboard, tip):
        info = tree.get_tooltip_context(x, y, keyboard)
        if info[0]:
            _, _, _, model, path, it = info
            tip.set_text(model[it][0].replace(" ", "_"))
            tree.set_tooltip_row(tip, path)
            return True
        return False

    def focus_list(self, *_):
        if len(self.model):
            self.table.grab_focus()
            self.table.set_cursor(Gtk.TreePath.new_first())

    def update(self, instant):
        zones = self.bar.app.zones
        minute = (int(instant.timestamp()) // 60, len(zones))
        if minute == self.minute:
            return
        self.minute = minute
        here = instant.astimezone()
        self.local.set_text(here.strftime("%a  %H:%M"))
        for item in self.pins.get_children():
            item.destroy()
        space = self.bar.usable
        limit = min(6, max(0, (space - 290) // 30))
        for zone in self.bar.app.pins[:limit]:
            dt = instant.astimezone(zone)
            line = add(self.pins, row(10))
            day = daylight(dt)
            add(line, glyph("day" if day else "night", AMBER if day else IRIS, 16))
            add(line, label(city(zone), "strong", clip=True), True)
            add(line, label(offset(dt), "subtle"))
            add(line, label(dt.strftime("%a"), "subtle")).set_width_chars(4)
            add(line, label(dt.strftime("%H:%M"), "strong"))
            line.set_tooltip_text(zone.key)
        has_pins = bool(self.pins.get_children())
        self.pins.set_no_show_all(not has_pins)
        self.pins.set_visible(has_pins)
        self.pins.show_all()
        self.rows = list(times(zones, instant))
        self.filter_rows(reset=False)
        self.scroll.set_size_request(-1, min(300, max(60, space - 205 - len(self.pins.get_children()) * 30)))

    def filter_rows(self, *_args, reset=True):
        query = self.find.get_text().strip().casefold().replace("_", " ").replace("−", "-")
        rows = [r[:4] for r in self.rows if query in r[4]]
        if self.rows:
            title = "MATCHING TIME ZONES" if query else "ALL TIME ZONES"
            self.summary.set_text(f"{title}    {len(rows)}")
        else:
            self.summary.set_text("LOADING TIME ZONES…")
        if reset or len(rows) != len(self.model):
            self.model.clear()
            for entry in rows:
                self.model.append(entry)
            self.scroll.get_vadjustment().set_value(0)
        else:
            # Keep keyboard selection and scroll position across minute ticks.
            for old, new in zip(self.model, rows):
                for i in range(4):
                    if old[i] != new[i]:
                        old[i] = new[i]
