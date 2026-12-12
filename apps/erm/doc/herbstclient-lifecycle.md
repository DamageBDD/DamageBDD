# Herbstclient listener lifecycle

## Why listeners accumulated

The reported session had 218 `herbstclient` processes. The sampled old
`herbstclient --idle` processes had been adopted by the user's systemd manager,
all retained the same `tmux-spawn-....scope`, and had anonymous pipes for stdin
and stdout. This points to clients left behind by a process launched inside
that tmux scope, consistent with an ERM development VM that has exited.
The listing does not identify every listener's original parent.

`hlwm_events` previously started a raw OS port and only called `port_close` on
shutdown. Closing the pipe is not a termination protocol for an idle X event
listener. `erm_window_event_handler` started a second independent listener,
misread the `{eol, Line}` port messages, and performed no termination cleanup.

The new event monitor uses ERM's existing erlexec process manager with linked
ownership. The compatibility event handler subscribes to that monitor instead
of starting another client. Retries retain one active listener per ERM VM.
Panel shutdown also owns and reaps its children and handles global quit hooks,
including monitors removed from the current layout.
The shell panel cannot trap SIGKILL; stop it through its quit hook or SIGTERM.
The erlexec tests separately cover abrupt Erlang VM termination.

A normal desktop can have one listener per panel, one window-index listener,
one X11 environment watcher, and one per active ERM VM. Optional custom watchers
can add others. It should not accumulate hundreds of listeners after restarts.

## Inspect and remove old leaked clients

The update prevents new leaks; already abandoned OS processes need one cleanup.
Run these commands as the desktop user, without sudo:

```sh
pgrep -u "$(id -u)" -cx herbstclient
for p in $(pgrep -u "$(id -u)" -x herbstclient | head -5); do
    ps -p "$p" -o pid,ppid,etimes,args
    cat "/proc/$p/cgroup"
    readlink "/proc/$p/fd/0" "/proc/$p/fd/1"
done
```

Confirm the old clients' parent is the user's systemd manager and the scope is
the affected development session. Set `erm_manager` and `erm_scope` from that
output. The following example uses placeholders deliberately; replace them
with the confirmed PID and complete `0::...` cgroup line before running:

```sh
erm_manager=SYSTEMD_USER_PID
erm_scope='0::/user.slice/user-UID.slice/user@UID.service/app.slice/tmux-spawn-CONFIRMED.scope'
for p in $(pgrep -u "$(id -u)" -P "$erm_manager" -x herbstclient); do
    [ "$(cat "/proc/$p/cgroup" 2>/dev/null)" = "$erm_scope" ] || continue
    case "$(tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null)" in
        '/usr/sbin/herbstclient --idle '|'/usr/bin/herbstclient --idle ')
            kill -TERM -- "$p" ;;
    esac
done
pgrep -u "$(id -u)" -cx herbstclient
```

This targets the confirmed abandoned listeners; it does not stop the tmux
scope, systemd manager, WM, or Xorg. Avoid a broad `killall herbstclient`, which
would also interrupt live panel, index and application subscriptions.

## Apply and check the fix

Apply the patch from the DamageBDD checkout and run `rebar3 compile`. Restart
the ERM VM that loads this checkout using its normal launch procedure. For the
installed userspace release, rebuild/reinstall the ERM package first, then use
`systemctl --user restart erm-user.service`. Recompiling a checkout alone does
not replace `/opt/erm-user` or code already loaded by a running VM.

If your herbstluftwm configuration is a personal copy, update its `panel.sh`
from `apps/erm/priv/herbstluftwm/panel.sh`; inspect
`herbstclient getenv HLWM_CONFIG` to identify the active configuration. Reload
the WM after updating the active panel. The old panel can still need the
one-time cleanup above because it did not implement the new teardown path.

Record the listener count, restart the owning ERM VM several times, then check
again. The count should settle to the same baseline. An additional running
development VM can legitimately add one listener; each exited VM should remove
its own. Package/service restarts do not require an Xorg restart.

In the ERM shell, inspect the active owner and OS process without starting a
new listener:

```erlang
hlwm_events:status().
```

The map includes `owner_pid`, `process_pid`, `os_pid`, `subscribers`, and
`restart_pending`. A stopped monitor returns `{error, not_running}`. An existing
standalone monitor is not silently adopted as a supervisor child: stop it before
starting the full application, or restart that development VM. This preserves
real OTP parent ownership.

Focused regression suites, from the repository root after compiling the real
erlexec dependency:

```sh
python3 apps/erm/test/hlwm_isolated/test_lifecycle.py
python3 apps/erm/test/herbst_isolated/test_panel_lifecycle.py
```

The first uses the actual erlexec native port and a fake idle client that never
reads stdin, including a mode that ignores SIGTERM. It exercises real process
exits rather than assuming EOF means the listener stopped. If the dependency is
outside the normal `_build/*/lib/erlexec/ebin` path, set `ERLEXEC_EBIN` to it.
Panel tests use child-process fixtures; no test restarts the host desktop.

The changed Erlang modules compile with warnings treated as errors. Six EUnit
framing/identity checks, 12 process lifecycle tests using the real erlexec
native port, and 14 panel lifecycle tests passed. Four existing
hotkey tests fail identically in the baseline and patched tree because their
restricted PATH fixture omits `flock`; those failures are outside this change.
Full DamageBDD compilation and a live Xorg desktop restart were not performed
in this isolated workspace.

## Optional Xorg client headroom

Fix and remove abandoned listeners before increasing Xorg's client limit. A
process count alone does not establish the running server's limit or prove
that additional capacity is needed. This change leaves the Xorg limit and
ERM's Xorg launch arguments unchanged.

Inspect the complete Xorg command and its startup log first:

```sh
ps -ww -C Xorg -o pid,ppid,args
rg -i 'max.*client|maximum number' \
  "$HOME/.local/share/xorg/Xorg.0.log" /var/log/Xorg.0.log
```

Use the log matching the current display and login; a greeter can have a
different home/log location. `xlsclients` lists client applications with
windows, so it is not a complete count of X11 connections.

If a healthy session still needs more client slots, an administrator can add
`/etc/X11/xorg.conf.d/90-erm-maxclients.conf` containing:

```conf
Section "ServerFlags"
    Option "MaxClients" "512"
EndSection
```

Check existing `ServerFlags` configuration before adding a duplicate setting.
An Xorg command-line `-maxclients` argument takes precedence over this option.
The system configuration affects Xorg instances that load it, including a
display manager's server; it is not specific to `erm-user.service`.

Apply the setting at the next planned X session start, after saving work.
Restarting `erm-user.service` or reloading herbstluftwm does not change the
limit of an already-running Xorg server. Restarting Xorg ends its graphical
applications, so this update does not restart it automatically. Verify the
new startup log after the next login. Remove the file to revert at a subsequent
X session start.

References: [Xserver options](https://man.archlinux.org/man/extra/xorg-server-common/Xserver.1.en)
and [xorg.conf ServerFlags](https://manpages.debian.org/testing/xserver-xorg-core/xorg.conf.5.en.html).
