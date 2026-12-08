# ERM console and MPV startup

## Open a shell in the running user service

After installing the updated standalone package, launch the graphical session
normally. The ERM login/session hook starts the user service after its display
credentials and herbstluftwm readiness checks pass. To start it manually from an
already authenticated graphical session:

```sh
/opt/erm-user/bin/erm-session start
systemctl --user status erm-user.service
```

The package adds a dedicated `erm` window to outer tmux session `term0`. Press
`Ctrl-b w` in the outer session and select `erm`. That window contains an actual
Erlang shell in the running ERM user VM. Existing outer/inner configuration,
prefixes, working directories and user commands are preserved. If `term0` is
absent, the first configured outer session is used; a user-owned window named
`erm` is left alone and the console gets an available name such as `erm-console`.

The manual attachment command is:

```sh
/opt/erm-user/bin/erm-user shell
```

The tmux pane uses `erm-user shell --reconnect`, which waits for the service and
reattaches after a service restart. Only one terminal can attach to this console
at a time. Detach the tmux console with **Ctrl-D** before attaching manually.
Ctrl-D disconnects the terminal and leaves the VM running. Erlang's `q().`,
`init:stop().` and `halt().` stop the VM and are not console detach commands.
Systemd may restart the service after a VM exit.

This is OTP's `run_erl`/`to_erl` terminal transport. It uses owner-only named pipes
under `$XDG_RUNTIME_DIR/erm-user/console`, a private owner record and process
locks. It does not start a second ERM application or require a distributed
console node. The user shell never attaches to the greeter, session-owner VM or
Damage system service.

The updated launcher must be used to boot the VM: a previously started
`-noshell -noinput` process cannot acquire this terminal retrospectively. An
upgrade of an already-running old service therefore needs one deliberate
`systemctl --user restart erm-user.service` before shell attachment. No restart
is needed for a fresh installation.

## Useful commands in that shell

```erlang
node().
os:getpid().
whereis(erm_sup).
supervisor:which_children(erm_sup).
erm_tmux:status().
erm_mpv:status().
erm_sup:optional_status().
erm_sup:gtknode4_status().
```

With the packaged GTK configuration, `node()` is a private name resembling
`'erm_user_1000_12345@127.0.0.1'`. If native GTK is disabled, it can instead be
`nonode@nohost`; the local console works in either case. `os:getpid()` is the
BEAM PID, while the systemd MainPID is the foreground `run_erl` process.

To display or hide the media controls:

```erlang
erm_mpv:show().
erm_mpv:close().
```

If GTK is still starting, `show()` queues creation; inspect `erm_mpv:status()`
for `ui => ready` or its waiting reason.

To reconcile configured optional UI services and the tmux workspace:

```erlang
erm_sup:sync_optional().
erm_tmux:sync().
```

These calls use application settings already loaded into the VM. They do not
reread `user.config`; restart the user service after editing that file.
`erm_mpv:status()` is read-only and does not start the media worker or MPV.
`erm_mpv_proc:status()` provides the playback/backend details, including
`systemd_unit`, but its existing API can start its lightweight owner worker if
absent. Use `erm_mpv:status()` first when diagnosing a disabled media stack.

## Why a running MPV process may not show the ERM UI

The reported native login on 7 December 2026 successfully started the user
service and its headless MPV backend. Its process list still showed the older
BEAM launcher (`-noshell -noinput`, with BEAM itself as MainPID), the legacy
`/tmp/mpv.sock` endpoint and no GTK node. That identifies an older running
runtime; editing the checkout alone does not upgrade `/opt/erm-user` or the
already-running VM. Install the rebuilt release, check preserved per-user
overrides and restart the user service once.

The exact GTK startup blocker in that older process cannot be established from
the service process list alone. The fixes and diagnostics below address the
confirmed source defects. The greeter runs in a separate VM, so a working login
screen does not establish that GTK is enabled in the authenticated user runtime.

| Finding | Effect before this update | Change |
| --- | --- | --- |
| The earlier userspace bootstrap defaulted `media_enabled` to `false`. | The user supervisor could omit `playlist`, `erm_mpv_proc` and `erm_mpv` entirely. | The standalone package uses `media_enabled = auto`, enabling media in a graphical session. |
| The earlier standalone config explicitly disabled `gtknode4` and local distribution. | Starting MPV manually still did not create GTK widgets; GTK needs its local C-node transport. | The package enables native GTK and uses `local_distribution = auto`, which initializes the private transport only when required. |
| Private distribution listened on loopback but used a short hostname. | On hosts where that hostname resolves to a LAN address, the native GTK peer could try the wrong address. | The BEAM and GTK peer use explicit `@127.0.0.1` identities and a fresh private cookie; only the configured local GTK peer is allowed. |
| The media frontend waited for GTK with a debug-only message. | A missing GTK process looked like a player that silently did nothing. | `erm_mpv:status()` reports the startup blocker, and a warning is logged when the blocker changes. |
| A `close()` call could precede deferred UI creation. | A later successful retry could unexpectedly open the window again. | Deferred creation preserves requested visibility; `show()` brings the existing UI forward. |
| MPV is deliberately launched with video and its own window disabled. | A healthy MPV OS process does not imply there should be an MPV-native window. | The visible controls remain the GTK `ERM Media` window; diagnostics distinguish the frontend and hidden playback process. |
| The desktop rule placed `erm_mpv` on tag 5 without making that tag visible. | A successfully created GTK window could still be hidden. | The default rule shows new media on the current tag. When Hotlotus is active, its actual rectangle selects the monitor and the media tag is made visible there. |

The monitor integration uses the supplied Cerebrus layout and real XInput
capabilities. See [the bundled desktop guide](../priv/herbstluftwm/README.erm.md)
for detection, configuration and manual hotplug/reload commands.

The original userspace source was recovered from the project's earlier
`erm-userspace-service.patch`; its app and standalone config files are included
in the updated source bundle. No replacement implementation of the Damage
bridge was invented. Existing credentials and capability checks are preserved.

## Configuration and upgrades

Fresh standalone installs get the graphics defaults from
`config/erm-user.sys.config`. The account's
`$XDG_CONFIG_HOME/erm/user.config` (normally `~/.config/erm/user.config`) overrides
them. Old explicit `false` values are preserved; update those intentionally if
you want the UI enabled. Merge these entries into the existing configuration:

```erlang
[
 {erm, [
   {media_enabled, auto},
   {gtknode4, #{enabled => true, mode => local_cnode,
               port => #{use_erm_display => true}}},
   {tmux, #{enabled => auto,
            console_enabled => auto,
            console_session => "term0",
            console_window => "erm"}}
 ]},
 {erm_user, [{local_distribution, auto}]}
].
```

Each `tmux`/`gtknode4` value replaces the value for that key; merge options with
your existing maps rather than dropping custom settings. The packaged example
also shows all three supplied outer sessions. Setting
`console_enabled => false` disables automatic console creation without deleting
an existing pane. Setting `media_enabled` and GTK `enabled` to `false` retains a
terminal-only runtime. `local_distribution = auto` then keeps distribution off.

Keep the launcher and release VM arguments in use. Adding `-name`, `-sname` or
a shared cookie is unnecessary and conflicts with the private bootstrap.
The optional native GTK transport stays separate from Damage authorization.

## Diagnostics if the first login does not show the window

Service startup and exit messages are in the user journal. Because `run_erl`
owns the terminal, Erlang output and the interactive console transcript are in
private rotating logs. The launcher prints their location to the journal.

```sh
systemctl --user status erm-user.service
journalctl --user -u erm-user.service -b -n 100 --no-pager
/opt/erm-user/bin/erm-user logs
```

`logs` prints the last 120 lines of the newest console log. The default directory
is `~/.local/state/erm/console`, or `$XDG_STATE_HOME/erm/console`. Logs are bounded
to roughly four 1 MiB active generations; shell history is disabled separately.
Treat the console transcript as private application data.

In the Erlang shell, start with:

```erlang
erm_mpv:status().
erm_sup:optional_status().
```

| Status / observation | Next check |
| --- | --- |
| `server => not_started` | Check `media_enabled` and `supervisor:which_children(erm_sup)`. Make sure this is the user runtime. |
| `startup_blocker => gtknode4_disabled` | Check the effective GTK `enabled` value, especially old overrides in `user.config`. |
| `erlang_distribution_not_started` | Check `erm_user.local_distribution`, the packaged launcher and private-cookie bootstrap errors. |
| `gtkgs_not_started`, port failures or handshake errors | Read `erm_sup:optional_status()` and console logs; check the bundled native GTK binary, shared libraries and inherited display credentials. |
| UI exists but is hidden | Call `erm_mpv:show()` and check the herbstluftwm tag/window placement. |
| UI visible, playback unavailable | Inspect `erm_mpv_proc:status()` and the `erm-mpv-*` unit journal; verify `mpv` is installed and the user audio session is available. |

Do not point the service at an arbitrary display or launch it as root to work
around a failed display gate. Start it through the authenticated graphical
session hook, which imports the correct display and authority.

## Playback and service lifetime

`setsid` alone does not move a process out of a systemd control group. The
previous detached-MPV code could preserve playback across an OTP application
restart, but `KillMode=control-group` still killed it during a whole
`erm-user.service` restart. In the packaged user runtime, newly owned MPV runs
in a separate transient user unit, `erm-mpv-<path-hash>.service`, tied to
`graphical-session.target`. The ERM process adopts that unit after restarting.
No fallback launches it inside the ERM service control group if the manager
operation fails.

This separate ownership applies with the default `mpv_survive_beam = true`;
an explicit `false` retains the intentionally ERM-owned erlexec lifecycle.
The default per-user IPC path is `$XDG_RUNTIME_DIR/erm/mpv.sock`, outside the
service's removable `erm-user` runtime directory. An explicit `MPV_IPC` setting
is retained. An already-running external MPV keeps its original ownership and
lifetime. Explicit MPV stop/restart APIs remain deliberate playback operations;
closing or rebuilding the GTK window does not stop MPV.

The reported older MPV process is inside `erm-user.service`'s control group.
Its first upgrade/restart can therefore interrupt existing playback. Separate
unit ownership takes effect for a backend launched by the updated runtime; it
cannot retroactively move an already-running legacy MPV into another unit.

```sh
systemctl --user list-units 'erm-mpv-*'
journalctl --user -b -u 'erm-mpv-*' --no-pager
```

Graphical logout stops the MPV and tmux services owned by that login. Only one
graphical session per Unix user is supported by this integration.

## Interface references

- [OTP embedded systems and console attachment](https://www.erlang.org/doc/system/embedded.html)
- [OTP run_erl](https://www.erlang.org/doc/apps/erts/run_erl_cmd.html)
- [OTP net_kernel](https://www.erlang.org/docs/25/man/net_kernel.html)
- [systemd service termination](https://www.freedesktop.org/software/systemd/man/latest/systemd.kill.html)
- [systemd-run](https://www.freedesktop.org/software/systemd/man/latest/systemd-run.html)
