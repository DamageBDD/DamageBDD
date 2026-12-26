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

On Linux, focusing an editable GTKGS entry or text editor opens the keyboard
when a physical typing keyboard is missing. This works on desktop, tablet
and phone layouts. Disconnecting a keyboard while editing triggers the same
check within a few seconds. A touchscreen or pen tap can open the keyboard
even with a physical keyboard attached. Read-only and disabled fields are
ignored.

The application and window pickers start with search focused. In ERM Home,
tap search to begin. Click the panel clock to pin the world clock and focus
its filter. Keyboard taps keep that popup open.

On X11 the keyboard spans the active window's monitor, even for a narrow
popup. It normally docks at the bottom. For windows near the bottom it can
use the top to leave more content visible. The active window reserves the
overlap, scrolls to the current field or caret and restores the space when
the keyboard closes. The keyboard follows the window between monitors.
On short screens it drops the completion row to leave room for the keys.
Other GTK backends use the embedded keyboard.

Set `ERM_VIRTUAL_KEYBOARD=1` before starting ERM to always show the keyboard on
focus, including with a physical keyboard. Set it to `0` to disable the GTKGS
keyboard. Leave it unset for automatic detection. The
[PinePhone session](../packaging/desktop/pinephone/README.md) enables it
explicitly. The ERM application setting `{virtual_keyboard, true}` or
`{virtual_keyboard, false}` overrides the inherited environment, and an
explicit per-port value takes precedence over both.

Tap **123** for a number pad, **#+=** for punctuation and cursor arrows,
**ABC** to return, and **Shift** for one uppercase letter. Tap **⌄** to hide the keyboard.
Tap the field again to reopen it. Return activates an entry or
inserts a line break. Chat composers with `submit_on_enter` have separate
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
focus and the input device. A field's existing sensitivity,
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
Set `ERM_VIRTUAL_KEYBOARD=1` in the existing private GTK panel test session
to also check the world clock's keyboard width and X11 focus.
