# Display-manager lifecycle regression tests

Run from the source tree with Erlang/OTP (24 or newer with EUnit) and Python 3:

```sh
apps/erm/test/dm_isolated/run.sh
```

The suite compiles the actual `erm_dm*` modules with warnings as errors and runs
real OTP supervisors, Xorg ownership logic, command ports, session readiness, and
cleanup. Fake `Xorg`, `xauth`, `xdpyinfo`, herbstluftwm, herbstclient, systemctl,
loginctl and D-Bus commands run as child processes in an isolated directory. The Xorg fixture
uses a temporary FIFO at its unique display pathname because some CI hosts block
Unix sockets; the `xdpyinfo` fixture supplies the authenticated-display result.
The only Erlang stand-ins are local-user discovery and the GTK widget registry.
No PAM authentication, actual X server, login seat, real user service, or saved
user configuration is touched.

The suite covers the following cases.

- authenticated X probe before WM launch and exact per-login token before user
  environment publication and runtime startup through `erm-session.target`;
- rejecting an old readiness token;
- WM logout ending the lifetime supervisor and closing Xorg;
- WM exit while a real forked child still holds its stdout/stderr pipe open,
  followed by scoped child cleanup while an unrelated process stays alive;
- resolving logind's actual `self` session independently of a stale
  `XDG_SESSION_ID`, with managed-unit and Xorg cleanup before scope termination;
- refusing scope termination for unavailable, foreign-user, remote, greeter,
  mismatched-scope or option-shaped logind identities;
- retaining the desktop after failure to start the user service, with a bounded
  retry and static diagnostics that omit command output;
- detecting successful-but-skipped user-service jobs, suppressing repeated
  warnings, recovering when the unit becomes active, and stopping stale user
  state only once;
- restarting the user ERM service while keeping Xorg and the WM alive;
- resolving the selected `ERM_SESSION_ID` through the trusted catalog;
- the collapsed desktop options, configured default and alternate session selected through
  the GtkGS `{gtkgs, Name, select, Data, [Index, Text, true]}` event;
- greeter controls and messages while the helper prompts, acknowledges cancellation,
  rejects a sign-in or exits unexpectedly, including a second sign-in attempt;
- waiting for native cancellation acknowledgement before allowing another login;
- rejecting shared or symlinked Xauthority runtime directories;
- a total command timeout even while the child produces output;
- bounded cleanup when the signal helper itself stalls, preventing recursive
  helper spawning;
- rejecting a mismatched process start time before signaling a port's OS PID.

The logind fixture terminates only the forked session child recorded in the
private test directory. No real `loginctl terminate-session`, systemd unit stop,
or logout is performed. The pipe regression uses actual OS descriptors and real
OTP port events; it does not simulate the delayed-EOF condition with messages.

The fake systemctl refuses direct activation of `graphical-session.target`,
matching the real unit's `RefuseManualStart=yes` policy. ERM activates its own
session target, which pulls the generic graphical target in as a dependency.

The fixture explicitly selects `xorg_launcher => direct` to exercise the fake
Xorg process. Production uses the native tty owner started before BEAM; ordinary
Erlang ports can call `setsid()` and lose the controlling virtual terminal.

These tests do not establish that hardware Xorg/VT access, greetd/PAM, GTK native
prompts, or your machine's systemd/logind policy works. Those require a local
login smoke test after building the native components.
