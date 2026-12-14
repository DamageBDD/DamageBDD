# ERM tmux workspaces

ERM reconciles nested tmux workspaces in Erlang. Native tmux clients own the
attachments: an outer pane attaches directly to its inner session. The module
name `tmux_py` is retained for existing Erlang callers; it does not invoke Python.

## Login and startup

The ERM display manager authenticates the user, starts the user's Xorg and
herbstluftwm session, and starts `erm-user.service` after the bundled autostart
has configured the desktop. The userspace ERM supervisor starts `erm_tmux`.
Neither the greeter VM nor the separate session-host VM initializes tmux.

A managed login exports `ERM_MANAGED_SESSION=1` and a fresh
`ERM_HLWM_SESSION_TOKEN`. Before creating any sessions, the tmux worker requires
`herbstclient get_attr my_erm_session_ready` to return that exact token. This
prevents a responsive X server or an old readiness marker from being mistaken
for a configured desktop. Failed readiness checks retry with a bounded timeout.

For a managed login, the default outer sessions are `term0`, `term1`, and `term2`,
matching the supplied F11, F12, and third-terminal bindings. The YAML supplies
those sessions' inner workspaces. All inner sessions are initialized before an
outer pane can attach to them. Terminal requests are coalesced while a terminal
is starting and reuse existing windows.

Configuration remains in the `erm` application environment:

```erlang
{erm, [
    {tmux, #{enabled => auto,
             launch_terminals => true,
             windows_config => "~/.tmux/configs/default.yml",
             sessions => ["term0", "term1", "term2"],
             outer_server => "outer",
             inner_server => "inner",
             retry_ms => 5000,
             init_timeout_ms => 60000,
             use_erm_display => true}}
]}.
```

`sessions` selects outer sessions; it does not list every inner definition.
An explicit list overrides the managed-login default. Outside a managed login,
an omitted list selects top-level definitions which are not referenced by other
definitions. For a configuration consisting only of cyclic references, supply
an explicit list. A missing configuration outside a release can still be used
with the explicit `start/3` API; the automatic worker waits for a configuration.

`enabled => auto` requires a configuration and a validated graphical display.
`enabled => true` also permits detached initialization on a headless host;
managed logins still require their desktop readiness token.
`launch_terminals => false` creates sessions without opening terminal windows.
`enabled => false` disables initialization. `use_erm_display => false` is for
callers that already control their display environment; it does not bypass the
managed-login readiness check.

```erlang
erm_tmux:status().
erm_tmux:sync().
```

## ERM shell pane

The standalone per-user service adds an `erm` window to outer session `term0`.
If a custom workspace has no `term0`, it uses the first configured outer session.
The window contains an Erlang console attached to the same running user VM:

```sh
/opt/erm-user/bin/erm-user shell --reconnect
```

From the outer tmux session, use `Ctrl-b w` to select `erm`. The outer prefix
remains `Ctrl-b`; existing inner sessions retain their own `Ctrl-a` prefix and
configuration. The console is added after all original YAML windows, including
their padding, so their order and commands are preserved. If a user window is
already named `erm`, the added window is named `erm-console`, with a numeric
suffix when needed.

The pane uses the packaged runtime's `run_erl`/`to_erl` terminal channel and does
not start another ERM VM. `--reconnect` waits for the running service and follows
service restarts. Detach using `Ctrl-d` as described by `erm-user shell`; calling
`q().` or `init:stop().` stops the runtime rather than just closing the console.
The console pane stays visible after detachment. Run `erm_tmux:sync()` from an
attached shell, or use tmux's `respawn-pane` on the dead console pane, to attach
again. Only one terminal attachment is allowed at a time; detach the pane before
using the one-shot manual `erm-user shell` command in another terminal.

These options extend the existing `tmux` map:

```erlang
#{console_enabled => auto,
  console_session => auto,
  console_window => "erm"}
```

`auto` enables the pane only when the per-user launcher sets `ERM_USER_SERVICE`,
its exact `ERM_USER_LAUNCHER` path, and `ERM_USER_RUNTIME_DIR`. The greeter,
session-owner VM, and raw `tmux_py:initialize/1` callers do not add it. Set
`console_enabled => false` to skip automatic console setup; this leaves an
already existing console pane untouched. `console_session` can name a configured
outer session. `console_launcher` optionally overrides the exact executable path.

The pane is identified by its private `@erm_console` tmux option, so manually
renaming the window does not create duplicates. Reconciliation reattaches only
an owned dead console pane; it never kills a live pane or repurposes a user
window. `remain-on-exit` and disabled automatic renaming apply only to this
console pane/window. `erm_tmux:status()` includes its session, window and pane IDs
under `console`. An unavailable console is reported there and retried while the
rest of the desktop workspace continues starting.

## Your existing tmuxpy files

The supplied `~/.tmux/configs/default.yml`, `outer.conf`, `inner.conf`, and
`common.conf` remain the first choices. ERM does not overwrite them. The
resolver retains the tmuxpy search order: the requested location, `~/.tmux`,
`~/.tmuxpy`, `~/.local/etc/tmuxpy`, `/usr/local/etc/tmuxpy`, then `/etc/tmuxpy`.
The outer and inner servers load their own configuration files.

When those files are absent, ERM uses release files under `priv/tmux`:

- `outer.conf` keeps the outer `Ctrl-b` prefix, top status bar, Shift-arrow window
  controls, and disabled automatic renaming from the supplied configuration.
- `inner.conf` keeps the inner `Ctrl-a` prefix and Alt-arrow/digit controls.
- `common.conf` keeps the supplied common controls. The bundled copy quotes the
  backslash key, removes the invalid `update-environment -r` command, and selects
  zsh only when `/usr/bin/zsh` is executable. It uses `tmux-256color` for panes
  and the native `choose-tree -w` window chooser, so `Ctrl-b w` does not require
  percol. The inner status bar is explicitly at the bottom; the outer bar is
  at the top. Xterm launches advertise `xterm-256color` outside tmux.
- `configs/default.yml` starts shell-only workspaces for a new account. It does
  not launch another account's SSH commands or assume personal source paths.
- `configs/tmuxpy-supplied.example.yml` preserves the supplied personal YAML as an
  example. It is never selected automatically. Existing personal YAML is used
  directly and retains its commands and directories.

The bundled configuration's reload binding uses its own installed path. Local
user files retain their existing reload bindings. `use_bundled_config => false`
disables release fallback. For development, `bundled_config_dir` can point to an
absolute directory containing the same layout.

ERM no longer forces `automatic-rename` globally, which previously overrode
`outer.conf`. User configuration determines that setting. Session status colors
and local/remote SSH markers retain the tmuxpy behavior.

Release staging requires all four runtime assets: `outer.conf`, `inner.conf`,
`common.conf` and `configs/default.yml`. A missing file stops packaging instead
of allowing a release with only part of the nested workspace configuration.
The executable `priv/bin/erm_tmux_server` is required too. It owns a newly
created server inside its transient user service. It serializes ERM helpers
with a separate `SOCKET.erm-owner.lock` and checks the Unix socket before
starting tmux. Native tmux manages its own `SOCKET.lock`, repeats the connection
check under that lock, and recovers an abandoned endpoint. The helper must
never hold tmux's native lock while waiting for `tmux -D`: that makes the child
wait for its parent and prevents the server from becoming ready.
The helper remains responsible for startup if the ERM runtime restarts while
the server is being created. Live servers are adopted without migration;
permission errors, timeouts and other unknown probe failures never authorize
replacement. Python is already included in the package dependencies.

## A terminal on the default socket

With the default ERM settings, `/tmp/tmux-UID/default` is a different server
from the selected inner/outer endpoints. Having a `term2` session on that socket
does not mean ERM created it. Check both the actual terminal and the WM:

```sh
tmux -N display-message -p 'socket=#{socket_path} session=#{session_name} window=#{window_name}'
herbstclient getenv ERM_TMUX_OUTER_SOCKET
herbstclient getenv ERM_TMUX_INNER_SOCKET
herbstclient getenv ERM_TMUX_OUTER_CONFIG
herbstclient getenv ERM_TMUX_INNER_CONFIG
herbstclient list_keybinds | rg 'F11|F12|XF86Launch5'
systemctl --user status erm-user.service --no-pager -l
```

An inactive service with `Result: exec-condition` has not initialized or
published the ERM workspaces. From the current graphical login, validate and
import its environment through the installed hook:

```sh
/opt/erm-user/bin/erm-session-ready --login &&
/opt/erm-user/bin/erm-session start
```

The readiness helper prints a static reason on failure. A long-lived tmux
server can retain an obsolete `XDG_SESSION_ID`. To request the helper's existing
logind session discovery without altering the current shell's environment:

```sh
env -u XDG_SESSION_ID /opt/erm-user/bin/erm-session-ready --login &&
env -u XDG_SESSION_ID /opt/erm-user/bin/erm-session start
```

Discovery still requires a local, active graphical session owned by this user
and validates the display. If it fails, inspect the named reason and
`loginctl list-sessions`; the service's readiness condition should remain in
place. A fresh terminal spawned by the WM also avoids inheriting an old tmux
server's environment. Minimal standalone window managers should use the supplied
ERM session entry so its session host performs login initialization automatically.

An active `erm-user.service` is not by itself proof that workspace initialization
finished. The service's local Erlang console log is available without following
the log indefinitely:

```sh
/opt/erm-user/bin/erm-user logs
```

If it reports `workspace_initialization_failed`, attach to that same VM with
`/opt/erm-user/bin/erm-user shell` and inspect:

```erlang
erm_tmux:status().
tmux_py:connection_opts("inner", erm_tmux:options()).
tmux_py:connection_opts("outer", erm_tmux:options()).
```

The status identifies the failing server/session. The connection maps identify
the exact selected socket and configuration paths. Detach the console with
Ctrl-D. Native startup diagnostics emitted before the first tmux control frame
are retained in the local error state, up to 64 KiB; the warning log keeps reason
tags and exit codes without printing that diagnostic text.

If a status-option command reports `no such session: =NAME` even though
`list-sessions` shows that session, inspect its target form. Option commands
accept pane targets, so use `=NAME:` to explicitly select that session. The
console's `list-panes -s` scan likewise uses `=NAME:` because tmux resolves a
window target before traversing the session. True session-target commands such
as `has-session`, `attach-session` and `set-environment` retain `=NAME`.

Query the selected endpoint without starting a server:

```sh
tmux -N -S /the/selected/socket show-options -s exit-empty
```

An owned socket file can survive after its server exits. A connection refusal
must not be confused with a live `tmux -D` server that has no sessions yet:
`list-sessions` can report `no sessions` for that live server. ERM-owned servers
normally report `exit-empty off` through the server-option query above. Other
errors, such as access or protocol failures, are not evidence that a socket may
be replaced.

The packaged named-terminal helper always goes through `--attach` and reads the
WM's current outer endpoint. It never creates a default server when a shell
marker is missing. Existing personal helpers remain separate; change their
registered bindings explicitly or enter the ERM session at the next login.
Existing terminals and panes are retained. Open a fresh terminal to test the
proper endpoint rather than replacing a shell containing ongoing work.

Configuration files are loaded when a tmux server starts. Adopting an existing
server or restarting ERM preserves that server's settings. After confirming the
published socket and selected config path, `tmux -N -S SOCKET source-file CONFIG`
reloads that file into that server. User files have precedence over the bundled
copies, so the published paths identify the files to inspect. The configured
workspace windows are nested; the outer console, explicit commands and padding
shells intentionally remain outer windows.

In particular, an existing personal `common.conf` can override the bundled
terminal type and chooser. The supplied older personal file uses
`default-terminal "st-256color"`, an unquoted backslash binding, and
`set-option -g update-environment -r`. The bundled copy corrects these, but
installing a package does not edit the personal copy. When retaining that file,
back it up and merge the compatibility corrections into it: use
`default-terminal "tmux-256color"`, quote the backslash key, remove the invalid
`update-environment -r` line while retaining the normal environment list, and
use `bind-key w choose-tree -w` if the optional percol program is unavailable.
Changing `default-terminal` affects newly created panes; it does not rewrite
the environment of a running shell or recreate an exited nested client.

## Flat tmuxpy YAML and nested YAML

The original tmuxpy file uses named definitions in one top-level mapping. An
outer window without `shell_command` refers to the definition of the same name:

```yaml
windows:
  term1:
    windows:
      dev: {}
      damage: {}
  damage:
    start_directory: "~/DamageInc/DamageBDD"
    windows:
      shell:
        shell_command: "rebar3 shell"
      logs:
        shell_command: "tail -F /var/log/damage/debug.log"
```

When a pane runs `rebar3 shell` in a DamageBDD checkout, ERM first checks
for a local `damage` or `damagebdd` node and tests the HTTP endpoint from
`config/sys.config`. An active node or an occupied endpoint opens an interactive
shell in the checkout and prints the reason. A checkout lock covers simultaneous
pane launches while the first rebar shell is still compiling.

With `sessions => ["term1"]`, this creates outer session `term1`, with windows
`dev` and `damage`. Its `damage` window attaches to inner session `damage`, which
contains `shell` and `logs`. `damage` is not also launched as another outer
terminal. A name without a top-level definition, such as `dev`, gets a shell
workspace. YAML declaration order is preserved, so the numeric shortcuts match
tmuxpy rather than alphabetical order.

Inline nested definitions also work:

```yaml
windows:
  main:
    start_directory: "~/src"
    windows:
      code:
        session_name: "project-code"
        start_directory: "~/src/project"
        windows:
          editor:
            shell_command: "nvim ."
          build:
            shell_command: "make"
      logs:
        shell_command: "journalctl --user -f"
```

An explicit `shell_command` runs in its specified outer window, as the SSH
commands do in the supplied `term1` configuration. It does not create an implicit
inner session. Inline values override a referenced named definition. Directories
are inherited when omitted and must exist on the target account. Commands are
run only when their corresponding windows are first created.

The `min_windows` option defaults to 10 and fills remaining slots with shell
windows; it never removes extra windows. Two outer windows may share an inner
session when their definitions agree. Conflicting definitions return an error
instead of silently changing the shared session. This is two-level nesting;
there is no recursive Python launcher in an inner pane.

## One endpoint for each server

Initialization, listing, attachment, and native nested commands use the same
socket resolver. The default resolver checks both the legacy
`/tmp/tmux_NAME_socket` and the named-server endpoint
`${TMUX_TMPDIR:-/tmp}/tmux-UID/NAME`.

It reuses a single existing socket owned by the current user. If both are
present and refer to different sockets, it returns
`{error, {ambiguous_tmux_servers, LegacyPath, NamedPath}}`; explicitly select the
intended endpoint rather than creating a third server. Another user's legacy
socket is not adopted and does not block this user's private server.

When neither exists, new sockets use the named endpoint in the user's private
0700 `tmux-UID` directory. The directory must be owned by the user and cannot be
a symlink. A custom `tmpdir` retains the explicit
`TMPDIR/tmux_NAME_socket` convention. Socket discovery checks filesystem type
and ownership, not server liveness; select an endpoint explicitly when an old
stale socket makes discovery ambiguous.

```erlang
Opts = #{windows_config => "~/.tmux/configs/default.yml",
         sessions => ["term0", "term1", "term2"]}.
tmux_py:initialize(Opts).
tmux_py:list("outer", Opts).
tmux_py:connection_opts("outer", Opts).
tmux_py:connection_opts("inner", Opts).
tmux_py:attach_args("outer", "term1", Opts).
tmux_py:attach("outer", "term1", Opts).
```

For fully explicit endpoints and configuration files:

```erlang
ExplicitOpts = #{windows_config => "~/.tmux/configs/default.yml",
                 socket_path => "/run/user/1000/erm-outer.sock",
                 inner_socket_path => "/run/user/1000/erm-inner.sock",
                 config_file => "~/.tmux/outer.conf",
                 inner_config_file => "~/.tmux/inner.conf"}.
tmux_py:initialize(ExplicitOpts).
```

Replace `1000` with the account's UID and use an existing parent directory.
`socket_path` and `config_file` describe the outer side; they are not reused for
inner initialization, public inner queries, or nested attachments.

After initialization, ERM publishes `ERM_TMUX_PATH`, `ERM_TMUX_OUTER_SOCKET`,
`ERM_TMUX_INNER_SOCKET`, and the resolved configuration paths to herbstluftwm's
environment. The bundled terminal helpers use that exact outer socket. They
attach to an existing session and fail cleanly if it is unavailable. They do
not independently create a default-server session with the same name.

`initialize/1` launches no terminals and closes its temporary control clients.
`attach_args/3` returns executable and arguments without launching anything.
`attach/3` opens the configured terminal, using `st` by default. `start/3` ensures
the requested workspace and launches a terminal unless `detached => true`; in
detached mode its returned controller must be closed with `tmux_control:stop/1`.
The native nesting command clears `TMUX` and `TMUX_PANE` and attaches to the exact
inner session using `-E` so stale client environment does not overwrite the
fresh desktop environment.

## Reconciliation and process lifetime

Startup and retries add missing sessions and windows. They do not replay
commands in existing windows, detach existing clients, or kill sessions, servers,
or panes. Changed commands take effect when a missing window is created.
Current desktop and agent variables are refreshed for future windows; processes
already running retain their own environments. Unset variables are initially
shadowed with empty values for a newly bootstrapped first pane and then removed
from tmux before later windows are created.

Closing an Erlang control client does not kill its tmux server. From the packaged
user service, including an ordinary XDG login and an ERM-managed login, a new
server runs as `tmux -D` in its own transient user service, named
`erm-tmux-<socket-hash>`. The user manager owns that foreground server and its
panes in a separate cgroup. Restarting `erm-user.service` therefore preserves
those servers and sessions. `PartOf=graphical-session.target` stops newly owned
servers at actual graphical logout. `KillMode=control-group` remains in place
for both the runtime and owned server units.

The worker waits for the owned socket before creating sessions. Managed control
clients and native attachments pass `-N`, so a missing or failed owned server
cannot silently be recreated in ERM's cgroup. A failed `systemd-run` command or a
server that does not become ready produces a visible initialization error and
retry. No daemon fallback is attempted.

Existing servers are adopted in place. Their process ownership and lifetime
remain as they were; ERM does not kill or migrate them. The `systemd_servers`
option defaults to `auto` (enabled for managed logins and the packaged per-user
runtime), accepts `true` to
request separate user services in another context, and accepts `false` for
explicit caller-owned servers. That last mode retains the caller's cgroup
lifetime. `systemd-run` is required for new managed servers.

Detached initialization requires tmux's `exit-unattached` to remain off.
`tmux -D` disables `exit-empty` for its persistent foreground server; user
configuration should not re-enable it before sessions are initialized.
`tmux_py:kill/3` remains an explicit destructive API and is never called during
startup.

## Validation

`test/tmux_isolated/run.sh` compiles the real Erlang modules with warnings treated
as errors, runs 14 control-stream EUnit tests and 40 workspace regressions, then
attempts a real-tmux smoke test. The fixture tests parse the supplied YAML with
real yamerl but record rather than execute its pane commands. Separate-server
fixtures verify the user-service argv, adoption of existing endpoints, `-N`,
and failure/readiness behavior without calling the live user manager. The real-server
check uses private temporary sockets and reports a skip when Unix sockets are
unavailable. It checks repeated initialization, user config precedence, and
bundled prefixes/status positions when it can run.
The server-owner tests also launch a real subprocess that must acquire tmux's
native lock before announcing readiness. This exercises the parent/child lock
dependency even when the environment does not permit Unix sockets.
Console regressions cover its exact launcher arguments, automatic enablement,
concurrent reconciliation, name collisions, renamed/dead pane reuse, preservation
of configured panes, and visible failures without blocking the workspace.

## Terminal availability in the standalone package

An installed `st` remains the default. When it is absent, the package's `xterm`
is selected automatically, with xterm-specific font, title, class and instance
arguments. This applies to both ERM's initial windows and bundled herbst hotkeys.
An explicit `terminal_path` remains authoritative; wrappers keep their existing
st-compatible argument behavior unless they are named `xterm` or `uxterm`.
Outer/inner sockets, configurations, keys and workspace contents are unchanged.
