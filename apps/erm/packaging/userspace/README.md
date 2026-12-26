# ECAI Desktop installation and startup

For the single DamageBDD distribution with ECAI Desktop and Robotics Lab,
use [the unified build](../../../../packaging/unified/README.md). It shares
the same desktop staging and installer. The instructions below cover the
separate `erm-user` package for existing deployments.

On Arch Linux x86_64, select the desktop package from the NFT-backed installer.
To check the latest published package before installing it, run:

```sh
curl -fsSL https://run.damagebdd.com/install | bash -s -- --package erm-user --check
```

To install it, run:

```sh
curl -fsSL https://run.damagebdd.com/install | sudo bash -s -- --package erm-user
```

The installer looks up `erm-user-archlinux-x86_64`, checks the package digest,
then compares its native package identity and bundled OTP version with the
release. Use `--version VERSION` to select a specific published release.
Publish this target with `features/devops/docker_build_erm_user_arch.feature`.
Each new build needs its own packaged release version.

Use `apps/erm/packaging/userspace/build.sh release`, `tar`, or
`pkg --target arch|deb|rpm`. Desktop staging is automatic in all three paths;
`packaging/desktop/build.sh` delegates to the same entry. Native package builds
require FPM and a matching distro/architecture build environment.

### ECAI Robotics Lab

The standard desktop release, tar archive and native packages all include
[ECAI Robotics Lab](../../doc/ecai_robotics_lab.md). No separate Junior
installer, Python Bluetooth application or second runtime is needed.
The branding changes keep the `erm-user` package, CLI, service names, XDG IDs
and existing notebooks compatible with earlier installations.

The desktop build host needs a C compiler, make, pkg-config and the GLib/GIO
development headers. Staging checks the lab's embedded OTP modules and
rebuilds the production Apitor helper directly in the release. No adapter
or Bluetooth service is needed to build. The desktop package includes the
launcher, adult approval policy and guide. Native packages declare BlueZ,
polkit and a graphical authentication agent as dependencies. A tar install
needs the equivalent dependencies on the target machine.

After upgrading, restart the graphical session as the same standard user.
Choose **ECAI → ECAI Robotics Lab** or search for **Apitor**. The app opens in
simulation. A new session does not automatically scan, connect or run a plan.
The installer never writes into a user's home directory to remove old menu
shortcuts. The ECAI launcher hides the old Junior alias. A manually installed
shortcut may remain visible in another desktop's application menu.

### Release permissions

The build selects umask `022` for public package artifacts, independently of an
ERM terminal's private runtime umask. Staging also fixes cached release modes:
directories/executables `0755`, data including the clean boot files `0644`.
Only the selected immutable build release is normalized. Runtime cookies,
user configuration and logs belong outside it; staging rejects a retained
`.erlang.cookie` and links outside the release before changing permissions.

`/opt/erm-user/bin/erm-desktop check-release` performs a shell-only layout and
public-permission check, including the active version's `desktop_clean.boot`
and bundled ERTS. Setup and login-manager activation use this check before their
mutations. Live activation also checks the actual runtime as `erm-greeter`
through `runuser`. An after-install failure cannot roll back files that the
package manager already installed; the staging checks prevent producing the
known private-permission payload in the first place.

The native package after-install hook runs `/opt/erm-user/bin/erm-setup post-install`.
For a tar release run `sudo ./share/erm-user/install.sh`. Both automatically
enable `erm-user.service` globally for graphical logins, install the validated
XDG autostart hook and the **ECAI Desktop (herbstluftwm)** session entry, and offer the
next-boot login-manager switch. No user service enable command or linger setting
is needed. Active graphical user managers receive a gated start request; an
already-running ERM unit is left running. The desktop is not restarted.

Use `--login-manager keep` or `--login-manager enable` with the tar installer.
Without an interactive terminal, the default is to keep your current manager.
Install or upgrade the package or tar release to get the new commands.
To make ERM the default login screen later, run the following and confirm
when prompted.

```sh
sudo erm-dm check &&
sudo erm-dm enable &&
sudo erm-dm status
```

Check for `ERM login selected for next boot: yes` and reboot when ready.
The current desktop stays open. To undo the change, run `sudo erm-dm restore`
before rebooting or removing the package. Enable and restore accept `--yes`.

Run `erm-session start` in an existing graphical login as your desktop user.
For the full desktop, choose **ECAI Desktop (herbstluftwm)** at sign-in or run
`erm-session tty` from a free local text console outside tmux, without
`sudo`. Quitting the desktop ends that console login.

The complete setup, build-profile rationale, rollback and offline-image workflow
are documented in [erm_display_manager.md](../../doc/erm_display_manager.md).

## Commands on PATH

For native Android/iOS music players, the optional [Subsonic API](../../doc/erm_subsonic.md)
serves the existing ERM DJ catalogue and original audio. Configure its dedicated
password and listener in the user config; it is disabled by default and runs
independently of an open player window.

Installation adds `erm`, `erm-shell`, `erm-desk`, `erm-dm` and `erm-session`
to `/usr/bin`. You can also use `erm dm` and `erm session`. Run the following
as your desktop user.

```sh
erm start
erm apps
erm lens
erm chat
erm locate
erm locate status
erm locate reload
erm dj
erm gym
erm player
erm shell
```

`erm open APP` is equivalent to `erm APP`. Run `erm appearance` to open
[Theme & Appearance](../../doc/erm_appearance.md). Other apps include Lens, Chat,
Locate, DJ, Games, [Gym](../../doc/erm_gym.md), Shop, Packages, Player, Maps, Anatomy,
Voice and Node Unlock.
Use `erm apps` to list their command names even when the service is stopped. `erm status`, `erm logs`, `erm check`, `erm stop`
and `erm credentials` expose the existing service helpers.

`erm-shell` is an alias for `erm shell`; both accept `--reconnect`. Only one
terminal can attach to the service console. Ctrl-D detaches without stopping
the VM. App commands open windows in the existing user runtime and leave it
running after the command exits. They respect disabled GTK/media settings.

ERM Desk runs independently of the ERM user service. Try `erm-desk preview`
in a window or open **ECAI Desktop Settings** with `erm-desk settings`.
The bundled herbstluftwm session starts it by default. To disable this, put
`ERM_DESK=off` in `${XDG_CONFIG_HOME:-$HOME/.config}/herbstluftwm/local.sh`
and run `herbstclient reload`. Tar installations need GTK 3, Python 3,
PyGObject with Cairo support, and a session bus. Weather uses `curl` with
system CA certificates. Native packages include these dependencies.

After upgrading a running older package, restart `erm-user.service` once to
load the new CLI endpoint. Package setup leaves a running desktop alone. The
endpoint is a private socket under `$XDG_RUNTIME_DIR/erm-user`, or the same
`ERM_USER_RUNTIME_DIR` override used by the service. It supports fixed app
names only and does not enable network RPC or evaluate Erlang expressions.

Setup refuses to replace unrelated commands at those paths. Native package
removal cleans up only ERM's own aliases. Upgrades preserve them.
The release also works through `bin/erm` before system
installation. See [erm_cli.md](../../doc/erm_cli.md) for validation details;
the installed copy is `/opt/erm-user/share/erm-user/cli.md`.

`erm locate` opens local file search. The same index is available from
`elocate` without a running desktop. Setup preserves any existing command
at `/usr/bin/elocate`. Use `/opt/erm-user/bin/elocate` in that case. Run as
your regular desktop user. The native helper needs the SQLite, Zstandard
and OpenSSL 3 libcrypto runtimes. Case-insensitive searches also need GLib. Keep
`ECAI_LOCATE_HOME` and `XDG_STATE_HOME` consistent between terminal and
desktop if you override either. ERM supervises a local watcher without
starting the ECAI service or opening a window. It scans registered online
folders on login, on changes and every five minutes. Use **Schedule** in
`erm locate` to turn this off, change the interval or set a daily local
time. Stop older foreground watchers once before upgrading. For a standalone
`--paths-only` index, use a different `ECAI_LOCATE_HOME` from the desktop's
full catalogue.

`erm locate reload` rereads the schedule and requests a scan when enabled.
The updated user unit also accepts `systemctl --user reload erm-user.service`
for this action. Use `erm locate status` to check progress. Changes to the
packaged code or unit itself need a new deployment and session restart.
See [ECAI Locate](../../../ecai/doc/ECAI_LOCATE.md) for setup and troubleshooting.

## Build toolchain and inherited runtime environment

Desktop staging builds the native Locate executable with a C11 compiler,
Linux headers and the SQLite, Zstandard and OpenSSL 3 development files.
Set `CC` to the compiler executable to override `cc`.

Build with a complete development OTP. `build.sh` invokes the supplied
`rebar3.sh`, which checks the `erl` candidates in PATH order and selects the
first complete OTP installation. A compiler-free installed release is skipped.
The selected OTP must provide `bin/erl`, `bin/escript`, `bin/erlc` and a loadable
compiler. If PATH provides none, the helper also checks `/usr/lib/erlang` and
`/usr/local/lib/erlang`.

Rebar then runs through that installation's absolute `escript` path, with
`ESCRIPT_EMULATOR` and `ERLC_EMULATOR` explicitly set to its `bin/erl`. Its `bin`
directory is prepended to PATH for child build tools. This matters because the
Rebar executable's shebang, the escript emulator override and PATH can otherwise
select a different VM from a successful standalone `erl` compiler probe.

To pin the system installation on Arch, run from the repository root:

```sh
ERM_BUILD_OTP_ROOT=/usr/lib/erlang \
ERM_BUILD_REBAR3=/usr/bin/rebar3 \
DIAGNOSTIC=1 \
apps/erm/packaging/userspace/build.sh pkg --target arch
```

`ERM_BUILD_OTP_ROOT` is an absolute OTP installation directory, not its `erts-*`
directory. An invalid explicit selection fails; it never silently switches to
another version. `ERM_BUILD_REBAR3` identifies the actual Rebar escript. A shell
or version-manager wrapper around Rebar is rejected with a message explaining
how to select the escript directly. Without that override Rebar is resolved on
the original PATH, before the selected OTP is prepended.

Cleanup is limited to this helper process and its descendants. It removes
inherited `ROOTDIR`, `BINDIR`, `EMU`, `PROGNAME`, `ERL_ROOTDIR`, emulator overrides,
`ERL_FLAGS`, `ERL_AFLAGS`, `ERL_ZFLAGS`, `ERL_OTP<number>_FLAGS` and `ERL_LIBS`.
These can otherwise point a build at the packaged runtime or its code paths.
For deliberate build-specific tuning use `ERM_BUILD_ERL_FLAGS` and
`ERM_BUILD_ERL_LIBS`; for example `ERM_BUILD_ERL_FLAGS='+S 4:4 +A 4'`.
The wrapper preserves HOME, proxy variables, credentials, global Rebar
configuration, `ERL_COMPILER_OPTIONS`, and the remaining PATH entries, including
the location of FPM. It does not change the current shell or systemd manager.

The same helper can run ordinary repository commands without selecting the
standalone packaging configuration:

```sh
ERM_BUILD_OTP_ROOT=/usr/lib/erlang \
ERM_BUILD_REBAR3=/usr/bin/rebar3 \
apps/erm/packaging/userspace/rebar3.sh shell
```

Any application-specific environment required by the ordinary project shell
still needs to be supplied in the normal way.

The scoped config script verifies the compiler inside the actual Rebar VM,
before reading the parent configuration and loading plugins. It checks the
compiler application/version, loads the compiler module and compiles a small
module to an in-memory binary. The probe ignores `ERL_COMPILER_OPTIONS` so a
project parse transform does not run before its dependencies are available;
that variable remains unchanged for the real build. No probe BEAM is written
to the project or loaded as an application module.

A successful check prints the OTP version, compiler version and Erlang root.
A failed check reports `erm_build_toolchain_unavailable`, a specific reason,
and the compiler application/module paths. This separates a wrong runtime
selection from missing metadata, an unavailable module or an unusable compiler,
before errors cascade through plugin compilation and Rebar alias generation.
Both `compile:forms/1` and `compile:forms/2` remain available in OTP 29.

On Arch, `erlang-core` provides both `compiler.app` and `compile.beam`. A healthy
system probe followed by a Rebar error reporting `/opt/erm-user` identifies
runtime selection as the problem. Verify that the build launch message and
the same-VM compiler check both report the selected development installation
before investigating a later build error. The generated application resource
also declares the OTP compiler as a runtime dependency for source reload, so
the release must bundle that application.

## Existing user-runtime configuration and bridge

Damage runs separately. See [user-level verification and Damage access](../../doc/erm_work_node.md)
for a same-user configuration. `erm_user` is a separate per-user entry that
reuses ERM modules without starting Damage locally. The wrapper sets the scoped
build context; `erm.app.src.script` removes the system dependency only from that
standalone build's generated application resource. Ordinary builds preserve the
existing application contract. A post-release verifier inspects the actual boot
graph and rejects transitive system-service startup.

The verifier explicitly permits OTP `compiler` for ERM's local source reload.
An older verifier can reject an otherwise assembled release with
`error:{badmatch,[compiler]}`; update the verifier and rerun the release hook.
Unexpected services, including `damage` and `ecai`, remain rejected and are
reported as `{unexpected_started_applications, Apps}`. The user application and
the `bin/erm-user` launcher must still be present.

The ERM session host publishes credentials after desktop readiness and starts
its own session target and the user service. Existing desktop environments use
the installed XDG hook; minimal window managers should select the supplied ERM
session entry. A graphical user service starts after login, not before an X server
exists. The installer does not enable lingering or start GUI work as root.

User-specific systemd overrides and masks retain systemd's normal precedence.
A separately installed legacy `erm.service` is not silently removed; retire that
old unit if it would start a second ERM runtime.

Normal service control and logs use the user's manager:

```sh
systemctl --user start erm-user.service
systemctl --user status erm-user.service
journalctl --user -u erm-user.service -b
/opt/erm-user/bin/erm-user logs
```

`bin/erm-user` provides the foreground service, `shell [--reconnect]`, `logs`,
and the fixed `credentials` and `check` actions. The service boots the generated
`start.boot` using the bundled ERTS through OTP's foreground `run_erl`. Its
private PTY permits `to_erl` to attach to the same VM without distribution.
It clears inherited VM flags and does not assign a Damage cookie. Relx's
generated `bin/erm_user` extended script requires distribution options; the
service never uses that script. This separation also avoids writing generated
configs, cookie files or release logs into the root-owned release directory.
The launcher bootstraps OTP with a fresh private home beneath the user
service's runtime directory. At the earliest application entry the runtime
restores the actual desktop `HOME` before reading user configuration or starting
workers. It also restores the incoming PATH captured before erlexec prepended
the bundled ERTS directory, then removes its four bootstrap launcher variables
before launching terminal/tmux children. The native session host likewise
restores its captured desktop PATH before starting the window manager.
The running VM keeps its root and code path, and OTP's
captured home remains private. Optional GTK distribution can
therefore initialize its own cookie without ever consulting the user's shared
`.erlang.cookie`.

The runtime reads the desktop user's `$XDG_CONFIG_HOME/erm/user.config` (default
`~/.config/erm/user.config`) and its own token file. It never reads the system
Damage startup config or Damage service account's XDG directory. Service events
remain in the journal; Erlang output and the console transcript are in bounded,
private logs under `$XDG_STATE_HOME/erm/console` (default
`~/.local/state/erm/console`). `erm-user logs` prints the newest log's last 120
lines. Per-user XDG state keeps desktop writes outside `/opt/erm-user`.

The managed tmux workspace includes an `erm` window in outer session `term0`:
use `Ctrl-b w` to select it. For a manual terminal, use
`/opt/erm-user/bin/erm-user shell`. Only one attachment is permitted, so detach
the tmux console first with **Ctrl-D**. This leaves the service running.
`q().` and `init:stop().` stop the VM. The console pane follows service restarts;
an upgrade from the old noninteractive launcher needs one deliberate service
restart. See [console and media](../../doc/erm_shell_mpv.md) for diagnostics.

Damage communication uses the authenticated local bridge at
`/run/damage-erm/bridge.sock`. The default trusted service account is `damage`;
nonstandard installations must configure the correct service identity. Create
and authorize a separate per-user token before testing bridge calls:

```sh
/opt/erm-user/bin/erm-user credentials
```

This stores a private token in the user's config directory and prints only its
SHA-256 digest. Give the digest to the Damage administrator, who uses the shipped
`erm-bridge-grant` tool and bridge example config to authorize that principal.
Never copy the bearer token or either Erlang cookie to Damage. A running GUI alone grants no Damage
access. Bridge provisioning and allowed operations are described by the parent
ERM userspace integration documentation and the shipped bridge example config.

After the administrator grants this user's digest and enables the Damage
bridge, verify authorization from that desktop user's account:

```sh
/opt/erm-user/bin/erm-user check
```

This performs the fixed authenticated bridge status check in a fresh local VM
and exits with status 0 on success or 1 on failure. It does not open a remote
console, evaluate arbitrary code or disclose the token. The same socket-owner
and credential-file checks used by the running service apply.

GTK's existing local C-node uses Erlang distribution internally. The standalone
package enables GTK and graphical-session media startup. `local_distribution`
defaults to `auto`: native GTK starts a loopback-only node with a fresh private
cookie and a single allowed GTK peer; disabling native GTK keeps distribution
off. Both peer identities use `@127.0.0.1`, avoiding LAN hostname resolution.
Explicit user overrides remain authoritative. The cookie is never shared with
Damage, and shell attachment works without it. Legacy modules which directly call Damage or
ECAI APIs are not made remote automatically; expose each required capability
through the bridge before enabling such a component.

### Unlock the local DamageBDD node

After upgrading both DamageBDD and the ERM desktop, run `erm node-unlock` as
the desktop user. You can also open the widget with `erm_node_unlock:show().`
in the ERM console. The widget checks the wallet state before enabling the
password field. Enter the existing node password and press **Unlock** or Enter.
An uninitialized wallet needs the first-run password setup in DamageBDD.

Standalone ERM uses the bridge configured above. The node administrator must
explicitly grant `node_unlock` to the desktop principal. For a user who already
has the three default operations, set `desktop_principal` to its grant ID and
`token_digest` to the digest printed by `erm credentials`. Run this from the
installed Damage release directory.

```sh
sudo ./bin/erm-bridge-grant --id "$desktop_principal" \
    --sha256 "$token_digest" --gid "$(id -g damage)" \
    --ops ping,status,capabilities,node_unlock
```

The command replaces that principal's operation list. For a custom grant,
retain the user's existing operations and add `node_unlock`. Grant changes take
effect on the next request. Choose **Check status** to retry in the open widget.

The user service retains normal control-group termination. New managed tmux
servers and the user runtime's new MPV backend run in separate transient user
services and survive runtime restarts; graphical logout stops those owned
services. Existing external processes retain their ownership. MPV uses a private
per-user IPC path outside the service's removable runtime directory. See
[tmux-workspaces.md](../../doc/tmux-workspaces.md) and
[console and media](../../doc/erm_shell_mpv.md) for details.
