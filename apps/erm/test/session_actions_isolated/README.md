# ERM session menu checks

Run from the repository root:

```sh
python3 apps/erm/test/session_actions_isolated/test_session_menu.py
```

The production helper uses optional rofi, then optional xmessage, then the
package's required xterm. All backends offer Cancel, Restart ERM, and Quit
session. Restart queues only `erm-user.service`; Quit issues `herbstclient quit`
so the owning session host performs graphical-session cleanup. The prompt
explicitly says that Quit closes the desktop and all its graphical applications.
The host observes the actual WM process lifetime independently of output pipes
inherited by surviving child processes; the menu does not start a competing
user-wide kill or logind termination path.

Command fixtures verify fixed action arguments, default/close/error cancellation,
unknown or custom input rejection, error reporting without a destructive
fallback, private choice files, and one prompt/action under repeated keypresses.
Real PTY tests drive the actual xterm child prompt with Enter, Escape, restart
and quit keys. The child only records its choice; the locked parent dispatches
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

Dialog interface references:

- [rofi dmenu](https://davatorium.github.io/rofi/current/rofi-dmenu.5/): numeric
  row output, no-custom selection and cancellation return values.
- [xmessage](https://xorg.freedesktop.org/archive/X11R7.5/doc/man/man1/xmessage.1.html):
  button exit values, the default button and Escape's exit action.
