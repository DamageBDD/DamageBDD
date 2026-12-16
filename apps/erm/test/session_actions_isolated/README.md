# ERM session menu checks

Run from the repository root:

```sh
python3 apps/erm/test/session_actions_isolated/test_session_menu.py
```

The production helper opens the GTKGS picker with `erm-menu session`.
If the picker is absent or returns 69, the helper tries xmessage and then
the package's xterm. All backends offer Cancel, Switch user, Restart ERM and Quit
session. The menu also lists named switch targets reported by
`erm-desktop switch-targets`. Switching invokes `erm-desktop switch-user`
with the chosen session ID, or with no argument for the generic action. Restart queues only `erm-user.service`; Quit issues `herbstclient quit`
so the owning session host performs graphical-session cleanup. The prompt
explicitly says that Quit closes the desktop and all its graphical applications.
The host observes the actual WM process lifetime independently of output pipes
inherited by surviving child processes; the menu does not start a competing
user-wide kill or logind termination path.

Command fixtures verify fixed action arguments, default/close/error cancellation,
unknown or custom input rejection, error reporting without a destructive
fallback, private choice files, and one prompt/action under repeated keypresses.
Switch checks cover the fixed CLI arguments, named target selection,
discovery failures and errors from a failed lock. Real PTY tests drive the
terminal prompt with Enter, Escape, restart, quit and switch keys. The child only records its choice; the locked parent dispatches
the action after the dialog completes successfully.

When libX11 is available, a real Xrm parser check verifies that the xmessage
Escape translation survives resource parsing. This needs no X server. A failed
notification-delivery test also verifies that action errors receive a fallback
dialog rather than silently assuming a notification was shown.

No real systemd, herbstluftwm, dialog window or graphical login is started by
these tests. They do not claim a native X11 UI check.

The helper stores a private lock directory beneath XDG_RUNTIME_DIR. Minimal X11
sessions without that variable use a validated private per-user directory in
`/tmp`. Lock files remain on disk to avoid split-lock races; temporary choice
directories are removed when their prompt closes.

The GTKGS picker returns a zero-based row index on success. A cancellation
or invalid choice leaves the desktop unchanged. The
[xmessage manual](https://xorg.freedesktop.org/archive/X11R7.5/doc/man/man1/xmessage.1.html)
documents the fallback's button exit values, default button and Escape action.
