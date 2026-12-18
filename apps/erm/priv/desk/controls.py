"""Touch and keyboard controls used by the ERM Desk GTK port."""
from datetime import datetime
import calendar as dates
import os
from pathlib import Path

import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango

import art
import files
import scenery


def style(widget, name):
    for token in name.split():
        widget.get_style_context().add_class(token)
    return widget


def box(vertical=False, gap=0, css=""):
    return style(Gtk.Box(orientation=Gtk.Orientation.VERTICAL if vertical else
                         Gtk.Orientation.HORIZONTAL, spacing=gap), css)


def label(text, css="", center=False):
    w = style(Gtk.Label(label=text, xalign=.5 if center else 0), css)
    w.set_ellipsize(Pango.EllipsizeMode.END)
    w.set_max_width_chars(40)
    return w


def icon(key, size=20):
    image = Gtk.Image.new_from_icon_name(key, Gtk.IconSize.BUTTON)
    image.set_pixel_size(size)
    return image


def image_for(item, size):
    if item.kind in ("folder", "place"):
        w = Gtk.DrawingArea()
        w.set_size_request(size, size)
        w.set_halign(Gtk.Align.CENTER)
        key = "folder" if item.kind == "folder" else item.key
        w.connect("draw", lambda _, cr: art.draw(cr, key, size))
        return w
    w = Gtk.Image.new_from_gicon(item.icon, Gtk.IconSize.DIALOG)
    w.set_pixel_size(size)
    return w


def button(child, action, name, css="action"):
    w = style(Gtk.Button(), css)
    w.add(child if isinstance(child, Gtk.Widget) else label(child, center=True))
    w.get_accessible().set_name(name)
    w.set_tooltip_text(name)
    w.connect("clicked", lambda _: action())
    return w


def row_button(symbol, text, do, css="action"):
    content = box(gap=12)
    content.add(icon(symbol))
    content.pack_start(label(text), True, True, 0)
    return button(content, do, text, css)


def note(text):
    w = style(Gtk.Label(label=text, xalign=0), "note")
    w.set_line_wrap(True)
    w.set_line_wrap_mode(Pango.WrapMode.WORD_CHAR)
    w.set_max_width_chars(44)
    return w


def tick_clock(view):
    d = datetime.now()
    fmt = "%I:%M %p" if view.app.prefs["hour12"] else "%H:%M"
    view.clock.set_text(d.strftime(fmt).lstrip("0") if "%p" in fmt else d.strftime(fmt))
    view.date.set_text(d.strftime("%a, %-d %b" if view.small else "%A, %-d %B"))
    view.minute = GLib.timeout_add(60100 - d.second * 1000 - d.microsecond // 1000,
                                   tick_clock, view)
    return False


def weather_text(app):
    city = app.prefs["city"]
    data = app.forecast
    if not city:
        return "Weather", "Choose a city"
    if not data:
        return city["name"].split(",")[0], ("Unavailable" if app.stale else "Updating…")
    return (f'{data["temperature"]}°  {city["name"].split(",")[0]}',
            ("Offline · " if app.stale else "") + data["condition"])


def widgets(view, horizontal):
    app, prefs = view.app, view.app.prefs
    outer = box(True, 8 if view.small else 14)
    top = box(not horizontal, 8 if view.small else 14)
    outer.add(top)
    if horizontal:
        top.set_homogeneous(True)
    if prefs["clock"]:
        clock = box(True, 0, "clock")
        view.clock = label("", "time" + (" twelve" if prefs["hour12"] else ""), True)
        view.date = label("", "date", True)
        clock.add(view.clock)
        clock.add(view.date)
        top.pack_start(button(clock, lambda: calendar(app), "Calendar", "plain"), True, True, 0)
        tick_clock(view)
    if prefs["weather"]:
        column = box(True, 0, "glass")
        row = box(gap=8 if view.small else 12)
        size = 32 if view.small else 46
        if app.forecast:
            theme = app.forecast["icon"]
            if not Gtk.IconTheme.get_default().has_icon(theme):
                theme += "-symbolic"
            weather = icon(theme, size)
        else:
            weather = Gtk.DrawingArea()
            weather.set_size_request(size, size)
            weather.set_valign(Gtk.Align.CENTER)
            weather.connect("draw", lambda _, cr: art.draw(cr, "weather", size))
        row.add(weather)
        lines = box(True, 2)
        title, subtitle = weather_text(app)
        lines.add(label(title, "lead"))
        lines.add(label(subtitle, "sub"))
        row.pack_start(lines, True, True, 0)
        column.add(button(row, lambda: location(app), title + " · " + subtitle, "weather"))
        if app.forecast:
            link = Gtk.LinkButton.new_with_label("https://open-meteo.com/", "Open-Meteo")
            column.add(style(link, "credit"))
        top.pack_start(column, True, True, 0)
    if prefs["focus"]:
        row = box(gap=10, css="glass focus")
        view.play = button(icon("media-playback-start-symbolic"),
                           lambda: app.send("toggle"), "Start focus", "play")
        row.add(view.play)
        column = box(not horizontal, 10 if horizontal else 0)
        view.focus_text = label("Focus", "sub")
        view.count = label("", "count")
        if horizontal:
            column.add(view.count)
            column.add(view.focus_text)
        else:
            column.add(view.focus_text)
            column.add(view.count)
        row.pack_start(column, True, True, 0)
        view.reset = button(icon("view-refresh-symbolic"), lambda: app.send("reset"),
                            "Reset focus timer", "quiet")
        row.add(view.reset)
        outer.add(row)
        timer(view)
    return outer


def timer(view):
    seconds, running = view.app.timer
    view.count.set_text("%02d:%02d" % divmod(seconds, 60))
    view.reset.set_sensitive(seconds != 1500 or running)
    view.focus_text.set_text("Focusing" if running else "Focus" if seconds == 1500 else "Paused")
    key = "pause" if running else "start"
    view.play.get_child().set_from_icon_name("media-playback-" + key + "-symbolic", Gtk.IconSize.BUTTON)
    title = "Pause focus" if running else "Start focus"
    view.play.set_tooltip_text(title)
    view.play.get_accessible().set_name(title)


def pet():
    drawing = Gtk.DrawingArea()
    drawing.set_size_request(78, 64)
    drawing.frame = 0
    drawing.connect("draw", lambda _, cr: art.cat(cr, drawing.frame))

    def tick():
        drawing.frame = (drawing.frame + 1) % 21
        drawing.queue_draw()
        return drawing.frame > 0 and drawing.get_mapped()

    def play():
        if not drawing.frame:
            tick()
            GLib.timeout_add(60, tick)
    return button(drawing, play, "Wake the cat", "pet")


def toolbar(app, compact):
    bar = box(gap=2, css="glass tools")
    bar.set_halign(Gtk.Align.CENTER)
    for glyph, text, action in (
            ("view-grid-symbolic", "Applications", lambda: applications(app)),
            ("folder-new-symbolic", "New folder", lambda: edit(app)),
            ("preferences-desktop-wallpaper-symbolic", "Background", lambda: settings(app)),
            ("open-menu-symbolic", "Desktop menu", lambda: menu(app))):
        if not Gtk.IconTheme.get_default().has_icon(glyph):
            glyph = "image-x-generic-symbolic"
        if compact or text == "Desktop menu":
            w = button(icon(glyph, 22), action, text, "tool")
        else:
            w = row_button(glyph, text, action, "tool")
        bar.add(w)
    return bar


def sheet(app, title, height=520):
    """Use a normal dialog, even when the parent is an unmanaged desktop."""
    app.dismiss()
    parent = app.primary
    dialog = Gtk.Window(application=app, title=title, transient_for=parent,
                        destroy_with_parent=True, modal=True, decorated=False)
    dialog.set_type_hint(Gdk.WindowTypeHint.DIALOG)
    dialog.set_position(Gtk.WindowPosition.CENTER_ON_PARENT)
    dialog.set_default_size(min(410, max(200, parent.width - 20)),
                            min(height, max(124, parent.usable - 20)))
    dialog.set_resizable(True)
    app.dialog = dialog

    def closed(_):
        if app.dialog == dialog:
            app.dialog = None
            app.results = app.redraw_apps = None

    dialog.connect("destroy", closed)
    dialog.connect("key-press-event",
                   lambda w, e: (w.destroy() or True) if e.keyval == Gdk.KEY_Escape else False)
    root = box(True, 8, "sheet")
    head = box(gap=6)
    head.pack_start(label(title, "title"), True, True, 0)
    head.add(button(icon("window-close-symbolic"), dialog.destroy, "Close", "quiet"))
    root.add(head)
    scroller = Gtk.ScrolledWindow()
    scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
    body = box(True, 6, "body")
    scroller.add(body)
    root.pack_start(scroller, True, True, 0)
    dialog.add(root)
    style(dialog, "desk-dialog")
    return dialog, body


def show(dialog, focus=None):
    dialog.show_all()
    dialog.present()
    if focus:
        focus.grab_focus()


def calendar(app):
    dialog, body = sheet(app, "Calendar", 420)
    row = box(gap=6)
    month = label("", "lead", True)
    grid = Gtk.Grid(column_homogeneous=True, row_homogeneous=True)
    today = datetime.now()
    page = today.year * 12 + today.month - 1

    def move(delta):
        nonlocal page
        page = min(9999*12+11, max(12, page+delta))
        year, index = divmod(page, 12)
        month.set_text(datetime(year, index+1, 1).strftime("%B %Y"))
        for cell in grid.get_children():
            cell.destroy()
        for col, text in enumerate(dates.day_abbr):
            grid.attach(label(text[:2], "weekday", True), col, 0, 1, 1)
        for r, week in enumerate(dates.monthcalendar(year, index+1), 1):
            for col, day in enumerate(week):
                active = (year, index+1, day) == (today.year, today.month, today.day)
                cell = label(str(day or ""), "today" if active else "day", True)
                grid.attach(cell, col, r, 1, 1)
        grid.show_all()
    row.add(button(icon("go-previous-symbolic"), lambda: move(-1), "Previous month", "quiet"))
    row.pack_start(month, True, True, 0)
    row.add(button(icon("go-next-symbolic"), lambda: move(1), "Next month", "quiet"))
    body.add(row)
    body.add(grid)
    move(0)
    show(dialog)


def menu(app, item=None):
    actions = []
    if item:
        actions.append(("document-open-symbolic", "Open", lambda: app.open(item)))
        if item.kind == "app":
            actions.append(("list-remove-symbolic", "Unpin", lambda: app.pin(item)))
        if item.kind == "file" and item.path.suffix.lower() in (".jpg", ".jpeg", ".png"):
            actions.append(("image-x-generic-symbolic", "Set as background",
                            lambda: app.change(image=str(item.path))))
        if item.kind not in ("app", "place"):
            actions.extend([("edit-rename-symbolic", "Rename", lambda: edit(app, item)),
                            ("user-trash-symbolic", "Move to Trash…", lambda: remove(app, item))])
    else:
        actions = [("folder-open-symbolic", "Open Desktop folder", app.open_folder),
                   ("folder-new-symbolic", "New folder", lambda: edit(app)),
                   ("view-grid-symbolic", "Applications & pins", lambda: applications(app)),
                   ("preferences-system-symbolic", "Background & widgets", lambda: settings(app)),
                   ("view-refresh-symbolic", "Refresh", app.refresh)]
        selected = app.selected_item()
        if selected:
            actions.insert(0, ("view-more-symbolic", selected.name, lambda: menu(app, selected)))
    dialog, body = sheet(app, item.name if item else "Desktop", 96 + 56 * len(actions))

    def run(fn):
        dialog.destroy()
        fn()
    for glyph, name, fn in actions:
        body.add(row_button(glyph, name, lambda fn=fn: run(fn)))
    show(dialog)


def edit(app, item=None):
    if not app.folder:
        app.notice("The XDG Desktop folder is disabled.")
        return
    title = "Rename" if item else "New folder"
    dialog, body = sheet(app, title, 244)
    initial = os.fsencode(item.path.name).decode("utf-8", "replace") if item else ""
    entry = Gtk.Entry(text=initial, placeholder_text="Folder name")
    body.add(entry)
    error = note("")

    def submit(*_):
        if not save.get_sensitive():
            return
        name = entry.get_text()
        folder = app.folder
        save.set_sensitive(False)

        def failed(message):
            if app.dialog == dialog:
                save.set_sensitive(True)
                error.set_text(message)
            else:
                app.notice(message)

        def done(_):
            if app.dialog == dialog:
                dialog.destroy()
            app.refresh()
        app.work(lambda: files.rename(item, name) if item else files.create_folder(folder, name),
                 done, failed)
    entry.connect("activate", submit)
    save = button("Rename" if item else "Create folder", submit, title, "positive")
    body.add(save)
    body.add(error)
    show(dialog, entry)
    entry.select_region(0, -1)


def remove(app, item):
    dialog, body = sheet(app, "Move to Trash?", 225)
    body.add(note(os.fsencode(item.path.name).decode("utf-8", "replace")))

    def confirm():
        dialog.destroy()
        if app.sample:
            app.notice("Move to Trash is disabled in the preview.")
            return
        app.work(lambda: files.trash(item), lambda _: app.refresh())
    body.add(button("Move to Trash", confirm, "Move to Trash", "destructive"))
    show(dialog)


def applications(app):
    dialog, body = sheet(app, "Applications", 610)
    search = Gtk.SearchEntry(placeholder_text="Search applications")
    body.add(search)
    status = note("Loading applications…")
    body.add(status)
    results = box(True, 4)
    body.add(results)

    def launch(item):
        dialog.destroy()
        app.open(item)

    def redraw(*_):
        if app.dialog != dialog:
            return
        for child in results.get_children():
            child.destroy()
        key = search.get_text().casefold().strip()
        items = [i for i in app.catalog if key in i.name.casefold() or key in i.key.casefold()]
        status.set_text("Open an app or pin it to the desktop." if len(items) <= 60 else
                        "Showing 60 matches. Type to narrow the list.")
        if not items:
            status.set_text("No matching applications.")
        for item in items[:60]:
            row, content = box(gap=6), box(gap=10)
            content.add(image_for(item, 30))
            content.pack_start(label(item.name), True, True, 0)
            row.pack_start(button(content, lambda i=item: launch(i), item.name), True, True, 0)
            pinned = item.key in app.prefs["pins"]
            row.add(button(icon("starred-symbolic" if pinned else "non-starred-symbolic"),
                           lambda i=item: app.pin(i),
                           ("Unpin " if pinned else "Pin ") + item.name,
                           "positive" if pinned else "action"))
            results.add(row)
        results.show_all()

    def ready(items):
        if app.dialog == dialog:
            app.catalog = items
            app.redraw_apps = redraw
            search.connect("search-changed", redraw)
            redraw()
    app.work(files.applications, ready)
    show(dialog, search)


def location(app):
    dialog, body = sheet(app, "Weather", 505)
    city = app.prefs["city"]
    if city:
        body.add(label(city["name"], "lead"))
        if app.forecast:
            weather = app.forecast
            body.add(note(f'{weather["temperature"]} °C · {weather["condition"]} · '
                          f'{weather["wind"]} km/h wind\nUpdated {app.last_update}'))
        if app.prefs["weather"]:
            body.add(row_button("view-refresh-symbolic", "Refresh now",
                                lambda: (dialog.destroy(), app.send("refresh"))))
        body.add(row_button("edit-clear-symbolic", "Forget location",
                            lambda: (dialog.destroy(), app.change(city=None))))
    body.add(note("Search sends your city to Open-Meteo. Choosing a result saves its "
                  "coordinates and checks the weather every 30 minutes. Non-commercial use only."))
    entry = Gtk.Entry(placeholder_text="City or town", max_length=80)
    body.add(entry)
    status = note("")
    matches = box(True, 4)

    def choose(choice):
        dialog.destroy()
        app.change(city=choice, weather=True)

    def results(query, choices):
        if app.dialog != dialog:
            return
        find.set_sensitive(True)
        if query != entry.get_text().strip():
            status.set_text("Search again for the new city.")
            return
        if choices is None:
            status.set_text("Weather service unavailable. Try again later.")
        elif not choices:
            status.set_text("No matches. Try a nearby town.")
        else:
            status.set_text("Choose your location")
            for place in choices:
                matches.add(button(place["name"], lambda c=place: choose(c), place["name"]))
            matches.show_all()
            dialog.queue_draw()

    def submit(*_):
        if not find.get_sensitive():
            return
        text = entry.get_text().strip()
        if len(text) < 2 or len(text.encode()) > 128:
            status.set_text("Enter a city name of at least two characters.")
            return
        for child in matches.get_children():
            child.destroy()
        status.set_text("Looking up cities…")
        find.set_sensitive(False)
        app.send("search", city=text)

    app.results = results
    entry.connect("activate", submit)
    find = button("Search", submit, "Search cities", "positive")
    body.add(find)
    body.add(status)
    body.add(matches)
    for title, url in (("Weather by Open-Meteo", "https://open-meteo.com/"),
                       ("Locations by GeoNames", "https://www.geonames.org/"),
                       ("CC BY 4.0 · Rounded values", "https://creativecommons.org/licenses/by/4.0/")):
        body.add(style(Gtk.LinkButton.new_with_label(url, title), "link"))
    show(dialog, entry)


def settings(app):
    dialog, body = sheet(app, "Background & widgets", 685)
    swatches = box(gap=6)
    swatches.set_homogeneous(True)
    body.add(swatches)
    for key in ("dawn", "dusk", "night"):
        tile = box(True, 5)
        picture = Gtk.DrawingArea()
        picture.set_size_request(46, 50)
        picture.connect("draw", lambda w, cr, theme=key: thumbnail(w, cr, theme))
        tile.add(picture)
        tile.add(label(key.title(), center=True))
        swatches.pack_start(button(tile, lambda k=key: app.change(theme=k, image=None),
                                   key.title(), "swatch"), True, True, 0)
    body.add(row_button("image-x-generic-symbolic", "Choose a picture…", lambda: choose_image(app)))
    for key, title in [("fit", "Fit whole picture"), ("icons", "Show desktop icons"),
                       ("hidden", "Show hidden files"), ("single", "Single-click to open"),
                       ("clock", "Clock & calendar"), ("hour12", "12-hour clock"),
                       ("weather", "Weather"), ("focus", "Focus timer"), ("cat", "Desk cat")]:
        row = box(gap=6, css="option")
        toggle = Gtk.Switch(active=app.prefs[key], valign=Gtk.Align.CENTER)
        toggle.get_accessible().set_name(title)
        toggle.connect("notify::active", lambda w, _, k=key: app.change(**{k:w.get_active()}))
        row.pack_start(label(title), True, True, 0)
        row.add(toggle)
        body.add(row)
        if key == "weather":
            body.add(row_button("find-location-symbolic", "Weather location…", lambda: location(app)))
    show(dialog)


def thumbnail(w, cr, theme):
    width, height = w.get_allocated_width(), w.get_allocated_height()
    if getattr(w, "size", None) != (width, height):
        w.picture = scenery.render(width, height, theme)
        w.size = width, height
    cr.set_source_surface(w.picture)
    cr.paint()


def choose_image(app):
    # Native desktop choosers can demand more space than a rotated screen.
    if app.touch or app.primary.width < 1152 or app.primary.usable < 860:
        start = GLib.get_user_special_dir(GLib.UserDirectory.DIRECTORY_PICTURES)
        directory = Path(start) if start else Path.home() / "Pictures"
        pictures(app, directory if directory.is_dir() else Path.home())
        return
    chooser = Gtk.FileChooserNative.new("Background picture", app.dialog,
                                        Gtk.FileChooserAction.OPEN, "Choose", "Cancel")
    images = Gtk.FileFilter()
    images.set_name("PNG or JPEG pictures")
    images.add_mime_type("image/png")
    images.add_mime_type("image/jpeg")
    chooser.add_filter(images)
    chooser.set_local_only(True)
    start = GLib.get_user_special_dir(GLib.UserDirectory.DIRECTORY_PICTURES)
    if start and Path(start).is_dir():
        chooser.set_current_folder(start)
    if chooser.run() == Gtk.ResponseType.ACCEPT and chooser.get_filename():
        app.change(image=os.path.abspath(chooser.get_filename()))
    chooser.destroy()


def pictures(app, directory, offset=0):
    dialog, body = sheet(app, "Background picture", 550)
    nav = box(gap=5)
    nav.add(button(icon("go-previous-symbolic"), lambda: settings(app), "Settings", "quiet"))
    nav.add(button(icon("user-home-symbolic"), lambda: pictures(app, Path.home()), "Home", "quiet"))
    nav.add(button(icon("go-up-symbolic"), lambda: pictures(app, directory.parent),
                   "Parent folder", "quiet"))
    nav.pack_start(label(directory.name or "/"), True, True, 0)
    body.add(nav)
    status = note("Loading folder…")
    body.add(status)

    def scan():
        from itertools import islice
        with os.scandir(directory) as stream:
            entries = ((e.is_dir(), Path(e.path)) for e in stream if not e.name.startswith(".")
                       and (e.is_dir() or (e.name.lower().endswith((".png", ".jpg", ".jpeg"))
                                          and e.is_file())))
            return list(islice(entries, offset, offset + 61))

    def choose(path):
        dialog.destroy()
        app.change(image=str(path))

    def ready(entries):
        if app.dialog != dialog:
            return
        status.set_text("Choose a PNG or JPEG" if entries else "No pictures here. Try another folder.")
        if offset:
            body.add(button("Previous", lambda: pictures(app, directory, offset - 60), "Previous page"))
        for folder, path in sorted(entries[:60], key=lambda e: (not e[0], e[1].name.casefold())):
            try:
                path.name.encode("utf-8")
            except UnicodeEncodeError:
                continue
            if folder:
                body.add(row_button("folder-symbolic", path.name, lambda p=path: pictures(app, p)))
            else:
                body.add(row_button("image-x-generic-symbolic", path.name, lambda p=path: choose(p)))
        if len(entries) > 60:
            body.add(button("Next", lambda: pictures(app, directory, offset + 60), "Next page"))
        body.show_all()

    def failed(text):
        if app.dialog == dialog:
            status.set_text(text)

    app.work(scan, ready, failed)
    show(dialog)
