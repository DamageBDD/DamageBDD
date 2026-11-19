# ERM tmux workspaces

ERM reconciles tmux workspaces from Erlang and leaves terminals attached through
native tmux. The earlier userspace integration provides the separate ERM entry;
this tmux change adds no bootstrap script or Python runtime. Despite its legacy
name, `tmux_py` is an Erlang module.

## What caused the missing or duplicated workspaces

- `tmux -L outer` and `tmux -S /tmp/tmux_outer_socket` can address different
  servers. A session created through one endpoint is invisible through the other.
- `new-session -t another-session` creates a session group sharing windows. It
  does not express a nested workspace or create independent windows.
- Having workspace helper functions available does not initialize anything at
  login. The ERM startup worker must reconcile the YAML before launching terminals.

Use the same resolved socket for initialization, queries and attachment. ERM
creates independent sessions with their own windows; an outer pane can then run
a native client attached to an inner session.

## Startup configuration

Configure the `tmux` map in the `erm` application environment:

```erlang
{erm, [
    {tmux, #{enabled => auto,
             launch_terminals => true,
             windows_config => "~/.tmux/configs/default.yml",
             outer_server => "outer",
             inner_server => "inner",
             retry_ms => 5000,
             init_timeout_ms => 60000,
             use_erm_display => true}}
]}.
```

`enabled => auto` starts workspaces only when an existing YAML configuration and
a validated graphical display are available. `enabled => true` permits detached
workspace initialization on a headless host; terminals still require a validated
display. Set `launch_terminals => false` to initialize sessions without opening
terminal windows. `enabled => false` disables initialization.

With `use_erm_display => true`, the worker can use ERM's validated display when
the inherited desktop environment is unavailable. Initialization runs with a
bounded timeout and retries failures after `retry_ms`. Inspect or request
reconciliation from the running ERM shell:

```erlang
erm_tmux:status().
erm_tmux:sync().
```

## YAML shape

The top-level `windows` mapping contains outer session names. Each outer session's
`windows` mapping contains outer window names. An outer window without a
`shell_command` attaches to an inner session, whose name defaults to that outer
window name and can be overridden with `session_name`.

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

Here `main` is an outer session. Its `code` window attaches to inner session
`project-code`, which has `editor` and `build` windows. The explicit command in
outer window `logs` runs directly there. Inner windows also accept
`start_directory`, inheriting their session directory when omitted. Directories
must exist. YAML mappings, names and command strings retain their values.
The `min_windows` option defaults to 10 and fills any remaining slots with shell
windows; it does not remove extra windows.

## Canonical APIs and endpoints

```erlang
Opts = #{windows_config => "~/.tmux/configs/default.yml"}.
tmux_py:initialize(Opts).
tmux_py:list("outer", Opts).
tmux_py:connection_opts("outer", Opts).
tmux_py:attach_args("outer", "main", Opts).
tmux_py:attach("outer", "main", Opts).
```

`initialize/1` prepares inner sessions before outer sessions, closes its temporary
control clients, and launches no terminals. `attach_args/3` returns the resolved
tmux executable and arguments without launching anything. `attach/3` opens the
configured terminal, using `st` by default. `start/3` ensures the requested
workspace and opens a terminal unless `detached => true`; in detached mode it
returns a control-client PID, which the caller should close with
`tmux_control:stop/1` when finished.

The default resolver checks the legacy `/tmp/tmux_NAME_socket` endpoint and the
named-server endpoint `${TMUX_TMPDIR:-/tmp}/tmux-UID/NAME`. It reuses the single
existing socket. If both paths identify different sockets, it returns
`{error, {ambiguous_tmux_servers, LegacyPath, NamedPath}}` so the caller can choose
explicitly. With neither present, it selects the legacy path. A custom `tmpdir`
uses only `TMPDIR/tmux_NAME_socket`.

Socket discovery checks filesystem identity and ownership, rather than probing
server liveness. If a crashed server left a stale socket beside a live endpoint,
select the intended endpoint with `socket_path` (and `inner_socket_path`).

For explicit endpoints, specify both sides of the nesting separately:

```erlang
ExplicitOpts = #{windows_config => "~/.tmux/configs/default.yml",
                 socket_path => "/run/user/1000/erm-outer.sock",
                 inner_socket_path => "/run/user/1000/erm-inner.sock"}.
tmux_py:initialize(ExplicitOpts).
```

`socket_path` describes the requested outer endpoint; it is not implicitly reused
for the inner server. Replace `1000` with the user's UID and use an existing
parent directory. Existing socket paths must identify sockets owned by the current user.
The native nested command clears `TMUX` and `TMUX_PANE` and attaches to the exact
inner session through its resolved socket, without a recursive ERM launcher.

## Reconciliation preserves running work

Startup and retries add missing sessions and windows. They do not replay commands
in existing windows, detach existing clients, or kill sessions, servers or panes.
Changed commands apply when a missing window is created. Current desktop and
agent environment values are refreshed for future windows; running processes keep
their existing environment. Unset variables are initially shadowed with empty
values for a newly bootstrapped first pane, then unset in tmux before subsequent
windows are created, so stale server values cannot reach that first command.
Closing a control client does not kill the tmux server. Detached initialization
requires `exit-unattached` to remain off, as it is by default. A systemd service's
cgroup policy still determines whether its daemon descendants survive stopping
the whole service. `tmux_py:kill/3` remains an explicit
destructive API and is never part of startup reconciliation.
