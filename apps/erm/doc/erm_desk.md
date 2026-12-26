# ERM Desk

ERM Desk provides the icon and wallpaper layer for the ERM X11 session. It
uses an Erlang controller in a clean VM and a native GTK 3, Cairo and GIO
renderer through a private port. The panel, window manager, GTKGS node and
login process keep their existing lifecycles. Closing a preview or stopping
Desk leaves those services running.

## Try it from a checkout

Use OTP 27 or later with EUnit, Python 3.10 or later at /usr/bin/python3,
GTK 3, PyGObject and Cairo. Weather additionally uses curl with system CA
certificates. On Arch the GTK packages are gtk3, python-gobject and python-cairo.
A regular user X11 login with a session D-Bus and a file manager works best.

```sh
apps/erm/test/desk/run.sh
apps/erm/test/desk/run.sh preview
```

The first command runs offline tests. The second uses a temporary build, a
resizable window and a temporary Desktop folder. Preview preferences are
discarded when it closes. Apps, Home, Documents and Downloads still open
real locations. The preview can use the configured weather location.

For a compiled checkout, launch the actual surface with
`apps/erm/priv/herbstluftwm/bin/erm-desk start`. Use the same launcher
with `stop` to end it. It runs in the foreground on the first start.

## Installed session

The bundled herbstluftwm configuration starts Desk after WM setup. Installing
a new release leaves an existing login running. Run `herbstclient reload`
as the desktop user to load the new startup hook. To replace an older running
Desk renderer, run `erm-desk stop` before reloading. A normal reload keeps
the existing renderer and refreshes its settings.

| Command | Action |
| --- | --- |
| `erm-desk preview` | Try changes in a window |
| `erm-desk settings` | Open Background & widgets, starting the desktop in enabled ERM herbstluftwm sessions |
| `erm-desk start` | Start on this X display or refresh an existing instance |
| `erm-desk status` | Check X11 window types, stacking hints and WM ownership, and show the startup log path |
| `erm-desk stop` | End this display's instance until the next session start or WM reload |

Open **ECAI Desktop Settings** from the application menu when windows cover
the desktop. Settings opened outside a running desktop still save your choices.
Settings are stored under `$XDG_CONFIG_HOME/erm/desk.json`, normally
`~/.config/erm/desk.json`. To opt out across logins put `ERM_DESK=off` in
`~/.config/herbstluftwm/local.sh` (or the corresponding XDG config path)
and run `herbstclient reload`. The existing feh root wallpaper and optional
hourwall startup are available with Desk off.

Desk uses unmanaged DESKTOP windows below apps across tags. The panel owns
the screen edge. Switch the primary monitor to an empty tag to see the icons
without disturbing your existing windows. An explicit preview stays windowed.
On other desktops or with automatic startup disabled, opening settings while
Desk is stopped also uses a normal window.

If startup fails, run `erm-desk status` and check the log named by
`herbstclient getenv ERM_DESK_LOG`. The WM publishes `ERM_DESK_POLICY` on
reload. The renderer publishes `ERM_DESK_ACTIVE=1` and `ERM_DESK_WINDOWS`
after mapping the background windows and clears them on orderly shutdown.
The status command checks the actual windows with `xprop`. For older
renderers it can discover them with `xwininfo`.

Only use the full surface on an X11 desktop where it will own the background.
One surface covers each distinct monitor rectangle. Icons, widgets and the
dock appear on the display chosen by ERM_PANEL_PRIMARY. Desk matches the
WM monitor's physical rectangle to the GTK display, falling back to its
index and then the first monitor. It allows for the configured panel edge and height.
For a standalone session with no panel set `ERM_PANEL=off` before starting.
A session bus carries repeat commands, with a per-display file lock to
prevent duplicate desktops if D-Bus is missing.

## Everyday use

- Double-click to open on a large desktop. Tap once on a small screen or
  a Surface or PinePhone. Right-click or long-press a tile for actions.
  Open the bottom menu for desktop actions without a hover gesture.
- Click an icon to focus it. Use arrows and Enter, F2 to rename, Delete
  to request Trash with confirmation, F5 to refresh, Ctrl+H for hidden
  files and Ctrl+Shift+N for a new folder. Escape closes dialogs.
- Choose **Applications**, search and use the star to pin or unpin an
  installed app. Up to 48 pins are stored as desktop entry IDs. GIO resolves
  installed applications, localized names, icons and default file handlers.
  A .desktop file copied into the Desktop folder displays its metadata but
  cannot execute. Pin its installed application instead.
- The icon grid watches the XDG Desktop directory. Setting that directory
  to Home disables Desktop file operations. A missing directory is created
  only on a New folder action. Up to 256 entries are shown. Use **Open Desktop
  folder** for a larger folder, drag-and-drop, multiple selections or restoring
  files from Trash. File handling and trash:/// need a suitable XDG handler.
- In **Background**, choose Dawn, Dusk or Night, or a local PNG/JPEG up to
  64 MiB and 50 megapixels. Fill crops to the display. **Fit whole picture**
  preserves the full frame with margins. A Desktop picture also has a
  **Set as background** action. Your existing ~/.wallpaper is tried on
  first launch. Missing or unsupported images fall back to the built-in scene.
- Click the clock for a calendar. Start, pause or reset a 25-minute focus
  timer. Completion posts a local message and requests a desktop notification.
  Switching off the focus widget resets the timer. Tap the cat for a brief
  animation. It has no idle animation timer. The widgets can be disabled
  individually.
- Portrait mode puts the widgets above the scrollable icon grid. Landscape
  keeps a separate scrollable widget column. Controls use logical GTK pixels.
  Rotation and display changes rebuild the layout.

## Weather and privacy

No location is guessed. Only an explicit search sends a place name to
[Open-Meteo geocoding](https://open-meteo.com/en/docs/geocoding-api).
Selecting a result stores its name and coordinates locally. While Weather is
enabled, Desk sends those coordinates to the [Open-Meteo forecast service](https://open-meteo.com/)
at startup, every 30 minutes and on explicit refresh. Offline results keep
the last reading for the current session and mark it offline. Open the widget
to see the update time and wind, or choose **Forget location** to clear it.
A request already sent may finish after you disable the widget.

Weather data by [Open-Meteo](https://open-meteo.com/), place data by
[GeoNames](https://www.geonames.org/), under
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
Temperature and wind are rounded and weather codes are grouped into short
labels. The bundled [free endpoint](https://open-meteo.com/en/terms)
is for non-commercial use. Leave weather unconfigured for commercial use
unless you integrate an appropriately licensed service.

## Manual verification

1. In a test X11 login, launch twice and verify one desktop per output.
   Check `xprop` for the DESKTOP type and BELOW, STICKY, SKIP_PAGER and
   SKIP_TASKBAR states. Open a normal application and confirm it stays above.
2. Try 1440×900, 390×844, 320×568 and 740×360. Verify scrolling in the
   chooser and settings, and change orientation while the timer is running.
3. Create, rename and move a disposable folder to Trash. Check external
   file creation, pinning and persistence after restarting.
4. With weather disconnected, confirm that the clock, shortcuts and file
   operations work. Stop Desk and check that the WM and panel keep running.
