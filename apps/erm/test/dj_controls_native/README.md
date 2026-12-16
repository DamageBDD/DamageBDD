# Native DJ control tests

Run `sh apps/erm/test/dj_controls_native/run.sh` with GTK4 development files,
Erlang's `ei` library and a display. The runner uses `xvfb-run` when available
and no display is set. `ERL_ROOT`, `ERL` and `CC` can select a local toolchain.

The tests compile the production GTK bridge into a temporary binary. They
check icon option decoding, actual GtkButton image replacement, native reads,
focusability, GTK accessibility labels/descriptions during state changes,
disabled Previous hints, invalid option rejection and the listening CSS.
`GTK_A11Y=test` enables GTK's accessibility test context for those assertions.

The complementary presenter tests run with
`escript apps/erm/test/dj_ui_isolated/run.escript`. They check every listening
button's icon, tooltip and accessibility metadata, Play/Pause and Talk/Cancel
updates, Previous availability and dispatch, and navigation queued behind a
slow DJ request. Their fixture backend does not assert rendered appearance.
