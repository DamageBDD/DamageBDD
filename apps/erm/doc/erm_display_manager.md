# ERM login, herbstluftwm and nested tmux

The ERM login screen authenticates through greetd/PAM, starts an authenticated
herbstluftwm desktop, and launches the per-user ERM runtime. That runtime
reconciles the same outer/inner tmux configuration used by tmuxpy. The standalone
package installs and enables the user service, supplies an ERM session entry to
existing login managers, and offers a reversible switch to the ERM login screen.

After [installing or upgrading ERM](#automatic-installation-and-graphical-startup),
choose how to start it.

| Goal | Action |
| --- | --- |
| Use ERM apps in your current desktop | Run `erm-session start` as your desktop user. |
| Try the full desktop through SDDM | Choose **ECAI Desktop (herbstluftwm)** at the login screen. |
| Launch the full desktop from a local text console | Run [`erm-session tty`](#start-a-session) as your user. Exiting the desktop ends that console login. |
| Make ERM the default login screen | [Check and enable ERM](#make-erm-the-default-login-screen), then reboot when ready. |

## Login sequence and ownership

1. `greetd.service` runs the fixed `erm_greeter foreground` entry as the dedicated
   unprivileged `erm-greeter` account.
2. The native `erm_tty_owner` retains greetd's controlling terminal and launches
   the clean OTP greeter. `erm_dm_sup` owns the GTKGS login screen, a temporary
   Xorg, a minimal window manager for input focus, and the native auth helper.
3. After PAM accepts the login and greetd accepts `start_session`, the greeter
   exits. greetd starts `erm_session foreground` as the authenticated user.
4. The same native terminal owner launches the separate OTP session host.
   `erm_dm_session_host` creates a fresh private Xauthority file, asks the native
   owner to start Xorg on the login VT, and validates the exact display/cookie.
5. It starts herbstluftwm with the bundled `priv/herbstluftwm/autostart`.
   Autostart applies your platform settings, theme, tags, keybindings and rules,
   unlocks the WM, and publishes a fresh readiness token.
6. The host requires an exact token match, stops any stale user ERM runtime,
   imports the new environment, and starts `erm-session.target` and
   `erm-user.service`. The ERM target pulls in `graphical-session.target` through
   `BindsTo`; the generic target rejects direct starts.
   The host also checks `is-active`: a successful start command can still mean
   the service was skipped by its readiness condition. If the runtime is not
   active, the host keeps Xorg/WM available and retries until it recovers.
7. The user runtime starts `erm_tmux`. It checks the same readiness token,
   initializes inner sessions first, then outer sessions, and opens
   `term0`, `term1`, `term2` using your installed `st`, or the packaged `xterm`
   fallback with the appropriate title/class arguments.

The authenticated session owner and normal user ERM are separate VMs.
Restarting user ERM leaves Xorg and herbstluftwm running. Newly created managed
tmux servers have their own transient user services, so their panes also survive
`erm-user.service` restarts. Terminals owned by the runtime may close and reopen;
their tmux processes remain in the server services.

Actual graphical logout stops the ERM target, user runtime and newly managed
tmux/media services, closes the WM and the native login's owned Xorg, and removes
its authority file. It then terminates the authenticated logind session so
surviving graphical applications and helpers in that login exit, returning to
the greeter. An inherited SDDM X server remains SDDM's responsibility. Existing
tmux servers are adopted in place; their original service ownership still
determines their lifetime.

The native ERM login manager supports two different accounts on seat0. The
primary login uses tty1. A companion greetd on tty8 waits for the first
switch. Each account keeps its own Xorg, window manager, ERM runtime and tmux
workspaces. The session owner allows one native graphical login per Unix user
because that user's graphical services share a systemd manager environment.

### Restart, reload and confirmed logout

Restart the installed user runtime as the desktop user:

```sh
systemctl --user restart erm-user.service
systemctl --user status erm-user.service --no-pager -l
```

The session host keeps Xorg and herbstluftwm running during that restart.
Reloading just the WM configuration uses `herbstclient reload`, also bound to
Super+Shift+R.

Ctrl+Alt+Backspace and Super+Shift+Q open the same session menu. It offers:

- **Cancel**, selected initially; Escape/window close also cancels.
- **Switch user** locks the current desktop and opens the other ERM login.
  Sign in there with the second account. If that account is already signed
  in and locked, the menu also offers **Switch to <username>**. Returning to
  a session requires its owner's unlock credentials.
- **Restart ERM**, which queues `systemctl --user --no-block restart
  erm-user.service` while keeping the graphical session open.
- **Quit session**, which confirms logout and issues `herbstclient quit`.
  The session host stops the graphical services and ends the login, including
  its remaining graphical applications. In a native login it closes its own
  X server; in SDDM it leaves display-server cleanup to SDDM. Save work first:
  logout also stops the managed tmux workspaces and their running processes.

The menu is also available at `/opt/erm-user/bin/erm-session-menu`. The GTKGS
picker runs independently of the ERM user service. If the picker is
unavailable, the helper tries xmessage and then xterm. Escape cancels the
request across all three interfaces. A successful restart request means
systemd accepted the job. Check the service status and logs for completion.
The helper executes fixed argument lists and never evaluates menu text as a
shell command. Repeated shortcuts share a per-session lock.

The shortcuts prompt before quitting. The built-in `herbstclient quit` command
itself still exits immediately, so other launchers should call the session
menu when confirmation is required. There is no WM-exit interception or
automatic desktop restart after an explicit logout.

### Enabling and checking fast user switching

After rebuilding and installing the package, refresh the ERM login-manager
selection. This installs the companion dependency for the next boot.
The packaged seat layout requires the primary greetd configuration to select
VT1 explicitly. When Python lacks the standard TOML parser, the companion
starts only with the unmodified packaged greetd configuration.

```sh
sudo /opt/erm-user/bin/erm-setup login-manager enable --yes
```

At the next boot, sign in through ERM on tty1. Open the exit menu with
Super+Shift+Q, choose **Switch user**, and sign in to the second account.
To return, open the exit menu again, choose **Switch to <username>**, and
unlock that account. If you are at the ERM greeter, selecting a signed-in
account also brings you to its lock screen. Once both VTs are occupied, one
account must log out to free a login for a third.

The switch command uses the calling process's local logind session and checks
the X server's VT. It waits for i3lock to acquire input and for logind to
report the desktop locked before requesting activation. On return, ERM checks
a local socket owned by the target account. The lock monitor answers only
while its i3lock process is alive. This handles a stale logind lock hint after
a locker or monitor crash. If activation fails after locking,
unlock the current desktop and retry. This workflow applies to ERM's native
greetd login on seat0. Launching ERM from SDDM continues to use SDDM's login
and session management.

To diagnose a missing second login, run these in a terminal started directly
from the active graphical session:

```sh
systemctl status erm-greetd-switch.service
journalctl -b -u erm-greetd-switch.service
/opt/erm-user/bin/erm-desktop switch-targets
```

An empty successful target list means there is no named, locked desktop to
resume. **Switch user** can still open the waiting greeter on tty8.

### WM exit and complete session cleanup

The session host observes herbstluftwm's OS PID and process start time every
250 milliseconds. Erlang port exit notifications alone are insufficient:
terminals, panels and autostart children can inherit the WM's stdout/stderr
descriptors, keeping the port open after the actual WM process has exited.
That formerly left the desktop waiting indefinitely instead of returning to
login. A dead or zombie WM now starts logout even while children hold its
output pipe. Cleanup does not signal a stale WM PID from a lingering port.

Before starting the WM, the host captures its actual logind session with
`loginctl show-session self` and checks its ID, user, local-session flag,
class and scope. It does not select a session from a possibly stale tmux
environment or from whichever graphical login happens to be active. Native
greetd sessions can retain logind's `tty` type while ERM runs Xorg, so `x11`
is not a prerequisite for identifying this owned session.

Logout first stops ERM's graphical user units and clears its published manager
environment, then cleans up the WM and any owned X server. Finally it requests
`loginctl --no-ask-password terminate-session` for the captured session only.
That last request may terminate the host itself. It never uses `terminate-user`,
stops the user manager or enumerates all of the user's processes. Unrelated
SSH logins and background services are outside this session's cleanup.

User services run outside logind's session scope, which is why the existing
`PartOf=graphical-session.target` relationship for ERM's tmux and MPV services
remains necessary. The managed desktop now starts a new `clipmenud` directly,
like dunst and kdeconnectd, so that helper stays in the login scope. It does
not take ownership of an already-running clipboard daemon. Nonmanaged
herbstluftwm configurations retain the previous `clipmenud.service` start.

If logind cannot identify a local owned session, ERM still performs its bounded
WM/Xorg and graphical-unit cleanup and returns control to the display manager;
it does not guess a session to terminate. The host reports the missing session
ownership in its log. Full login-scope cleanup needs a working PAM/logind login.

The session host is separate from `erm-user.service`. After upgrading code in
this section, begin a fresh graphical login; restarting the user runtime or
reloading herbstluftwm cannot replace the already-running session host.

To let Ctrl+Alt+Backspace reach the menu, the bundled keybinding setup removes
the active XKB option `terminate:ctrl_alt_bksp` if present, preserving the other
options. This is a change to the current X session only. The package includes
`xorg-setxkbmap` on Arch, `x11-xkb-utils` on Debian and `setxkbmap` on Fedora.
If preparation fails, Super+Shift+Q remains available and the startup log
explains why Ctrl+Alt+Backspace was not registered.

### Why there is a native terminal owner

Linux Erlang port spawning can call `setsid()`. Xorg needs the controlling VT
for console ioctls, and Xorg.wrap checks console descriptors. Starting Xorg
through an ordinary detached port therefore fails on common rootless systems.
`erm_tty_owner` is started before BEAM and forks Xorg in the original greetd
session. It has no setuid bit or extra capabilities. Its private local protocol
starts only the configured Xorg executable and relays output/exit status.
Erlang owns the cookie, configuration, readiness, supervision and stop decisions.

## Preserving your desktop and tmuxpy layout

Your existing `~/.tmux/configs/default.yml`, `outer.conf`, `inner.conf` and
`common.conf` take precedence and are not overwritten. The Erlang `tmux_py`
module now supports the uploaded flat named definitions and preserves YAML
window order. `term1.damage: {}` resolves the separate top-level `damage`
definition into the inner server. It does not become an empty workspace or an
extra outer terminal. Direct SSH commands remain in their original outer panes.

| Outer session | Supplied layout | Existing shortcut |
| --- | --- | --- |
| `term0` | `system` inner workspace | F11 |
| `term1` | `dev`, `bdd`, `home`, `doco`, `damage`, plus direct SSH windows | F12 |
| `term2` | `local`, `staging`, `prod` inner workspaces | XF86Launch5; F10 in touch mode |

Outer tmux keeps `Ctrl-b`, the top status bar and Shift-arrow controls. Inner
tmux keeps `Ctrl-a` and Alt-arrow/digit controls. Initialization, attachments and
desktop shortcuts all use the same resolved socket for each server.

For new accounts without tmuxpy files, the release includes shell-only defaults.
The exact uploaded personal YAML is retained as
`priv/tmux/configs/tmuxpy-supplied.example.yml` and is never chosen automatically
for another account. Its directories and SSH tools must exist when you choose
to use it. Commands run only when a corresponding window is first created;
reconciliation does not replay commands in running panes.

The desktop uses bundled autostart explicitly so all modules ship with the
release. It reads per-user overrides from
`${XDG_CONFIG_HOME:-$HOME/.config}/herbstluftwm/local.sh` and `local-post.sh`.
Your existing autostart is preserved and is not executed a second time at login.

Existing X11 repair, clipboard and window-menu helpers still use Python 3.
Tmux orchestration stays in Erlang; login/autostart does not spawn `tmux.py`.
See [tmux-workspaces.md](tmux-workspaces.md) for configuration, endpoint
selection, idempotence and adopted-server lifetime details.

## Build the standalone release or native package

The supplied parent `rebar.config` now wires the full desktop staging into the
existing `erm_user` release. The separate `apps/erm_user` app and its
`config/erm-user.sys.config` / `config/erm-user.vm.args` are included in the
updated source bundle, recovered from the earlier userspace service patch.
Build from the parent repository with its remaining dependencies and hooks.
A binary package does not need a source checkout after installation.

Use the existing Erlang/rebar3 and native GTK4/libshumate development toolchain.
The authentication helper and tty owner now build automatically. The release
already includes `{yamerl, load}`; staging verifies its actual boot graph.

```sh
apps/erm/packaging/userspace/build.sh release
apps/erm/packaging/userspace/build.sh tar
```

The release is `_build/prod+erm_user/rel/erm_user`; the archive is
`_build/prod+erm_user/rel/erm-user-desktop.tar.gz`. `REBAR_BASE_DIR` is honored
through Rebar's exported build directory. `packaging/desktop/build.sh` remains
a compatibility entry for the same commands. `ERM_NATIVE_VOICE=0` skips the
separate optional voice build when intended.

To build a native package, install FPM on the build host and choose its target:

```sh
apps/erm/packaging/userspace/build.sh pkg --target arch
# Or --target deb, or --target rpm for Fedora package dependencies.
```

Optional arguments are `--version VERSION`, `--arch ARCH`, and `--out DIRECTORY`.
Without `--out`, package output is under `_build/pkg/<target>`. Compile on the
matching distribution and architecture: selecting a package format does not
convert the native binaries to another platform's ABI.

The dedicated `erm_pkg` profile produces package/release name `erm-user` so the
plugin installs at `/opt/erm-user`. The ordinary release remains `erm_user`.
A scoped Erlang configuration adapter evaluates the parent config/script, then
selects only this standalone release, overlay and package metadata for the
explicit ERM build. This is necessary because Rebar's additive profile merge
otherwise retains Damage's release and the packaging plugin can choose it.
Ordinary Damage builds retain their original configuration.

The ERM package declares its own runtime dependencies and after-install hook.
It does not install a system ERM worker or reuse Damage's system-service hook.
The native package includes systemd, greetd, the X11 stack, herbstluftwm, tmux,
Python 3, GTK4/libshumate and xterm. Your installed `st` remains preferred.
Other desktop utilities retain their existing conditional startup.

Raw `rebar3 tar` is rejected for this standalone profile: Rebar's combined tar
provider bypasses release shell hooks. The wrapper archives the verified,
staged release, so its helpers and setup commands are included.

## Automatic installation and graphical startup

Install or upgrade the generated `erm-user` package with your distribution's
package manager. Its setup hook installs `erm-dm` and `erm-session` in
`/usr/bin`. For a tar release, run the installer from the extracted directory.

```sh
sudo ./share/erm-user/install.sh
```

For a source install, build and install from the full repository root.
This example keeps your login manager until you explicitly enable ERM.

```sh
apps/erm/packaging/userspace/build.sh release &&
sudo apps/erm/packaging/userspace/install.sh _build/prod+erm_user/rel/erm_user --login-manager keep
```

Setup performs these actions automatically:

1. Installs the immutable release at `/opt/erm-user`. Tar upgrades retain the
   prior release under `/opt/erm-user.previous.*` before swapping in the new one.
2. Installs `erm-user.service`, its display-readiness condition, and the ERM
   session target. Enables the user service globally for graphical logins with
   `systemctl --global enable erm-user.service`.
3. Installs an XDG autostart hook that validates the authenticated local display,
   imports its environment, and starts the user service. Existing active user
   managers are refreshed. Where the graphical target is already active, setup
   requests a start through the same credential gate; an active ERM service is
   left running. No manual enable command is required.
4. Adds **ECAI Desktop (herbstluftwm)** to the existing login manager's X11 session menu.
5. Installs the ERM greeter account, role configs and dedicated greetd config.
6. Offers to make the ERM login screen the default at the next boot.

### Start a session

In an existing graphical login, run these commands as your user without
`sudo`. They check the display credentials, start the user service and show
its status. Your window manager stays in place.

```sh
erm-session check &&
erm-session start &&
erm-session status
```

`erm-session` and `erm session` both support `start`, `check` and `status`.
Both default to `start`, also available as `erm start`. Graphical logins normally start the
service automatically. SSH and text logins do not trigger autostart.
Setup leaves lingering disabled unless you already enabled it.

For the full desktop with Xorg, herbstluftwm and nested tmux, select
**ECAI Desktop (herbstluftwm)** at your existing login screen. Alternatively, sign in
directly on a free local text console outside tmux and run `erm-session tty`
without `sudo`. Your user must have no active desktop or ERM service, and the
configured X display must be free. **Quitting the desktop ends that console
login.** This one-off launch leaves the boot settings unchanged.

The Xsession entry uses `erm-desktop xsession`: it validates the X server and
Xauthority already supplied by the existing manager, then owns only its WM and
user runtime. It does not start or terminate that manager's Xorg and does not
remove its authority file. This path needs no controlling-terminal broker.

The regular XDG hook respects a live managed ERM session. Managed readiness uses
the WM nonce plus the owning process PID/start identity; stale manager variables
cannot make a dead login appear ready.

## Make ERM the default login screen

The default installation policy is `ask`. With a terminal, setup reports the
current canonical display manager and default target, then asks:

```text
Select greetd with the ERM login screen and graphical.target for the next boot.
The running desktop and login manager will continue unchanged.
Apply this next-boot change? [y/N]
```

Without a terminal, setup keeps the current manager. To switch later, use
`erm-dm` or the equivalent `erm dm`. The check runs the greeter preflight
without changing boot settings. Confirm the switch when prompted.

```sh
sudo erm-dm check &&
sudo erm-dm enable &&
sudo erm-dm status
```

Look for `ERM login selected for next boot: yes`. Save your work and reboot
when ready. The current login stays open. Run `erm-dm` without `sudo` for
basic status. Root can also inspect the saved configuration.

After confirmation and preflight, ERM saves the original manager, enabled states,
default target, and exact display-manager alias/drop-in under
`/var/lib/erm-desktop/login-manager/original`. It installs the dedicated greetd
ExecStart override, disables the previous manager for future boots, enables
greetd, and selects `graphical.target`. Both `/usr/bin/greetd` and the Debian
`/usr/sbin/greetd` location are supported.

Failed activation attempts to restore the preceding boot settings. Repeated
activation preserves the original rollback record. For unattended installation,
pass `--login-manager keep` or `--login-manager enable` to the tar installer.
The package hook accepts `ERM_LOGIN_MANAGER=ask|keep|enable`. For a later
unattended switch use `sudo erm-dm enable --yes`.

### Restore the previous login screen

Run this before removing an active ERM login package or to undo the switch.

```sh
sudo erm-dm restore
```

Restore takes effect at the next boot and accepts `--yes` to skip confirmation.
If the PATH aliases are missing, use
`sudo /opt/erm-user/bin/erm-setup login-manager restore`.

### Configuration and offline images

| Installed path | Purpose |
| --- | --- |
| `/usr/lib/systemd/user/erm-user.service` | Graphical user runtime and readiness check |
| `/usr/lib/systemd/user/erm-session.target` | ERM-managed graphical lifecycle |
| `/etc/xdg/autostart/erm-autostart.desktop` | Existing-desktop environment import/start |
| `/usr/share/xsessions/erm-herbstluftwm.desktop` | ERM session in the current login manager |
| `/etc/erm/greeter.config` | Login UI and display settings |
| `/etc/erm/session-host.config` | Catalog, unit/target and readiness deadline |
| `/etc/greetd/erm.toml` | Dedicated ERM greetd configuration |
| `/etc/systemd/system/greetd.service.d/erm.conf` | Created only after the manager switch is approved |

Existing configuration is preserved; changed templates are written with
`.erm-new`. Resolve these before login-manager activation. User dotfiles,
`/etc/greetd/config.toml`, and Damage bridge credentials are not overwritten.
`user.config.example` shows optional tmux settings to merge into the existing
user configuration format.

For image building, `erm-setup install ... --root /absolute/image` writes under
that root and uses `systemctl --root` for global unit enablement. It never
contacts running managers. The image includes sysusers and tmpfiles definitions
to create the greeter account at boot. `erm-dm --root /absolute/image`
supports status/check/enable/restore with file-only preflight. A local PAM/seat
check is still needed before deploying an image.

### Release permissions and login preflight

The installed `/opt/erm-user` tree is shared executable code and static data.
It must be readable/searchable by the `erm-greeter` account and each desktop
user. Runtime homes, credentials, authority files and user settings stay in
their existing private locations outside that release tree.

The standalone build sets umask `022` in its own process. ERM terminals can
inherit the runtime's private `0077` umask; that is appropriate for runtime
data, but formerly produced root-only release-version directories after package
installation. Staging now also normalizes cached relx output: directories and
executables become `0755`, ordinary data files become `0644`, and the generated
desktop clean boot files explicitly use `0644`. Validation rejects links outside
the release, shared hardlinks and a retained `.erlang.cookie` before it changes
permissions. It never changes user runtime directories or installed secrets.

Pacman warns when an existing directory has different permissions, then retains
that directory's mode. Reinstalling a corrected package therefore does not by
itself repair a release directory left at `0700`. Staging records the actual
package directories in `share/erm-desktop/public-directories.manifest`.
`erm-setup post-install` validates the complete manifest and restores only those
directories to `0755` before checking the release. It rejects unsafe paths,
symlinks, unexpected ownership and writable manifest paths; it does not change
file modes or directories absent from the manifest.

The standalone Arch build supplies the setup hook for both FPM `--after-install`
and `--after-upgrade`. This matters for same-version reinstalls, which pacman
also handles through `post_upgrade`. The build wrapper adds the upgrade hook
only for Arch packages and preserves any explicitly supplied upgrade hook.
Both paths run the same idempotent setup without restarting the running desktop.
After installing a package with this migration, the setup can also be rerun:

```sh
sudo /opt/erm-user/bin/erm-setup post-install --login-manager keep
```

Inspect the installed release without starting Erlang or a graphical session:

```sh
/opt/erm-user/bin/erm-desktop check-release
```

This checks the version selected by `releases/start_erl.data`, its clean boot,
the bundled runtime and public payload permissions. Tar installation calls the
same check before copying the release. Package setup first repairs declared
directory modes, then checks the release before enabling services or changing
login-manager configuration. Login-manager activation calls the check for both
live systems and offline images. Live activation also runs the normal
`erm-desktop check` as `erm-greeter` through `runuser`, so root's broader access
cannot conceal a permission failure. The launcher identifies the exact missing
or inaccessible path rather than reporting one combined generic boot/runtime
error. These checks do not start Xorg or replace an active desktop.

If the login screen reports an incomplete release, switch to another TTY and
inspect package integrity and greeter access separately:

```sh
sudo pacman -Qkk erm-user
sudo -u erm-greeter /opt/erm-user/bin/erm-desktop check
```

A package integrity check can pass when the package itself records restrictive
permissions. The actual greeter check is still required. Do not substitute the
ordinary `start.boot` for `desktop_clean.boot`; the latter deliberately excludes
the user runtime and home startup hooks.

Restore works even if the Erlang runtime is broken. If SDDM was the previous
manager, use `sudo erm-dm restore` from a TTY and reboot when ready.
For immediate recovery **only if you can safely end the current graphical
login**, run these commands from a TTY after restoring SDDM.

```sh
sudo systemctl stop greetd.service &&
sudo systemctl start sddm.service
```

Choose a previously working non-ERM session until the rebuilt package passes
the greeter check. After installing and validating the corrected release,
`sudo erm-dm enable` selects ERM again for the next boot.

## Check the first login

```sh
systemctl --user status erm-session.target erm-user.service
systemctl --user list-units 'erm-tmux-*'
herbstclient get_attr my_erm_session_ready
journalctl --user -u erm-user.service -b --no-pager
/opt/erm-user/bin/erm-user logs
```

Use the actual published sockets to inspect nested tmux:

```sh
outer_socket=$(herbstclient getenv ERM_TMUX_OUTER_SOCKET)
inner_socket=$(herbstclient getenv ERM_TMUX_INNER_SOCKET)
tmux -N -S "$outer_socket" list-sessions
tmux -N -S "$inner_socket" list-sessions
tmux -N -S "$outer_socket" show-options -g prefix
tmux -N -S "$inner_socket" show-options -g prefix
```

The supplied YAML should produce outer sessions `term0`, `term1`, `term2` and
their named inner workspaces. Prefixes should be `C-b` and `C-a`. Test both
layers, then restart just the user runtime:

```sh
systemctl --user restart erm-user.service
```

The desktop, newly managed tmux panes and separately owned MPV should survive.
The outer `term0` session also has a dedicated `erm` console window; select it
with `Ctrl-b w`. Its shell attaches to the live user VM and follows service
restarts. Detach with Ctrl-D to leave ERM running. See
[console and MPV startup](erm_shell_mpv.md) for commands and diagnostics.
Finally quit the WM
and confirm the greeter returns. New managed servers stop on graphical logout;
adopted servers keep their pre-existing lifecycle.

## Diagnostics and recovery

```sh
journalctl -u greetd.service -b --no-pager
journalctl --user -u erm-user.service -b --no-pager
/opt/erm-user/bin/erm-user logs
```

Use `/opt/erm-user/bin/erm-user shell` to attach from an interactive terminal,
after detaching any existing console with Ctrl-D. Useful APIs in the user VM:

```erlang
erm_tmux:status().
erm_tmux:sync().
erm_mpv:status().
erm_sup:optional_status().
```

`erm_dm:diagnostics()` and `erm_dm_session_host:status()` belong to the separate
login/session-owner VM and are not expected to be running in the user shell.
The user journal records service events; `erm-user logs` reads Erlang output and
the console transcript from the private rotating log directory.

The session host reports `phase => waiting_for_runtime` and
`runtime_last_error` while a user-unit start fails or is skipped. It retries
every five seconds by default; `user_runtime_retry_ms` in session-host settings
can select 1000 through 60000 milliseconds. It stops stale runtime state and
imports login credentials once, rather than repeating that teardown during
each retry. Logout cancels the retry. The service readiness helper logs a short
reason such as `display_probe_failed` or `wm_readiness_token_mismatch`, without
printing authority paths, tokens or cookies.

The reported 7 December login already had an active user unit, so a skipped
start does not explain that particular missing-UI report. Check the installed
runtime version, per-user GTK/media overrides and the media diagnostics above.
The bundled [herbstluftwm guide](../priv/herbstluftwm/README.erm.md) describes
Hotlotus layout detection, visible media placement and terminal recovery.

`erm_dm:restart_erm/0` uses a nonblocking user-unit restart so it cannot wait for
its own VM to stop. `erm_dm:logout/0` asks logind to end the authenticated session.
The fixed launcher does not expose remote evaluation or share a Damage cookie.

If login fails, use another TTY to inspect the greetd journal and run
`sudo erm-dm restore`. This restores the previous manager, default boot
target and any original greetd override for the next boot. The current
session stays open.

## Authentication and display boundaries

Choose an account and select **Sign in**. The configured default desktop is
already selected. Open **Session & power** to choose another desktop, restart,
or power off. The status line shows when to answer the native verification
prompt, when the desktop is opening, and when you can retry. The short fades
respect the GTK animation setting.

When the password field is selected and no physical keyboard is detected,
ERM DM opens the [virtual keyboard](virtual-keyboard.md) automatically.
The field slides into view over the chooser. The keyboard fills the bottom
of the display and stays in place while the field moves. Use the keyboard
icon beside the field to show or hide the keys. Use the back arrow or Escape
to return to the chooser, or the forward arrow or Enter to continue.

Greetd owns PAM and account policy; ERM owns the UI and session lifecycle. Only
the native `erm_greetd_auth` helper handles password responses. Erlang sends the
username and catalog session ID and receives fixed state tokens. Responses
are kept out of Erlang mailboxes, environment and argv. The helper clears its
response buffers and disables dumps.

The greeter clean boot uses a private OTP home and fresh cookie. Its GTK
distribution binds to loopback and permits the intended native node. The
authenticated session-owner VM needs no distribution. Neither login role
starts `erm.app`, Damage, HTTP, media or voice services.

Managed display validation probes only its supplied display/authority pair.
A bad cookie cannot redirect the login UI, widgets or tmux into another display.
Each authority file has mode 0600 under a private owned runtime directory;
Xorg disables TCP listeners. The terminal owner does not elevate privileges.

## Validation

```sh
apps/erm/test/dm_isolated/run.sh
bash apps/erm/test/virtual_keyboard/run.sh
python3 apps/erm/test/dm_switch_isolated/test_switch.py
python3 -m unittest discover -s apps/erm/test/session_actions_isolated
apps/erm/test/tmux_isolated/run.sh
python3 apps/erm/test/herbst_isolated/test_herbst.py
python3 apps/erm/test/desktop_isolated/test_managed_display.py
python3 apps/erm/test/desktop_isolated/test_packaging.py
apps/erm/test/desktop_isolated/run_identity.sh
python3 apps/erm/test/tty_owner_isolated/test_tty_owner.py
python3 apps/erm/test/packaging_install_isolated/test_setup.py
python3 apps/erm/test/packaging_install_isolated/test_login_manager.py
python3 apps/erm/test/session_install_isolated/test_session_install.py
apps/erm/test/session_install_isolated/run_inherited.sh
apps/erm/test/release_packaging_isolated/run.sh
```

These exercise real Erlang supervisors/ports/planning with recorded external
commands, and real desktop script/launcher logic in private test trees. The
C-node identity test links against libei. The tmux suite needs the built
yamerl ebin directory (`ERM_TEST_YAMERL_EBIN` if not auto-discovered) and runs its
real tmux smoke test on hosts permitting Unix sockets. The native terminal-owner
test directory contains its separate pseudo-terminal/Unix-socket lifecycle test.

The integration environment does not permit those sockets and lacks the GTK4
SDK and a real PAM/VT session. Native GTK, real login, systemd ownership and
logout need target-machine testing. The recovered `apps/erm_user` source and
config are now included. A complete parent release still needs the rest of its
build hooks/dependencies and native development toolchain. The supplied parent
`rebar.config` is patched and exercised with real Rebar profile-merging APIs.

## Primary interface references

- [greetd IPC](https://man.archlinux.org/man/greetd-ipc.7.en): PAM conversation,
  fixed command/environment and handoff after greeter exit.
- [herbstluftwm](https://herbstluftwm.org/herbstluftwm.html): explicit autostart,
  custom root attributes and environment commands.
- [systemd session units](https://www.freedesktop.org/software/systemd/man/latest/systemd.special.html):
  session-specific targets and graphical-service lifetime.
- [loginctl](https://www.freedesktop.org/software/systemd/man/latest/loginctl.html):
  actual caller session identity and termination of its remaining processes.
- [Erlang EI](https://www.erlang.org/doc/apps/erl_interface/ei_connect.html):
  explicit C-node identity for the isolated greeter.

- [DamageBDD/rebar3_pkg provider](https://github.com/DamageBDD/rebar3_pkg/blob/ae48043e7b1332e499a6c4650d8a678903d92f69/src/rebar3_pkg_prv.erl): release selection, install prefix and after-install hook interface used by the standalone package checks.
