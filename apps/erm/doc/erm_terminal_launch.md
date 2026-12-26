# ERM terminal keys after an SDDM login

The intended SDDM entry is **ECAI Desktop (herbstluftwm)**. It launches the ERM session
owner, adopts the SDDM display, configures the bundled WM and starts the user
runtime. This update fixes two problems in the bundled terminal controls:

* Super+Enter used to invoke `st` directly, bypassing the helper's `xterm`
  fallback. It now invokes `term.sh --plain` and opens an ordinary shell with
  either supported terminal, independently of tmux readiness.
* F11/F12 used to check the managed socket/session before opening a window.
  If initialization was incomplete, they exited with an error visible only in
  session output. They now open the terminal first and perform the attachment
  inside it. A failure prints a diagnostic and leaves an interactive shell.

The named shortcuts still use the exact ERM outer socket and session (`term0`
for F11, `term1` for F12). They never create a replacement managed server.
An attachment retry reads the current endpoint and tmux executable from the WM,
so a recovery shell can attach after the service has initialized or restarted.
Normal tmux detachment closes the terminal as before.

The tmux worker also logs its first setup failure, changes in the failure, and
recovery. Repeating the same failure does not generate a message every retry.
Detailed state remains available through `erm_tmux:status()`; log messages
contain error tags and exit codes, not commands, configuration or output.

## Open a recovery terminal without ending the graphical session

Switch to a text console, for example Ctrl+Alt+F3, and log in as the **same
ordinary user** who logged into SDDM. Run the following in Bash:

```bash
erm_x11=
for candidate in /opt/erm-user/lib/erm-*/priv/herbstluftwm/bin/x11-run.sh; do
    if [ -x "$candidate" ]; then
        erm_x11=$candidate
        break
    fi
done
erm_terminal=$(command -v xterm || command -v st)
if [ -n "$erm_x11" ] && [ -n "$erm_terminal" ]; then
    "$erm_x11" herbstclient spawn "$erm_terminal"
else
    printf '%s\n' 'Need the installed ERM x11-run.sh and either xterm or st.' >&2
fi
```

The installed X11 runner discovers and validates the account's display and
authority file. It does not assume display `:0` or change X server access
control. If neither terminal is installed, install `xterm` using the host's
package manager before retrying. If no runner was found, check the actual ERM
installation prefix; `/opt/erm-user` is the package default.

Return to the graphical VT, commonly Ctrl+Alt+F1 or Ctrl+Alt+F2. Do not restart
SDDM to recover a terminal: that would end the current graphical session.

The same runner can query the session while you remain on the text console:

```bash
"$erm_x11" herbstclient getenv HLWM_CONFIG
"$erm_x11" herbstclient getenv ERM_MANAGED_SESSION
"$erm_x11" herbstclient getenv ERM_TMUX_OUTER_SOCKET
systemctl --user status erm-user.service --no-pager -l
journalctl --user -u erm-user.service -b -n 80 --no-pager
```

A managed session should publish `ERM_MANAGED_SESSION=1`. The outer endpoint
appears after workspace initialization succeeds. An absent endpoint identifies
an incomplete runtime/workspace startup; it does not establish its cause.

## Apply the small helper hotfix to the installed session

Extract `erm-terminal-hotfix.tar.gz` into a directory you can access. Its
`erm-terminal-hotfix/` directory contains the two updated helper files and this
guide. In the graphical recovery terminal, change to that directory and read
the configuration actually used by the WM:

```bash
cd /path/to/erm-terminal-hotfix
erm_config=$(herbstclient getenv HLWM_CONFIG)
printf 'Active ERM configuration: %s\n' "$erm_config"
```

For the standard package this is under
`/opt/erm-user/lib/erm-VERSION/priv/herbstluftwm`. Check that the value identifies
the active ERM configuration and contains `bin/term.sh` and
`conf.d/50-keybindings.sh`. Updating only a source checkout does not update these
installed files.

Back up and replace the two files, then reload the WM configuration:

```bash
erm_backup=$(date -u +%Y%m%dT%H%M%SZ)
sudo cp -a -- "$erm_config/bin/term.sh" "$erm_config/bin/term.sh.before-$erm_backup"
sudo cp -a -- "$erm_config/conf.d/50-keybindings.sh" "$erm_config/conf.d/50-keybindings.sh.before-$erm_backup"
sudo install -m 0755 bin/term.sh "$erm_config/bin/term.sh"
sudo install -m 0644 conf.d/50-keybindings.sh "$erm_config/conf.d/50-keybindings.sh"
herbstclient reload
```

Use the same commands without `sudo` if the active configuration belongs to the
current user. Existing `local.sh` and `local-post.sh` customizations are retained.
If `local-post.sh` overrides the same binding, change that override as well.
To restore the plain-shell binding immediately in the current WM:

```bash
herbstclient keybind Mod4-Return spawn "$erm_config/bin/term.sh" --plain
```

Super+Enter should now open a plain shell. F11/F12 should attach to their
workspaces or show the reason attachment is unavailable inside an open terminal.
If a named recovery terminal is already open, its hotkey focuses that window.
After the runtime is ready, attach from that shell using:

```bash
"$(herbstclient getenv HLWM_CONFIG)/bin/term.sh" --attach term0
# Use term1 for the F12 terminal.
```

The hotfix changes the shell assets immediately. The Erlang logging change
requires rebuilding/installing the package and restarting the user runtime.

## Apply to the source and build a permanent package

From the parent repository containing `apps/erm`, apply the follow-up patch:

```bash
git apply --check /path/to/erm-terminal-launch.patch
git apply /path/to/erm-terminal-launch.patch
```

This patch is based on the delivered ERM desktop integration. It applies both
with and without the subsequent shell/MPV update. It changes only `apps/erm`:
the terminal helper, its binding and documentation, tmux failure logging and
focused regression tests. It does not modify `rebar.config` or Damage code.

Build with the standalone packaging wrapper, for example:

```bash
apps/erm/packaging/userspace/build.sh pkg --target arch
```

Use the package target appropriate for the host (`arch`, `deb` or `rpm`) and
install its resulting package. A `release` or `tar` build is also supported.
The complete parent repository, Erlang/Rebar and native build prerequisites
remain necessary; the hotfix archive is not a compiled standalone release.

## Inspect the remaining startup problem

After obtaining a terminal, run:

```bash
systemctl --user status erm-user.service --no-pager -l
journalctl --user -u erm-user.service -b -n 80 --no-pager
herbstclient getenv ERM_TMUX_OUTER_SOCKET
```

If the later shell/MPV launcher update is installed, also use:

```bash
/opt/erm-user/bin/erm-user logs
/opt/erm-user/bin/erm-user shell
```

That launcher sends the Erlang console to a private `run_erl` log, so journald
may show only service lifecycle messages. The earlier launcher may not support
`logs` or `shell`; an unsupported-command response is a version difference.

In an attached Erlang shell, inspect:

```erlang
erm_tmux:status().
```

Inspect the `phase` and `last_error`. With the updated runtime, setup failures
also produce `ERM tmux workspace setup is waiting (...)` in its logs. A
successful transition after failure logs that the workspaces are ready again.

## Validation boundary

Tests execute the registered keybinding commands and terminal children using
recorded terminal, WM and tmux commands. They cover xterm-only launch, st
preference, single-monitor focus, exact session matching, missing or rejected
endpoints, unavailable executables, failed attachment, recovery shells,
current endpoint lookup and log transitions. Erlang tests compile the actual
production modules with warnings treated as errors.

No live SDDM session, real X terminal window or real user systemd manager was
available in the test environment. These changes fix confirmed source defects;
the host's service output is still needed to identify any separate runtime
startup failure.
