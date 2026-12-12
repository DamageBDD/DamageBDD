# Real herbstclient lifecycle tests

Run on Linux with Erlang/OTP and the project's **built, real erlexec** dependency:

```sh
ERLEXEC_EBIN=/path/to/erlexec/ebin python3 apps/erm/test/hlwm_isolated/test_lifecycle.py
```

`erl` and `erlc` must be on `PATH`. The runner also discovers erlexec in the
project's or app's `_build/*/lib/erlexec/ebin`; its native `priv/exec-port` must be built.
When the runtime or dependency is absent, the suite reports a skip. No mocked
`exec` module is used. The tests compile the production modules with `TEST`
enabled, so only the restart delay is shortened from five seconds to 100 ms.
This suite was validated with Erlang/OTP 27 and upstream erlexec 2.7.0.

Each test starts a separate Erlang VM and provides a private fake
`herbstclient` through `PATH`. Its `--idle` mode is a real OS process that
**never reads stdin**, so closing stdin cannot make the cleanup assertions
pass accidentally. Other commands return empty results; no display or live
window-manager session is used. Some cases also ignore SIGTERM to exercise
the managed process's escalation path. Cleanup is limited to fixture PIDs
recorded in that test's private temporary directory.

The cases cover explicit stop, owner death, VM SIGKILL, repeated restarts,
stdout and final partial-line delivery, child restart, dead subscriber
removal, legacy subscriber detach/reconnect, lazy erlexec startup without
`SHELL`, strict singleton startup, and supervisor creation, boot ordering,
restart and shutdown. Process assertions distinguish a live process from a
zombie; they establish that no running listener is orphaned, rather than
claiming that the container's init process has reaped every child.

The stream-framing and stale-message unit checks can also be run with EUnit
against `hlwm_events` compiled with `-DTEST`.
