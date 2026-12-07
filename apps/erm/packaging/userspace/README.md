# Standalone ERM installation and startup

Use `apps/erm/packaging/userspace/build.sh release`, `tar`, or
`pkg --target arch|deb|rpm`. Desktop staging is automatic in all three paths;
`packaging/desktop/build.sh` delegates to the same entry. Native package builds
require FPM and a matching distro/architecture build environment.

The native package after-install hook runs `/opt/erm-user/bin/erm-setup post-install`.
For a tar release run `sudo ./share/erm-user/install.sh`. Both automatically
enable `erm-user.service` globally for graphical logins, install the validated
XDG autostart hook and the **ERM (herbstluftwm)** session entry, and offer the
next-boot login-manager switch. No user service enable command or linger setting
is needed. Active graphical user managers receive a gated start request; an
already-running ERM unit is left running. The desktop is not restarted.

Use `--login-manager keep` or `--login-manager enable` for explicit install policy;
without an interactive terminal the default is keep. Later commands:

```sh
/opt/erm-user/bin/erm-session start
sudo /opt/erm-user/bin/erm-setup login-manager status
sudo /opt/erm-user/bin/erm-setup login-manager enable
sudo /opt/erm-user/bin/erm-setup login-manager restore
```

The first command runs as the desktop user. The other commands inspect or change
system boot selection; enable and restore prompt unless `--yes` is supplied.
Restore the saved previous manager before removing an active ERM login package.

The complete setup, build-profile rationale, rollback and offline-image workflow
are documented in [erm_display_manager.md](../../doc/erm_display_manager.md).

## Existing user-runtime configuration and bridge

Damage remains the system service. `erm_user` is a separate per-user entry that
reuses ERM modules without starting Damage locally. The wrapper sets the scoped
build context; `erm.app.src.script` removes the system dependency only from that
standalone build's generated application resource. Ordinary builds preserve the
existing application contract. A post-release verifier inspects the actual boot
graph and rejects transitive system-service startup.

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
journalctl --user -u erm-user.service -f
```

`bin/erm-user` provides the foreground service and fixed `credentials` and
`check` actions. It directly
boots the generated `start.boot` using the bundled ERTS. It clears inherited
VM flags and does not assign a distributed node name or Damage cookie. Relx's
generated `bin/erm_user` extended script requires distribution options; the
service never uses that script. This separation also avoids writing generated
configs, cookie files or release logs into the root-owned release directory.
The launcher bootstraps OTP with a fresh private home beneath the user
service's runtime directory. At the earliest application entry the runtime
restores the actual desktop `HOME` before reading user configuration or starting
workers; OTP's captured home remains private. Optional GTK distribution can
therefore initialize its own cookie without ever consulting the user's shared
`.erlang.cookie`.

The runtime reads the desktop user's `$XDG_CONFIG_HOME/erm/user.config` (default
`~/.config/erm/user.config`) and its own token file. It never reads the system
Damage startup config or Damage service account's XDG directory. Journal logging
and per-user XDG state keep desktop writes outside `/opt/erm-user`.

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

GTK's existing local C-node uses Erlang distribution internally. GTK is disabled
by default in this userspace configuration. Enabling it requires the explicit
`local_distribution` option, which initializes a private local node; that cookie
must never be shared with Damage. Legacy modules which directly call Damage or
ECAI APIs are not made remote automatically; expose each required capability
through the bridge before enabling such a component.

The user service retains normal control-group termination. In an ERM-managed
login, new tmux servers run in separate transient user services and survive
runtime restarts; graphical logout stops those owned services. Existing servers
are adopted without changing ownership. See [tmux-workspaces.md](../../doc/tmux-workspaces.md) for details.
