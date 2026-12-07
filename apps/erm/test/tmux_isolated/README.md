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
into a temporary directory. Fourteen EUnit regressions exercise the native
control stream, including startup framing, command numbers, asynchronous
notifications, errors, chunking, timeouts, bounds, exit and controller ownership.
Thirty workspace tests use the actual YAML parser and a stateful control peer to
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
membership, `-N` control clients, adoption of existing sockets without migration,
and explicit failures without daemon fallback when the owner command fails or
the socket never appears. They do not launch a real systemd service.

Fixture filenames end in `.fixture` and are staged outside the source tree.
The peers record commands without running shell or pane commands. Socket-file
selection uses privately created socket filesystem nodes, not a live server.
The final real-tmux integration check runs the actual facade against private
inner/outer servers and checks unchanged window IDs on repetition, user config
prefixes, bundled config parsing, and the inner/outer prefixes/status positions. It explicitly
skips when tmux is absent or the environment denies Unix socket creation.
