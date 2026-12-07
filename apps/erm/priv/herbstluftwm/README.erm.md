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

For a managed login, the session host sets `ERM_MANAGED_SESSION=1`, an exact
`DISPLAY` / `XAUTHORITY` pair, and `ERM_HLWM_SESSION_TOKEN`. The X11 helper then
validates only that pair. Failure never causes discovery of another login.
After tags, keybindings, rules and monitors are configured, painting is unlocked
and the activation environment is published. Autostart sets the root string
attribute `my_erm_session_ready` to the token and emits `erm_session_ready`.
ERM waits for that exact token before starting its user runtime and tmux work.
Optional panels and desktop services start after readiness.

Autostart never starts a second ERM process or invokes the legacy Python tmux
workspace launcher. Reloading the WM reapplies configuration and publishes the
same token without recreating workspaces. The X11, clipboard and window menu
helpers retain their existing Python 3 implementation.

The ERM tmux worker publishes `ERM_TMUX_PATH`, `ERM_TMUX_OUTER_SOCKET` and the
corresponding inner/config endpoint variables to the WM after reconciliation.
F11/F12 and the other named terminal shortcuts attach to the exact outer
session using `term.sh`. In a managed login a missing endpoint/session is an
error; these shortcuts cannot silently create a default or second named tmux
server. `Mod-Return` continues to open an ordinary terminal.

`bin/tmux.sh` is a compatibility entry into the same terminal helper. Outside
an ERM-managed desktop, `term.sh` retains its former standalone tmux behavior.

Readiness and user attributes use the documented herbstluftwm commands:
<https://herbstluftwm.org/herbstluftwm.html>.
