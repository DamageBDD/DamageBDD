# One DamageBDD distribution for Linux

Use `packaging/unified/build.sh` as the build entry point for desktops, servers,
tablets and phones. Device selection happens on the installed machine. One
Rebar prod compilation produces two isolated OTP boots in a single package.

| Scope | Owner | What starts |
| --- | --- | --- |
| Machine | `damage:damage` | One `damage.service` with Damage and ECAI in the same VM, even with nobody logged in |
| Graphical user | Signed-in UID | One `erm-user.service` per UID, with ECAI Desktop and client libraries |
| Headless or SSH-only | System service only | No desktop autostart |

The desktop package excludes the Damage, ECAI and Nosternity server applications.
The system release retains ERM library code for steps. It does not start the ERM
desktop. User logouts and ERM restarts leave running verification jobs alone.
The old individual build commands remain available during migration.

## ECAI Desktop and Robotics Lab

The unified package installs **ECAI Robotics Lab** in the signed-in desktop
session. Open **ECAI → ECAI Robotics Lab** or search for **Apitor**. The shared
staging step builds a native Bluetooth helper for the desktop architecture,
checks the desktop boot modules, installs one application entry and supplies
the administrator approval policy. The system service does not own the helper.
Neither build nor login initiates discovery or authorizes movement.

The build host needs GLib and GIO development headers. The native package
declares BlueZ, polkit and a graphical agent. There is no second Robotics
package or Junior setup script. Keep the existing login manager when upgrading.
The user service and CLI keep their ERM identifiers. Preserve the notebook in
`~/.local/share/ecai/robotics-notebook` and restart the user's session after an
upgrade. See the [lab guide](../../apps/erm/doc/ecai_robotics_lab.md) for
model detection, the adult prompt and a lights-only bench test. Hardware
compatibility must be checked on the actual kit.

## Build and combine

Use a complete Git checkout including symlinks, the lock file, sample config,
release overlays and native sources. Use the project's development OTP, EUnit,
Rebar3, Git, Bash, Python 3, make, C/C++ toolchain and pkg-config. Install the
normal Damage, ECAI and ERM development headers including OpenSSL, GMP,
libsodium, GTK4, libshumate, X11, XCB screensaver and DPMS, SQLite and zstd.
Build as a regular user with makepkg on Arch/Manjaro or dpkg-deb on Debian
family systems. The distribution includes the desktop libraries on servers too.

```sh
packaging/unified/test/run.sh
packaging/unified/build.sh
```

The output is `_build/unified/damagebdd.tar`. A native run includes its own
CPU and package format. ERTS, NIFs and GTK helpers require native machine code.
For a multi-architecture archive, commit the changes, use the same clean revision
and OTP version on each target-compatible Linux worker and run the same command.
Use separate full worktrees for each native build. Select a glibc and library
baseline compatible with your destination systems. Avoid CPU-specific compiler
flags. Use `DAMAGE_PACKAGE_FORMAT=arch` or `deb` to override the native packager.
Optional native voice requires its SDK and `ERM_NATIVE_VOICE=1`. The default
omits that worker and prebuilt Piper binaries.

Copy each worker's printed package directory, including REVISION and SHA256SUMS,
under the coordinator's matching commit directory. For example, combine one
Arch workstation package and one Arch ARM package without recompiling.

```sh
dir="_build/unified/$(git rev-parse HEAD)"
packaging/unified/bundle.sh "$dir/x86_64-arch" "$dir/aarch64-arch"
```

You can also pass another worker's package directory to `build.sh` during the
local build. Include `x86_64-deb` and/or `aarch64-deb` the same way. Each
combination may occur once. The bundler checks recorded commits and checksums.
A dirty checkout or shallow Git history makes release identity or versioning
unreliable. Build formal releases from clean, full clones.

## Install

### Migrate an existing Arch or Manjaro erm-user installation

Use the updated bundle installer below. It invokes the migration check while
the old package and its templates are still installed. For an existing native
package you can run the helper directly from the repository without rebuilding.

```sh
pkg="$HOME/damagebdd-unified-$(uname -m).pkg.tar.zst"
helper=packaging/unified/damagebdd-arch-migrate.py
python3 -I "$helper" --check "$pkg" &&
    sudo /usr/bin/python3 -I "$helper" --install "$pkg"
```

Use the path to your trusted local package. Pacman still prompts to replace
`erm-user`. Leave that package installed until this transaction. Its setup hook
may have created up to 12 links and ten copies outside pacman's file list.
The Robotics launcher and approval policy are checked separately when present. Only unowned
paths included in the new package and verified against the installed ERM
templates or exact link targets get individual overwrite exceptions. The
helper never moves or deletes files, authorizes no overwrite under `/etc`,
and rechecks before the install. If it stops, inspect the named paths with
`pacman -Qo`, `readlink` or `diff` and preserve any local changes.

After a successful transaction, run `systemctl --user daemon-reload` and
`systemctl --user restart erm-user.service` from your graphical account when
ready to restart ERM. Verify with `damagebdd-status` and
`pacman -Qo /usr/bin/erm /usr/lib/systemd/user/erm-user.service`.

### Install from the distribution archive

Verify the printed SHA-256 of the outer archive through a trusted channel before
extracting it. The included checksums detect corruption. They do not authenticate
the publisher. Extract into a new directory and run the selector as a normal user.

```sh
archive="$PWD/_build/unified/damagebdd.tar"
dest=$(mktemp -d)
tar -C "$dest" -xf "$archive"
"$dest/damagebdd/install.sh" --check
```

The check selects the matching x86_64 or aarch64 package on Linux with systemd.
It does not test dependency resolution or start services. Use a test host first.
The package conflicts with `damage`, `erm-user`, `damage-pinephone-node` and
`erm-pinephone-dm` because they own overlapping files. Before migrating a live
host, back up the node state, configuration and login setup. Review the package
manager's proposed removals. Keep a working standard graphical login on phones.
The unified package keeps the current login manager and does not migrate custom
PinePhone boot, seat, lock screen or splash services.

```sh
sudo "$dest/damagebdd/install.sh" --install
```

A fresh install enables the system service and starts it on a running systemd
host. Existing operator configuration and credentials are preserved. Plan a
maintenance window for upgrades and restart the node after active work finishes
with `sudo systemctl restart damage.service`. Log in again for an updated ERM
session. For an existing local desktop use `systemctl --user daemon-reload`
followed by `erm start` as that user. No login manager change is needed.

## Runtime behaviour

* The node uses a root-owned release under `/opt/damage`, a private HOME and
  working directory at `/var/lib/damage`, and `/var/log/damage`. It reads
  the bundled sys.config followed by `/etc/damage/damage.config`. The fresh
  HTTP configuration requests 127.0.0.1 on port 4888. Existing site settings
  win. Erlang distribution binds to loopback and the node uses its own cookie.
* The scheduler cap is one on a single CPU or at most 2 GiB of RAM, two up to
  4 GiB, and OTP's default otherwise. The probe includes visible cgroup v2
  memory limits. It does not reduce requested BDD concurrency or skip steps.
* ERM uses `/opt/erm-user`, a 0700 runtime directory under `$XDG_RUNTIME_DIR`,
  a 0600 `erm-user/cli.sock`, a private console and its own cookie home.
  User settings live in `~/.config/erm/user.config`. One UID shares one user
  manager across its local sessions. The existing login check requires logind,
  a local X11 or Xwayland display, private Xauthority and a working xdpyinfo.
  ECAI Desktop also needs its window manager and graphical session tools.
* The device tree selects PinePhone or PinePhone Pro. Otherwise a touchscreen
  on the active udev seat selects touch controls. Touchpads keep the desktop
  layout. Phones default to larger controls, GTK scaling, a virtual keyboard
  and no automatic tmux or Workbench verification worker. Explicit user
  settings take precedence. No device choice grants service access.
* The tray opens the dashboard. Legacy automatic Damage tmux panes stay idle
  even during a node outage. Ordinary development shells remain available.
  `erm shell` attaches to the current user's ERM VM.

For a dock or an unusual screen, set a session override with `desktop`, `touch`,
`pinephone` or `auto`. To return to automatic selection use
`systemctl --user unset-environment ERM_DEVICE_PROFILE` and restart the user unit.

```sh
systemctl --user set-environment ERM_DEVICE_PROFILE=touch
systemctl --user restart erm-user.service
```

## Verify on a test machine

1. Boot without a local desktop. Run `damagebdd-status --node-only` and
   `systemctl status damage.service`. Confirm both applications reach readiness
   in the node logs and exercise a known local feature.
2. Log in as two different local users. In each graphical session run
   `damagebdd-status` and `systemctl --user status erm-user.service`.
   Expect the same system PID and distinct user UIDs, PIDs and sockets.
   The status script checks process identity and socket permissions. It needs
   visible process metadata in /proc and does not send requests to the API.
3. Restart ERM as one user. Confirm the other user and the system PID stay up.
   Log both users out and confirm the node remains active.
4. On an idle test host stop the system service and reopen ERM. Confirm there
   is no user-owned Damage or ECAI service. Start the system service again.

Local bridge access is opt-in. Use `erm credentials` as the desktop user.
An administrator can review `/opt/damage/config/erm_bridge.example.config`,
merge the bridge settings into the existing Damage configuration and explicitly
authorize the required operations using `/opt/damage/bin/erm-bridge-grant`.
See the [bridge instructions](../../apps/erm/packaging/userspace/README.md).
Keep credentials separate and leave wallet and node administration disabled
unless explicitly required. Installation grants no desktop user node access.

The offline tests use small OTP applications, real relx boots, simulated logins
and service manager responses, plus a Debian packaging fixture when available.
Run the four live checks on each target family before switching production.
