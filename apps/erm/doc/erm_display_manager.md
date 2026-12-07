# ERM login, herbstluftwm and nested tmux

The ERM login screen authenticates through greetd/PAM, starts an authenticated
herbstluftwm desktop, and launches the per-user ERM runtime. That runtime
reconciles the same outer/inner tmux configuration used by tmuxpy. The standalone
package installs and enables the user service, supplies an ERM session entry to
existing login managers, and offers a reversible switch to the ERM login screen.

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
tmux servers, closes WM/Xorg, removes that login's authority file, and returns
to the greeter. Existing tmux servers are adopted in place; their original
service ownership still determines their lifetime.

This supports **one graphical login per Unix user**. The user's systemd manager
environment and `erm-user.service` are shared by that account's logins. This is
not a concurrent multiseat implementation.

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
`config/erm-user.sys.config` / `config/erm-user.vm.args` remain the project's
existing user-runtime entry. Build from the full repository containing them.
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

Install the generated package with the distribution's package manager. Its
`40-erm-setup.sh` after-install hook automatically runs the common setup command.
For a tar release, run its included installer instead:

```sh
sudo ./share/erm-user/install.sh
```

The source-tree installer also accepts an explicit prepared release directory:

```sh
sudo apps/erm/packaging/userspace/install.sh _build/prod+erm_user/rel/erm_user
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
4. Adds **ERM (herbstluftwm)** to the existing login manager's X11 session menu.
5. Installs the ERM greeter account, role configs and dedicated greetd config.
6. Offers the concrete next-boot login-manager switch described below.

GUI work is gated on a real graphical login. TTY/SSH logins and boot without a
display do not start it. Lingering is not required or enabled. The machine's
login screen is a system service; the authenticated ERM desktop workers are user
services and start after login.

For an already-running X11 desktop, run this as that desktop user to import its
credentials and start ERM now:

```sh
/opt/erm-user/bin/erm-session start
```

Otherwise it starts through the installed hooks at the next supported graphical
login. Minimal window managers that do not run XDG autostart or activate
`graphical-session.target` should use the supplied **ERM (herbstluftwm)** session
entry. Selecting that entry starts the complete managed desktop and tmux layout.

The Xsession entry uses `erm-desktop xsession`: it validates the X server and
Xauthority already supplied by the existing manager, then owns only its WM and
user runtime. It does not start or terminate that manager's Xorg and does not
remove its authority file. This path needs no controlling-terminal broker.

The regular XDG hook respects a live managed ERM session. Managed readiness uses
the WM nonce plus the owning process PID/start identity; stale manager variables
cannot make a dead login appear ready.

## Prompt and hook for replacing the system login manager

The default installation policy is `ask`. With a terminal, setup reports the
current canonical display manager and default target, then asks:

```text
Select greetd with the ERM login screen and graphical.target for the next boot.
The running desktop and login manager will continue unchanged.
Apply this next-boot change? [y/N]
```

Without a terminal, it keeps the current manager and prints the explicit command.
You can invoke the same hook at any later time:

```sh
sudo /opt/erm-user/bin/erm-setup login-manager status
sudo /opt/erm-user/bin/erm-setup login-manager enable
```

After confirmation and preflight, it saves the original manager, enabled states,
default target, and exact display-manager alias/drop-in under
`/var/lib/erm-desktop/login-manager/original`. It installs the dedicated greetd
ExecStart override, disables the previous manager for future boots, enables
greetd, and selects `graphical.target`. Both `/usr/bin/greetd` and the Debian
`/usr/sbin/greetd` location are supported.

This never stops or restarts the current manager, uses `--now`, or reboots the
machine. Reboot when ready to test the ERM login screen. Failed activation rolls
back to the preceding boot settings; repeated activation preserves the original
rollback record.

For an unattended installation with an explicit policy:

```sh
sudo ./share/erm-user/install.sh --login-manager keep
sudo ./share/erm-user/install.sh --login-manager enable
```

The package after-install hook accepts `ERM_LOGIN_MANAGER=ask|keep|enable` in its
environment. For a later noninteractive switch, use the fixed hook directly:

```sh
sudo /opt/erm-user/bin/erm-setup login-manager enable --yes
```

Restore the original manager and boot settings with:

```sh
sudo /opt/erm-user/bin/erm-setup login-manager restore
```

Restore is also a next-boot change and supports `--yes`. Restore before removing
the package if ERM is the selected system login manager. The current packaging
plugin exposes after-install hooks, not an automatic before-removal restore.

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
contacts running managers. Greeter sysusers/tmpfiles definitions are included
for boot; live account creation is deferred. `erm-login-manager --root` supports
status/enable/restore for the image, with file-only preflight. A local PAM/seat
check is still needed before deploying an image.

## Check the first login

```sh
systemctl --user status erm-session.target erm-user.service
systemctl --user list-units 'erm-tmux-*'
herbstclient get_attr my_erm_session_ready
journalctl --user -u erm-user.service -b --no-pager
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

The desktop and newly managed tmux panes should survive. Finally quit the WM
and confirm the greeter returns. New managed servers stop on graphical logout;
adopted servers keep their pre-existing lifecycle.

## Diagnostics and recovery

```sh
journalctl -u greetd.service -b --no-pager
journalctl --user -u erm-user.service -b --no-pager
```

Useful APIs in the appropriate local VM:

```erlang
erm_dm:diagnostics().
erm_dm_session_host:status().
erm_tmux:status().
erm_tmux:sync().
```

`erm_dm:restart_erm/0` uses a nonblocking user-unit restart so it cannot wait for
its own VM to stop. `erm_dm:logout/0` asks logind to end the authenticated session.
The fixed launcher does not expose remote evaluation or share a Damage cookie.

If login fails, use another TTY to inspect the greetd journal and run
`sudo /opt/erm-user/bin/erm-setup login-manager restore --yes`. This restores the
recorded previous manager and default target for the next boot, including any
original greetd override. The running session is not terminated by the hook.

## Authentication and display boundaries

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
logout need target-machine testing. Building the complete parent release also
requires the separate `apps/erm_user` application and its config files, which
were not in the provided subtree archive. The supplied parent `rebar.config` is
now patched and exercised with real Rebar profile-merging APIs.

## Primary interface references

- [greetd IPC](https://man.archlinux.org/man/greetd-ipc.7.en): PAM conversation,
  fixed command/environment and handoff after greeter exit.
- [herbstluftwm](https://herbstluftwm.org/herbstluftwm.html): explicit autostart,
  custom root attributes and environment commands.
- [systemd session units](https://www.freedesktop.org/software/systemd/man/latest/systemd.special.html):
  session-specific targets and graphical-service lifetime.
- [Erlang EI](https://www.erlang.org/doc/apps/erl_interface/ei_connect.html):
  explicit C-node identity for the isolated greeter.

- [DamageBDD/rebar3_pkg provider](https://github.com/DamageBDD/rebar3_pkg/blob/ae48043e7b1332e499a6c4650d8a678903d92f69/src/rebar3_pkg_prv.erl): release selection, install prefix and after-install hook interface used by the standalone package checks.
