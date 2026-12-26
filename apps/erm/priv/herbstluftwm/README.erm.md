# ERM desktop integration

ERM packages this configuration under its application `priv/herbstluftwm`
directory. The display manager starts herbstluftwm with that `autostart` path.
The uploaded desktop, touch device tags, keybindings, themes, panels and helpers
remain in use. The package contains active files only, excluding editor backups
and Python caches.

Per-user customizations remain in
`${XDG_CONFIG_HOME:-$HOME/.config}/herbstluftwm/local.sh` and `local-post.sh`.
The first is read before environment/theme selection; the second is read after
the WM configuration, before unlocking. The package does not overwrite an
existing configuration or automatically source an unrelated user `autostart`.

On desktop, Surface and PinePhone, tiled and floating windows have no WM title
bar or border. Tiled frames have no padding or gaps. To enable WM titles, add
`hc attr theme.title_when always` to `local-post.sh` and run `herbstclient reload`.

Run `herbstclient reload` or press Super+Shift+R to restore the configured
rules for open windows. Put personal `hc rule` commands in `local-post.sh`.
ERM loads these last, then applies the final rules to clients on every tag.
A window moved by hand returns to its configured tag. Windows without a
matching placement keep their tag. Native rule hooks and matching `once` rules
can fire during this pass.

Named terminals keep their tmux session IDs and follow their shortcut tags
even after their titles change. The window picker shows the monitor roles.

| Shortcut | Monitor and workspace | tmux session | Desktop tag | Touch tag |
| --- | --- | --- | --- | --- |
| F12 | Primary · Dev | `term1` | `1` | `main` |
| F11 | Secondary · System | `term0` | `4` | `code` |
| XF86Launch5 on desktop, F10 on touch | Third terminal | `term2` | `3` | `term` |

ERM matches the primary RandR output to the WM monitor by geometry. It
prefers a landscape secondary output, leaving the Hotlotus display for media
when another output is available. On the bundled Cerebrus layout this places
dev on DP-0 and system on DP-5. To choose another secondary, set
`ERM_HLWM_SECONDARY_OUTPUT=DP-3` (or your connector name) in `local.sh` and
run `herbstclient reload`.

The first reload with these roles shows both workspaces. Later reloads
correct a visible workspace on the wrong monitor and leave hidden tags
available on their shortcuts. F1 shows the web workspace and F12
returns to dev. With a single monitor both shortcuts use that screen and
keep the two workspaces on separate tags.

For a managed login, the session host sets `ERM_MANAGED_SESSION=1`, an exact
`DISPLAY` / `XAUTHORITY` pair, and `ERM_HLWM_SESSION_TOKEN`. The X11 helper then
validates only that pair. Failure never causes discovery of another login.
After tags, keybindings, rules and monitors are configured, painting is unlocked
and the activation environment is published. Autostart sets the root string
attribute `my_erm_session_ready` to the token and emits `erm_session_ready`.
ERM waits for that exact token before starting its user runtime and tmux work.
Optional panels and desktop services start after readiness.

The bundled WM starts ERM Desk on the authenticated display. Use
`erm-desk settings` for backgrounds, icons and widgets, or `erm-desk preview`
to try the layout in a window. The standalone surface can be stopped with
`erm-desk stop`. To keep it off after a reload or login, set `ERM_DESK=off`
in `local.sh` and run `herbstclient reload`. That also restores the optional
`hourwall` startup. The original `~/.wallpaper` remains available on the
X root when `feh` is installed.

Autostart never starts a second ERM user runtime or invokes the legacy Python tmux
workspace launcher. Reloading the WM reapplies configuration and publishes the
same token without recreating workspaces. The existing Python window index and browser bridge supply the window
and tab snapshot. ERM renders the picker in GTKGS.

**Super+Ctrl+D** shows the desktop on the primary monitor. Press it again
to restore that monitor's previous tag and selected window, even if you
focused another screen in between. The shortcut uses the empty `desk` tag
and creates `desk-2` only when `desk` has windows or is visible elsewhere.
It leaves occupied tags, locked monitors and other screens' windows in place.
Super+D still dismisses notifications.

F1 switches directly to tag `2` on desktop or `web` on touch. The window
manager keeps that tag's selected window, including a non-browser window.
Repeated presses leave the selection in place. On multiple displays, F1
uses the primary monitor resolved at reload. A tag already visible on
another monitor swaps onto the primary when both monitors permit it.

The ERM tmux worker publishes `ERM_TMUX_PATH`, `ERM_TMUX_OUTER_SOCKET` and the
corresponding inner/config endpoint variables to the WM after reconciliation.
F11/F12 and the other named terminal shortcuts attach to the exact outer
session using `term.sh`. Both named shortcuts and `Mod-Return` use the shared
st/xterm selection. `Mod-Return` passes `--plain`, so an ordinary shell is
available before tmux starts. Named shortcuts open a terminal before checking
the workspace. A missing endpoint/session or failed attachment displays the
reason and leaves an interactive recovery shell; it never creates a replacement
default tmux server. Retry from that shell with `bin/term.sh --attach term0`
(or the requested session name). Each retry reads the WM's current endpoint.

For SDDM recovery, installing updated helpers into the active configuration and
runtime diagnostics, see `doc/erm_terminal_launch.md` in the ERM source tree.

`bin/tmux.sh` is a compatibility entry into the same terminal helper. Named
workspaces always use ERM's published outer endpoint, including under another
desktop or when a calling shell predates publication. The installed helper no
longer runs `tmux new-session` on an unrelated default socket when the managed
session marker is absent. Use `--plain` for a terminal independent of ERM.
The xterm fallback explicitly advertises `xterm-256color`; inside tmux the
bundled common configuration uses `tmux-256color`.

An existing personal `~/.config/herbstluftwm` helper and its registered key
bindings are separate from these packaged files. Inspect `herbstclient
list_keybinds` if a key still opens `/tmp/tmux-UID/default`. Updating this package
does not rewrite personal scripts or redirect an already-open terminal. The
ERM session entry loads these packaged helpers at the next graphical login.

## Panel, tray and world clock

In an ERM-managed herbstluftwm login, `erm-user.service` starts
`erm-panel.service` for the active display. Restarting ERM starts a fresh
panel, including when the previous panel was stopped. One panel VM draws
all monitor bars with GTKGS and hosts the tray on the primary monitor.

### Start in the current session

After upgrading a running managed desktop, reload the user units and the WM
configuration. The WM publishes your panel preferences and starts the new panel
for the running ERM service.

```sh
systemctl --user daemon-reload
herbstclient reload
```

To inspect or restart just the packaged panel, use
`systemctl --user status erm-panel.service` or
`systemctl --user restart erm-panel.service`.

For a standalone source-build session, run these commands at the DamageBDD root.

```sh
make -C apps/erm/c_src/gtknode4
rebar3 compile
herbstclient emit_hook quit_panel
erl +S 2:2 +A 1 -pa _build/default/lib/erm/ebin -detached -s erm_panel main
```

Use `-noshell` in place of `-detached` for foreground diagnostics.
The launch uses your current `DISPLAY`, `XAUTHORITY` and session bus.
Use `herbstclient emit_hook quit_panel` to stop the standalone panel.
A separate X11 tray manager such as stalonetray retains its selection until
it exits. ERM waits for the selection to become available.

For development inside a running ERM shell with GTKGS already active on this
display, you can instead run the panel under that VM. Only use this mode when
the separate panel is stopped. These functions refer to the local VM.

```erlang
erm_panel:start().
erm_panel:status().
erm_panel:show(windows).
erm_panel:show(clock).
erm_panel:show(activity).
erm_panel:show(kdeconnect).
erm_panel:stop().
```

If X11 refuses a connection, `erm_panel:start()` returns
`{error,{x11_setup_failed,Reason}}` with the server's diagnostic.
Older builds reported every refusal as `x11_authorization_failed`. If
the server reports `Prohibited client endianess`, update the panel's
X11 modules together. The panel now uses native byte order, so you can
leave the X server's byte-order restriction and Xauthority file in place.

### Controls

Hover over ERM, a window title, the window count, the activity strip or a
clock to preview its menu without taking keyboard focus. Move into the dropdown to use it,
move to another control to switch previews, or move away to dismiss it.
Click the count to pin the window list. Click it again, press Escape or use
the close button to dismiss it. The ERM, activity and clock controls also pin
their dropdowns on click.

The highlighted title belongs to the focused window. Other titles follow
in order of recent use. The panel learns this order from focus changes
while it runs. On an unfocused monitor, windows on its visible tag come
first. As the tray, clocks or tags change width, the panel fits as many
titles as it can readably display. The count stays just before the system
statistics, even when there is only room for the count.

| Control | Action |
| --- | --- |
| ERM | Open applications, clipboard history, passwords, a terminal or session actions. |
| Workspace | Select a tag on its monitor. Mint indicates the current tag, blue another monitor and purple an urgent window. Small displays group tags in a menu. |
| Window titles | Hover any title to see the window list. Click a recent title to switch directly to that window. Click the highlighted title to search windows and browser tabs. |
| Window count | The same list opens with this monitor's current tag first, then a divider and windows on other tags. Each window appears once. The list expands to fit the monitor, adding columns when needed. Click a row to switch, use the arrows for overflow or open the full picker to search windows and tabs. |
| Activity or Super+Ctrl+I | Inspect CPU, memory, network, storage, uptime and available sensors. The ERM menu includes activity when the strip is hidden. |
| World clock | Hover over the local time or a pinned city. Click or press Super+Ctrl+T to pin the clock and search by city, region, abbreviation or offset, including `UTC+05:30`. Scroll to browse installed time zones. |
| KDE Connect | Hover for devices or click to pin. The first number counts connected devices and the second counts devices available to pair. |
| Wi-Fi | Click the signal icon beside the tray to choose a wireless network. Hover for the connection name and signal strength. |
| Tray | Click to activate. StatusNotifier actions include right-click menus, middle-click and wheel input when supported. The arrow cycles through crowded pages. |

The two shortcuts follow the configured primary modifier. From a terminal,
`herbstclient emit_hook erm_panel clock` and `herbstclient emit_hook erm_panel activity`
toggle the same views. The clock reads local IANA TZif files including aliases
and seasonal changes. The sun indicates 06:00–17:59 local civil time.

### Wi-Fi

In a signed-in desktop or phone session, click or tap the Wi-Fi icon beside
the tray. Select a network, enter its password if requested and press
**Connect**. The current network appears first. Select it to **Disconnect**.
Use **Rescan** to request a fresh scan. Turning Wi-Fi off affects the
computer's wireless radio. You can reopen the picker with
`herbstclient emit_hook erm_panel wifi`.

New connections are temporary unless you select **Save and auto-connect**.
This asks NetworkManager to save a profile for your account. A saved
profile uses its existing authentication settings. For hidden networks,
new enterprise profiles or saved password changes, use **Manage connections**
when the optional `nm-connection-editor` is installed.

The picker uses the system NetworkManager service and the signed-in user's
existing permissions. It prefers the connected Wi-Fi adapter. Systems
without a managed wireless adapter show its status and keep the rest
of the panel available. Passwords go through a masked GTKGS entry and
D-Bus. ERM never includes them in command arguments or panel status.

### KDE Connect

The panel uses the logged-in user's `kdeconnectd` over the session bus. The
bundled WM starts the daemon when installed. Use **Start** in the dropdown
to request D-Bus activation. A dash means the service is unavailable.
`KDE 2 · 1` means two reachable paired devices and one reachable unpaired
device. Offline devices are excluded. On compact docks look for ⇄. Below
360 pixels use the ERM menu. To open the same view from a terminal, run
`herbstclient emit_hook erm_panel kdeconnect`.

- **Refresh** asks the daemon to rediscover devices. One worker tracks all
  monitors, listens for device changes and checks the service every 30 seconds.
- **Pair** requests pairing. Compare the verification key with the other
  device before accepting. Use **Manage** (when `kdeconnect-app` is installed)
  for incoming requests, device settings, plugins and unpairing.
- **Send clipboard** asks that device's clipboard plugin to send the current
  clipboard once. ERM never reads the clipboard. Automatic sync remains a
  separate KDE Connect preference. **Ping** asks the peer to show a ping.
- **Send file…** opens the desktop portal. Select one readable local file
  and press **Send**. Cancel sends nothing. The panel cancels an open chooser
  if it sees the destination disconnect. Both send actions recheck pairing
  and reachability before submitting the request. ERM never retries a send.
- A highlighted warning on the badge means an action failed. Hover again
  to see the reason. A submitted request does not confirm delivery. Check
  KDE Connect for transfer progress and the receiving device for completion.

Install `kdeconnect` and `xdg-desktop-portal`. The ERM session selects
[ERM's GTKGS file chooser](../../doc/erm_portal.md) for portal requests.
Type to filter, move with the arrows and press Enter to send the selected
file. A mouse click selects a file and **Send** confirms it. Enable the
clipboard and share plugins on the target device. Both actions work
independently of the ERM share inbox.

In a shell **in the panel VM**, `erm_panel_kdeconnect:status().` returns
the cached devices, counts and current service state. Actions are asynchronous.
Use a device ID from that view in `erm_panel_kdeconnect:action({ping, Id}).`
The actions also include `refresh`, `{pair, Id}`, `{clipboard, Id}`, `{file, Id}`
for the chooser and `{file, Id, AbsolutePath}` for an explicit local path.

### Preferences

Set preferences in `${XDG_CONFIG_HOME:-$HOME/.config}/herbstluftwm/local.sh`
and reload the WM. A manual launch reads exported environment variables.

```sh
ERM_PANEL_EDGE=bottom
ERM_PANEL_HEIGHT=40
ERM_PANEL_ZONES=Australia/Sydney,Asia/Kolkata,Europe/London,America/New_York
```

| Variable | Default | Options |
| --- | --- | --- |
| `ERM_PANEL` | `auto` | Set `off` to disable auto-start and the panel shortcuts. |
| `ERM_KDECONNECT_INDICATOR` | `1` | Set `0` to skip launching the additional KDE tray indicator at login. The ERM widget and daemon stay active. |
| `ERM_PANEL_EDGE` | `top` | `top` or `bottom`. |
| `ERM_PANEL_HEIGHT` | `38` | 34–80 X root pixels. Surface defaults to 48. PinePhone uses 96 by default and accepts 34–128. |
| `ERM_PANEL_ZONES` | Sydney, Kolkata, London, New York | Up to six comma-separated IANA names. Wide bars show the first one or two. An empty value disables pins. |
| `ERM_DESKTOP_RELEASE` | Detected from the bundled configuration | Set the release root for a copied configuration installed outside `/opt/erm-user`. |

The Erlang X11 connection publishes EWMH dock, sticky, above, skip-pager and
skip-taskbar hints plus both struts before mapping. Keep `auto_detect_panels`
enabled. The panel follows HLWM monitor geometry and uses one idle listener.
An X selection prevents duplicate panels. XEmbed and the session-bus
StatusNotifier watcher, host and DBusMenu are implemented in Erlang. Nested
menus appear as indented entries. An existing watcher retains ownership.
Legacy X11 balloon messages are unsupported. Desktop notifications stay
with the notification daemon.

A worker reads Linux counters from `/proc` and `/sys` once a second. Missing
values appear as an em dash. Activity holds 60 readings, with separate
0–100% CPU and memory scales and a shared peak for each throughput pair.
Root filesystem capacity uses `df` directly every 30 seconds. The launcher
uses the bundled Erlang runtime and epmd. WM commands use herbstclient with
argument vectors. If available, setpriv ties the idle listener to its VM.
Program launches can use the desktop's existing helpers.

### Verification

Run the isolated Erlang tests from the repository root.

```sh
apps/erm/test/panel_otp/run.escript
```

For XEmbed, D-Bus and native multi-monitor tests, use a private session.
The tests claim tray selections and bus names including simulated KDE Connect and portal services. This command runs both
standalone and shared starts on a disposable Xvfb display that rejects
byte-swapped clients, with a private D-Bus session.

```sh
ERM_PANEL_TEST_SESSION=1 ERM_PANEL_TEST_GTK="$PWD/apps/erm/priv/bin/gtknode4" \
  dbus-run-session -- xvfb-run -a -s '-screen 0 1440x900x24 -byteswappedclients' \
  apps/erm/test/panel_otp/run.escript
```

## ERM picker

The picker floats on the focused monitor. Super is the default modifier.
Type to filter, use ↑/↓, Tab/Shift+Tab or the mouse wheel to navigate,
and use Page Up/Down to skip a page. Press Enter or click an item to
choose it. Escape, closing the window and switching focus cancel.

| Shortcut | Action |
| --- | --- |
| Super+Delete or XF86HomePage | Search applications by name, description or keyword |
| XF86Launch5 on touch | Open the application picker with larger controls |
| Super+Escape | Find a recent window or connected browser tab |
| Super+Ctrl+Escape | Search browser tabs only |
| Super+Shift+P | Type the selected password into the original X11 window |
| Super+Ctrl+V | Restore a history entry to CLIPBOARD |
| Super+Shift+V | Type the current clipboard using the existing paste helper |

HLWM keeps a dedicated GTKGS picker ready across shortcuts. Check
`herbstclient get_attr my_erm_menu` for its PID. Set `ERM_MENU_WARM=0` in
`local.sh` and reload for one-shot launches. Each window gets a single-use
floating rule before it appears. Reloading also closes an open picker.

Applications use GIO. Passwords require `pass` and `xdotool`. History
uses the existing private clipmenud v6 cache and `xclip`, with a CopyQ
fallback when no cache exists. See [the menu API and setup guide](../../doc/erm_menu.md)
for storage paths, CLI examples, testing and security considerations.

## Switching users, restarting ERM and ending the session

| Shortcut | Action |
| --- | --- |
| Ctrl+Alt+Backspace | Open the ERM session menu |
| Super+Shift+Q | Open the same session menu |
| Super+Shift+R | Reload the window-manager configuration |

The menu starts on **Cancel**. Choose **Switch user** to lock this desktop
and move to the other ERM login. If a user already has a parked session,
**Switch to <username>** goes directly to their lock screen. Both users keep
their open applications. In the terminal menu, press **S** to switch or
the displayed account number to select a specific session.

**Restart ERM** restarts `erm-user.service` and its managed panel while
the desktop stays open. **Quit session** confirms
logout: herbstluftwm exits and the ERM session host cleans up the graphical
login, closes its remaining graphical applications and returns to the display
manager. Save work first; managed tmux workspaces also end on logout. Escape
or closing the prompt cancels.
The menu uses the ERM picker. If the picker is unavailable, the session
helper tries xmessage and then the packaged xterm. It works while the ERM user runtime is unavailable. Concurrent triggers
open only one menu for the display/session.

The installed command is `/opt/erm-user/bin/erm-session-menu`. From this asset
directory it is `bin/session-menu`. A direct `herbstclient quit` retains the
WM's immediate-exit semantics; scripts that need confirmation should invoke
the menu instead.

To restart only the user runtime directly:

```sh
systemctl --user restart erm-user.service
```

Xorg and herbstluftwm belong to the separate session host. Managed tmux servers
and MPV backends use separate user services and survive the runtime restart.
Actual logout stops the session-owned services. Reloading with
`herbstclient reload` reapplies configuration without restarting the ERM VM.

The host checks the WM's actual PID/start-time identity independently of its
output pipe: surviving terminals and helpers must not prevent logout by keeping
the inherited pipe open. After stopping the graphical user services and cleaning
up its owned X server, ERM terminates the captured local logind session. That
closes remaining processes in this login without terminating the user's other
logins or unrelated background services. SDDM retains ownership of its X server.
An upgrade to this host lifecycle takes effect at the next graphical login;
restarting `erm-user.service` does not reload the separate session host.

A new managed-session clipboard daemon starts directly as `clipmenud`, so it
shares the login scope rather than outliving the desktop in a persistent user
service. An already-running daemon is left alone. To use a custom clipboard
service, start it in your existing override and give it an appropriate
`PartOf=graphical-session.target` lifetime. The ordinary nonmanaged autostart
continues to start `clipmenud.service` as before.

The XKB option `terminate:ctrl_alt_bksp` would terminate X before any prompt.
Keybinding setup queries the active keymap and, only if that option is present,
removes it while retaining the other XKB options in order. It makes no system
keyboard configuration change. The native package includes `setxkbmap` for
this operation. If querying/updating XKB fails, Ctrl+Alt+Backspace is left
unbound and the startup log explains the failure; Super+Shift+Q remains
available. An existing server termination action may still apply in that
failure case. User `local-post.sh` overrides retain their normal precedence.

## Hotlotus display and input setup

Autostart runs `bin/display-layout apply` before `herbstclient detect_monitors`.
The default `auto` profile detects Hotlotus pointer names through XInput and
checks that all four connectors and required modes from the supplied
`cerebrus.sh` are available. This is detection by input name and connector
topology, not by display EDID. An absent Hotlotus pointer, incomplete topology,
missing mode, or an additional active output outside the known profile leaves
the display layout intact. Headless sessions and missing optional commands do
not prevent the rest of the desktop from starting.

The supplied host query showed HDMI-0 connected but inactive, with the other
three displays already forming a 5560 × 1920 desktop. The detected profile
enables HDMI-0 and produces this 7480 × 1920 framebuffer:

| Output | Display mode | Rotation | Active rectangle | Role |
| --- | --- | --- | --- | --- |
| DP-5 | 1920 × 1080 | Normal | `1920x1080+0+0` | Left display |
| DP-0 | 2560 × 1440 | Normal | `2560x1440+1920+0` | Primary display |
| DP-3 | 1920 × 1080 | Left | `1080x1920+4480+0` | Portrait display |
| HDMI-0 | 1920 × 1080 | Normal | `1920x1080+5560+0` | Hotlotus display |

Outputs already using the requested mode retain their current refresh rate;
in the supplied query, DP-0 stays at **59.95 Hz**. The profile does not select
165 Hz merely because that rate is available. DP-1, DP-2 and DP-4 are switched
off only after the full profile is validated, and only if they are active.
The helper checks the change with `xrandr --dryrun`, then queries the resulting
geometry again before mapping input. Failed mode changes or an unplugged
display therefore cannot leave input mapped using the old layout.

### Input capabilities and attachment

The supplied `xinput list` showed Hotlotus IDs 14 and 15 as slave pointers
attached to the real master pointer, ID 2. The device named `hotlotus normal
Mouse` is a slave, so it cannot be used as the reattachment target. The helper
discovers the actual master relationship each time; these numeric IDs are not
hardcoded. It leaves an already correct attachment alone and ignores keyboard
devices.

That short device list does not establish whether either Hotlotus interface is
absolute or relative. The helper checks `xinput list --long` at runtime. It
maps an absolute pointer with a Coordinate Transformation Matrix calculated
from the active output's size, position and rotation within the current
framebuffer. For the layout above, the horizontal scale is `1920/7480`, the
horizontal offset is `5560/7480`, and the vertical scale is `1080/1920`.
It applies a single matrix; it does not set a speed matrix and then overwrite
it with `map-to-output`.

A relative mouse receives no coordinate matrix and keeps its existing speed
by default. `ERM_HOTLOTUS_ACCEL_SPEED` optionally sets its `libinput Accel
Speed` property when supported. Output mapping and relative pointer speed are
separate settings.

### Configuration

Set overrides in the existing per-user `local.sh` described above, then run
`herbstclient reload`. The example file documents these options:

| Setting | Default | Effect |
| --- | --- | --- |
| `ERM_HLWM_DISPLAY_PROFILE` | `auto` | `auto` requires Hotlotus input plus the complete Cerebrus topology. `cerebrus` selects that topology without requiring Hotlotus input, while still validating connectors and modes. `keep` preserves the existing layout. |
| `ERM_HOTLOTUS_OUTPUT` | `HDMI-0` | Selects the active output for Hotlotus input mapping and media placement. It does not rename the connectors in the fixed Cerebrus profile. |
| `ERM_HOTLOTUS_ENABLED` | `1` | `0` disables input property and attachment changes only. Display layout selection remains enabled. |
| `ERM_HOTLOTUS_MASTER` | `auto` | Uses the Hotlotus mouse's real master, or the sole master pointer when unambiguous. `keep` preserves attachments. An explicit name or ID must identify an actual master pointer. |
| `ERM_HOTLOTUS_ACCEL_SPEED` | Unset | Optional relative pointer acceleration from `-1` to `1`; requires the libinput property. |
| `ERM_MEDIA_ON_HOTLOTUS` | `1` | `0` disables Hotlotus-specific media placement; new ERM Media windows use the current visible tag. |

`ERM_HLWM_DISPLAY_PROFILE=keep` can still map Hotlotus input to an already
active output. To preserve both display layout and input configuration, set
both options:

```sh
ERM_HLWM_DISPLAY_PROFILE=keep
ERM_HOTLOTUS_ENABLED=0
```

Media placement has its own `ERM_MEDIA_ON_HOTLOTUS` switch.

### Inspect, apply and reload

Run these commands in a terminal in the active ERM X11 session. Obtain the
installed configuration path from the running WM:

```sh
hlwm_config=$(herbstclient getenv HLWM_CONFIG)
"$hlwm_config/bin/display-layout" status
"$hlwm_config/bin/display-layout" status --rectangle
```

`status` is read-only. Its JSON reports the selected profile, layout decision
and reason, current framebuffer, matching input devices, chosen output and
current output geometry. `status --rectangle` prints only the active Hotlotus
rectangle, such as `1920x1080+5560+0`; it prints nothing and exits unsuccessfully
when no matching pointer or active target output is available.

To run the helper directly and see its JSON result:

```sh
"$hlwm_config/bin/display-layout" apply
```

Direct helper commands use the caller's environment. A WM reload reads saved
`local.sh` options and runs the complete sequence: display/input setup, monitor
detection and media placement. Reload after changing settings or reconnecting
Hotlotus:

```sh
herbstclient reload
```

There is no background watcher or separate service for display detection.
Repeated application skips unchanged display and input settings. Python 3,
`xrandr` and `xinput` provide the helper's runtime dependencies.

### ERM Media placement

After monitor detection, autostart matches `status --rectangle` against the
rectangles returned by `herbstclient list_monitors`. It uses the matching
monitor's actual index; HDMI-0 is not assumed to be monitor 3. The named
`erm-media` rule sends class `erm_mpv` to tag `5` in desktop mode, or tag
`media` in touch mode, on that monitor. The rule uses `focus=on` and
`switchtag=on` so the media window becomes visible.

When the rectangle, monitor index or media tag changes, the reload can show
the configured media tag on that output. Later reloads return a misplaced
media window to its tag without switching the visible tag. When no Hotlotus
rectangle matches, new media windows use the current visible tag. Set
`ERM_MEDIA_ON_HOTLOTUS=0` to retain that behavior when Hotlotus is present.

Readiness and user attributes use the documented herbstluftwm commands:
<https://herbstluftwm.org/herbstluftwm.html>.
Display and input operations follow the [xrandr manual](https://xorg.freedesktop.org/archive/X11R7.5/doc/man/man1/xrandr.1.html)
and [xinput manual](https://man.archlinux.org/man/xinput.1.en).
