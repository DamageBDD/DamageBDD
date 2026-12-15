# Managed herbstluftwm checks

Run from the repository root:

```sh
python3 apps/erm/test/herbst_isolated/test_herbst.py
python3 apps/erm/test/herbst_isolated/test_terminal_launch.py
python3 apps/erm/test/herbst_isolated/test_media_visibility.py
python3 apps/erm/test/herbst_isolated/test_media_monitors.py
python3 apps/erm/test/herbst_isolated/test_rule_reload_x11.py
```

The tests execute the packaged autostart with recorded `herbstclient` and X11
commands in a temporary directory. They check that readiness follows WM rules,
unlocking and environment publication; a reload does not launch ERM or tmux;
user overrides remain intact; and missing configuration or session environment
does not report readiness.

Resolver tests verify that a managed session validates only its supplied
`DISPLAY` / `XAUTHORITY`, rejects a missing or symlinked authority file and never
discovers or falls back to another login. Terminal tests use a socket inode and
recorded tmux commands to verify an exact outer endpoint attachment with no new
server/session creation. This does not authenticate a real user or exercise a
real Xorg, greetd, systemd session or tmux server.

Keybinding tests execute the registered commands, including Super+Enter on a
system with only xterm, F11 on a single monitor, and F12 focusing the exact
existing terminal title. The terminal-child tests verify that managed launch
opens a window before probing tmux, leaves a diagnostic and an interactive shell
on endpoint/workspace/attachment failures, never creates a replacement managed
server, and can retry attachment using the WM's current endpoint and executable.
The named-helper cases also remove all inherited ERM markers and verify that
the WM's published endpoint is still used, or a recovery shell is shown when
it is absent; neither case creates a default server. Xterm launches advertise
256 colours, and the explicit plain terminal remains independent of ERM.
They also cover failed tag selection and an existing window disappearing before
it can be focused, both of which must still leave a usable terminal.

Media tests execute the packaged rules and monitor modules. They check the
visible default, actual output-rectangle
matching with reordered logical monitor indices, placement of an existing
window on a changed role, identical reloads without refocusing, opt-out, touch
tag names, a rejected placement rule and local-option export to child helpers.
These command fixtures validate the integration contract, not live WM drawing.

The optional X11 reload test starts herbstluftwm and xterm under xvfb-run on a
private display. It checks two consecutive reloads, personal rule precedence,
existing and newly opened windows, and the visible tag.
