Run from the repository root with Erlang/OTP, EUnit, Python 3 and compiled
`yamerl` available:

```sh
ERM_TEST_YAMERL_EBIN=/path/to/yamerl/ebin \
  sh apps/erm/test/tmux_isolated/run.sh
```

The runner also finds `yamerl` under `_build/*/lib/yamerl/ebin`. Set
`ERM_TEST_TMUX` to a real tmux executable if it is outside `PATH`.

The tests compile the actual `tmux_control`, `tmux_py`, `erm_tmux`, `hlwm_events`
and compatibility modules
into a temporary directory. Control EUnit regressions exercise the native
control stream, including startup framing, command numbers, asynchronous
notifications, errors, chunking, timeouts, bounds, exit and controller ownership.
They also retain pre-frame native errors and unterminated diagnostics in a
64 KiB startup buffer, preserve no-output error compatibility, discard a
successful startup's preamble, and exclude pane-output notifications.
Workspace tests use the actual YAML parser and a stateful control peer to
check inner-before-outer creation, scalar strings, ten-window padding, repeated
and concurrent initialization, preservation of existing work, environment
refresh, Unicode window names, direct outer commands, common endpoint selection
and invalid endpoint/configuration handling. They also exercise automatic
initializer startup, coalesced sync, login/Damage startup suppression, session
status settings, duplicate HLWM requests with a native terminal recorder,
configuration changes during initialization, job cleanup after service death,
and a live terminal that remains unregistered beyond the five-second cooldown.
Additional regressions cover the uploaded flat tmuxpy YAML without executing its
pane commands, declaration order, named inner references, separate explicit
config/socket selection, user-before-bundle precedence, private default socket
directories, and the per-login autostart nonce before any session creation.
The managed login test also verifies the canonical sockets published to HLWM
for native terminal hotkeys.
Owner-service tests verify isolated transient-user-unit commands, logout target
membership, `-N` control clients, adoption of live sockets without migration,
recovery of refused owned sockets, and explicit failures without daemon fallback
when the owner command fails or the socket never accepts connections. Permission,
timeout and unsupported-transport errors must never authorize replacement.
They do not launch a real systemd service. The isolated `tmux_py` copy is compiled
with `TEST` to inject a socket-connect fixture; release builds always use the
kernel AF_UNIX probe and have no configuration or environment bypass.
`server_owner_tests.py` exercises the real Python service helper with real files,
ownership/inode validation and native flock, mocking only connection/process
boundaries. It covers live adoption, lock-file replacement by a native starter,
symlink/foreign/hardlinked locks, bounded contention, and reaping failed or
cancelled children before releasing their startup lock.
An ordinary XDG-started packaged user service also gets separate server units;
it does not need the ERM-managed login marker or start a graphical target again.
Console tests verify the exact `erm-user shell --reconnect` argv (including a
launcher path containing spaces and an apostrophe), one tagged pane across
reconciliation/concurrency and renaming, collisions with user window names,
dead-console respawn without killing any live pane, the term0 default, runtime
auto gating, and visible failures which leave the configured workspaces intact.

Fixture filenames end in `.fixture` and are staged outside the source tree.
The peers record commands without running shell or pane commands. Socket-file
selection uses privately created socket filesystem nodes, not a live server.
The final real-tmux integration check runs the actual facade against private
inner/outer servers and checks unchanged window IDs on repetition, user config
prefixes, initial bundled theme loading, native window chooser and the inner/outer
prefixes/status positions. It also checks that an outer pane actually registers
an attached client on the inner server; merely finding two servers is not enough.
The xterm/uxterm launch fixtures cover default 256-colour arguments and explicit
user overrides. The real-server check explicitly
skips when tmux is absent or the environment denies Unix socket creation.

Logger regressions exercise real initializer callback transitions: first
and changed failures produce warnings, unchanged retries stay quiet, recovery
produces one info message, and logs retain native exit codes while omitting
configuration, command output and locally retained startup diagnostics.
