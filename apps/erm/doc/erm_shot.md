# ERM Shot

Press **Print** or **Mod+Shift+C**, then drag a rectangle. Press **Enter**
to copy a PNG or **Ctrl+S** to save it. Use **Esc** or right-click to cancel.
The editor freezes the X screen immediately and closes after a successful export.

## Try it from the repository root

```sh
rebar3 compile
env -u ERM_DESKTOP_RELEASE apps/erm/priv/herbstluftwm/bin/screenshot.sh --probe
env -u ERM_DESKTOP_RELEASE apps/erm/priv/herbstluftwm/bin/screenshot.sh
```

The probe prints `erm` for the native editor. The temporary environment override
lets a checkout run inside a packaged session. If the compiled modules are
missing, the region launcher keeps the existing Flameshot or maim fallback.
That fallback runs only before an editor starts.

The desktop package includes `/opt/erm-user/bin/erm-shot [region|window|full]`.
Run `herbstclient reload` when the running session uses the updated config.
For an older installed release, rebuild and install your desktop package first.
A checkout build alone leaves the installed files unchanged.

## Controls

| Key | Result |
| --- | --- |
| Print or Mod+Shift+C | Start a region selection |
| Alt+Print | Start with the visible active client area selected |
| Shift+Print | Start with the entire X screen selected |
| F, W, M | Select the full screen, the original window, or the monitor under the pointer at launch |
| S | Drag a new crop while retaining the marks at their original screen positions |
| Arrow keys | Move the selection one pixel |
| Ctrl+Arrow keys | Adjust its right or bottom edge |
| Shift with either arrow command | Adjust ten pixels at a time |
| A, R, P | Draw an arrow, box, or freehand stroke |
| T | Click to place a label, type up to 120 printable ASCII characters, and press Enter to finish |
| B | Drag a solid black rectangle over sensitive pixels |
| 1–4 | Choose coral, amber, green, or cyan |
| Ctrl+Z, Ctrl+Shift+Z or Ctrl+Y | Undo or redo an annotation |
| Tab | Hide or show the toolbar |
| Enter or Ctrl+C | Copy the selected image |
| Ctrl+S | Save a timestamped PNG and print its path |
| Esc or right-click | Discard the editor without changing the clipboard or writing a screenshot |

The toolbar buttons also work with a mouse. Use Tab to draw under it.
The editor releases the keyboard and exits after three minutes of inactivity.

## Files and clipboard

The default folder is `${XDG_PICTURES_DIR:-$HOME/Pictures}/Screenshots`.
Set an absolute `ERM_SHOT_DIR` in your environment or in
`~/.config/herbstluftwm/local.sh` to change it. The editor creates files
exclusively with mode 0600 and leaves existing files intact.

Copy uses Bash, `head` and `xclip` with the `image/png` target. On Arch,
install the optional helper with `sudo pacman -S --needed xclip`.
The clipboard owner survives the editor and supports repeated pastes.
Clipboard managers can retain the exported image. Save works without xclip.

## Capture limits

This editor targets a local Xorg screen with 24-bit TrueColor and 32 bits per
pixel. The active window comes from the WM's EWMH active client at launch.
Its visible rectangle includes any overlapping windows. Xinerama supplies
monitor rectangles when available, otherwise M selects the whole X screen.
The mouse cursor is excluded. There is no Wayland portal, background capture
service or upload step.

The original and the working frame are separate X11 pixmaps. For export,
ERM recomposes annotations on the frozen photo, checks for X11 drawing
errors and reads only the selected rectangle. The PNG contains RGB pixels
without the toolbar, cursor, hidden layers or undo data.

## Isolated test

Run `apps/erm/test/shot_isolated/run.sh` from the repository root. It compiles
the Erlang modules with warnings as errors, runs EUnit and drives a disposable
Xvfb session. It needs Erlang with EUnit, Python 3 with Pillow, Xvfb,
xvfb-run, xauth, xsetroot, xmessage, xdotool, xclip and herbstluftwm.
