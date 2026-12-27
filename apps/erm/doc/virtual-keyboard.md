# Touch input in ERM

## Signing in with ERM DM

Selecting the password field opens the ERM keyboard when no physical typing
keyboard is detected. This includes the initial focus on phones, tablets and
desktops. If you disconnect the keyboard with the field still selected, the
prompt checks again every two seconds until it detects the change.

The sign-in field slides in from the right on a flat, full-screen background.
You can start typing immediately. Turning off GTK animations skips the slide.
Use the keyboard icon beside the field to show or hide the keyboard, even
with a hardware keyboard attached. **⌄** also hides it. Tapping the field again
follows the automatic setting. The back arrow cancels and the forward arrow
submits. The same controls work for a second verification challenge.
Messages without an input field have no keyboard controls.

The five rows fill the screen width. They take half the height in portrait,
55% in landscape and 62% on short screens under 480 logical pixels high.
Hiding the keyboard recenters the field without resizing the window.

The helper reads Linux input capabilities from `/sys/class/input` without
opening event streams. Detection covers the host, so a folded or
other-seat keyboard may still count. If device information is unavailable,
the keyboard opens. The greeter accepts `ERM_VIRTUAL_KEYBOARD=1` to always
open on focus, `0` for manual display only, and `auto` or unset for detection.
Set this in the greeter's launch environment. The button works in all modes.

## Signed-in applications

The ERM panel has two controls beside Wi-Fi. On narrow phone layouts they
sit below the battery reading.

- **Keyboard icon** shows or hides the keyboard for the focused ERM field
  without taking focus. If no editable field is selected, click once to
  show it on the next input or again to cancel. This works with Auto off.
- **Auto** is highlighted when enabled. It defaults to on and opens the
  keyboard only when no physical typing keyboard is detected. Switch it
  off for manual control. Changes apply to the current field and other
  running ERM renderers on this X11 display. The panel saves your choice under
  `$XDG_CONFIG_HOME/erm/keyboard-auto` (normally `~/.config/erm/keyboard-auto`).

With Auto on, focusing an editable GTKGS entry or text editor triggers
detection. ERM checks again about every two seconds while the field stays
focused. Unplugging the physical keyboard opens the on-screen keyboard.
Reconnecting it closes a keyboard that opened automatically. The icon can
always override detection for the current field. After hiding the keyboard,
tap the field again to resume Auto or use the icon to show it manually.
Read-only and disabled fields are ignored.

The application launcher and window selector start with search
focused. In ERM Home, tap search. Click the panel clock to pin the world
clock and focus its filter. Keyboard taps keep the popup open.

The keyboard spans the active window's monitor on X11, even for small
popups. It usually docks at the bottom and can move to the top to leave
more of the window visible. It leaves room for the panel. The window
reserves the overlap, scrolls to the field or caret and restores the space
when the keyboard closes. The keyboard follows the window between monitors.
On short screens it drops the completion row to leave room for the keys.

The X11 panel takes precedence over inherited `ERM_VIRTUAL_KEYBOARD`
settings. The PinePhone profile also uses hardware detection by default.
Linux checks the same input metadata as the sign-in prompt. If device
information is unavailable, Auto opens the keyboard to keep typing possible.
Standalone renderers retain hardware detection and the previous overrides
(`1` for always on, `0` for off, unset for detection). Other GTK backends
use the embedded keyboard. The private sign-in prompt has its own controls.

When upgrading, rebuild both the native GTKGS renderer and the Erlang code.
For an installed desktop, rebuild and install the ERM user release. Sign out
and back in to update the panel, picker and running apps together.

Tap **123** for a number pad, **#+=** for punctuation and cursor arrows,
**ABC** to return, and **Shift** for one uppercase letter. Tap **⌄** to hide the keyboard.
Return activates an entry or inserts a line break. Chat composers with
`submit_on_enter` have separate
**Send** and line-break keys.

Completions come from a small, built-in English word list. Tap a match to
insert the remaining letters at the caret. No history is collected. The
keyboard never requests completion text from a private or masked field.
Both masked and visible PAM challenges stay in the separate authentication
helper. GTKGS password fields continue to use their existing owner read
and clear protocol. The keyboard does not synthesize system-wide events
or type into non-ERM applications.

## GTKGS field options

```erlang
Amount = gtkgs:create(entry, Parent, erm_virtual_keyboard:options(numeric)),
Pin = gtkgs:create(entry, Parent, erm_virtual_keyboard:options(pin)),
true = gtkgs:read(Pin, secret),
ok = erm_virtual_keyboard:set_mode(Amount, symbols).
```

The existing `{secret, true}` and `{input_purpose, digits}` options also work.
Use `password` or `pin` at creation on a single-line entry. Switching the
keyboard layout later leaves the entry masked. Numeric mode is a layout
hint. Validate input in the application. Use `erm_virtual_keyboard:enabled/0`
to check whether the renderer supports the keyboard. Visibility depends on
focus and the activation setting. A field's existing sensitivity,
editability, selection and hardware keyboard handling still apply.

## Checks

Run `bash apps/erm/test/virtual_keyboard/run.sh` with GTK4 development headers,
Erlang/OTP 28 or 29 and a graphical session or Xvfb. Geometry and keyboard
detection tests run without GTK. With Xvfb the native checks cover portrait
and landscape phones, a scaled phone, a tablet and a desktop. They use a
synthetic input directory and disposable challenge responses. The tests
exercise focus, manual dismissal, disconnecting a hardware keyboard and
opening a monitor-wide keyboard from a small window. They do not sign in to
an account.

After building the desktop, run the picker smoke test with
`ERM_MENU_TEST_X11=1 python3 apps/erm/test/herbst_isolated/test_menu_x11.py`.
It opens both pickers and clicks virtual keys to filter and select a window.
The private GTK panel test also checks the world clock keyboard width,
manual show and hide, and retained X11 focus.
