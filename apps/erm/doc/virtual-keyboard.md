# Touch input in ERM

The [PinePhone login package](../packaging/desktop/pinephone/README.md) selects
ERM at boot. Its greeter and authenticated session both enable the native GTK4
keyboard. On other systems set `ERM_VIRTUAL_KEYBOARD=1` before starting ERM to
opt in. Set it to `0` to suppress automatic activation by the PinePhone layout.
For the GTKGS port the ERM application setting `{virtual_keyboard, true}` or
`{virtual_keyboard, false}` overrides that environment default. A per-port
environment override has highest priority. The default is `auto`.

Tap a GTKGS entry or editor. The keys stay in the same window as the field.
Tap **123** for a number pad, **#+=** for punctuation and cursor arrows,
**ABC** to return, and **Shift** for one uppercase letter. The down arrow hides
the keyboard. Tap the field again to reopen it. Return activates an entry or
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
to check the live renderer capability. A field's existing sensitivity,
editability, selection and hardware keyboard handling still apply.

## Checks

Run `bash apps/erm/test/virtual_keyboard/run.sh` with GTK4 development headers,
Erlang/OTP 28 or 29 and a graphical session or Xvfb. The native checks use
a 360 × 640 logical viewport and disposable challenge responses. They do
not authenticate a real account. See the package guide for seat, boot,
recovery and on-device checks.
