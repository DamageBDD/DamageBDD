# Display layout and Hotlotus input checks

Run from the parent repository:

```sh
python3 apps/erm/test/display_layout_isolated/test_layout.py
```

The hardware query fixtures preserve the user's supplied xrandr and xinput
output: HDMI-0 is connected but inactive; DP-0, DP-3 and DP-5 form a 5560x1920
desktop; Hotlotus IDs 14 and 15 are both slave pointers attached to master 2.
The target layout enables HDMI-0 at `1920x1080+5560+0`, keeps DP-0 primary
at `2560x1440+1920+0`, keeps DP-3 rotated left at `1080x1920+4480+0`, and
keeps DP-5 at `1920x1080+0+0`. The resulting framebuffer is 7480x1920.
The tests require DP-0 to retain its captured 59.95 Hz rate, even though its
mode list also offers higher refresh rates.

The detailed absolute/relative classes and properties are synthetic because
those details were not supplied from the host. The fixture models ID 14 as
absolute and ID 15 as relative to exercise both branches; this is not a claim
about their actual capabilities. The runtime helper checks those capabilities
with `xinput list --long` and discovers attachment targets from actual master
pointer entries. The captured device names and connector topology provide
detection; no EDID identification is implemented.

Tests run the shipped helper through stateful command fixtures. They verify
enabling HDMI-0, preserving current display modes/refresh, detection before
herbst monitor assignment, idempotent reloads, absolute pointer matrices,
relative-speed opt-in, safe master selection, ignored keyboards, status output,
partial topologies, missing tools, failed mode sets, hot-unplug, and reused
input IDs. No live display, physical input device, login or service is changed.

`status` returns read-only JSON; `status --rectangle` returns only the active
Hotlotus rectangle for subsequent WM monitor matching. `apply` performs the
validated layout and input changes. Both modes are exercised through command
fixtures rather than the workstation's installed X11 utilities. The normal
autostart runs `apply` before `detect_monitors`; there is no watcher. A user
runs `herbstclient reload` after hotplug or a saved configuration change.

Configuration separates the effects: `ERM_HOTLOTUS_ENABLED=0` disables input
changes only, while `ERM_HLWM_DISPLAY_PROFILE=keep` preserves display layout
but can still map input to an active output. Setting both preserves layout and
input. The WM separately controls media placement with
`ERM_MEDIA_ON_HOTLOTUS=0`; its monitor rule matches geometry rather than
assuming a fixed monitor index. See the packaged `README.erm.md` for active
session commands, the complete settings table and media routing behavior.
