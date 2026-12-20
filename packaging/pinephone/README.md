# DamageBDD, ECAI and ERM on PinePhone

Target the PinePhone A64 with a 64-bit Arch Linux ARM or Manjaro ARM userland and systemd. Both the cached Docker build and the publishing feature include ERM DM in `damage-pinephone-aarch64.tar`. Choose one graphical setup below. All packages include Erlang. System libraries still come from the phone.

| File | Install once for | Contents |
| --- | --- | --- |
| `damage-pinephone-node.pkg.tar.zst` | The device | Damage and ECAI in one headless VM, the service account definition, a phone profile and the owner setup tool |
| `erm-pinephone-dm.pkg.tar.zst` | The device | Touchscreen login via greetd, GTKGS desktop, battery panel, power controls and optional boot splash |
| `erm-phone-aarch64.run` | Optional, per login | ERM Home for an existing Wayland or X11 desktop without switching display managers |
| `pinephone.json`, `SHA256SUMS.pinephone` | Verification | Revision, release and component digests |

The system runs Damage and ECAI together as the dedicated `damage` account. ERM runs under each graphical login and talks to the node over a local socket.

| Service | Status command | Previous phone name |
| --- | --- | --- |
| System node | `systemctl status damage` | `damage-pinephone-node.service` |
| ERM DM session | `systemctl --user status erm-pinephone erm-pinephone-panel` | — |
| Private installer | `systemctl --user status erm` | `erm-phone.service` |

Both previous names are aliases. Use the short names for enablement. The desktop package's `erm-user.service` is separate from the phone session.

## Deploy over SSH

From the build host, deploy a trusted build to a PinePhone running Arch Linux ARM or Manjaro ARM. Save open work first. The default command reboots the phone. Keep an SSH or serial recovery login available and resolve any standalone Phosh, Plasma or auto-login service owning tty1 before switching.

```sh
packaging/pinephone/deploy.sh steven@pinephone
```

Use an SSH host alias for a custom port or identity. Without an argument, the destination is `$PHONE` or the SSH host `pinephone`. SSH and sudo can prompt in the terminal. No password is stored by the script.

The script chooses the most recently modified `damage-pinephone-aarch64.tar` from the cached `phone.*` and `release.*` runs under `_build/pinephone-local/`, the native `_build/pinephone/` directory or `_build/pkg/arch/damage/nft/`. It requires the adjacent `phone-tar.sha256` and stops on a failed check. Use `--archive` to pin a specific build. The script never rebuilds, publishes or mints.

```sh
packaging/pinephone/deploy.sh --dry-run
packaging/pinephone/deploy.sh --no-reboot steven@pinephone
packaging/pinephone/deploy.sh --archive /path/to/damage-pinephone-aarch64.tar steven@pinephone
```

`--dry-run` only verifies local files. A deployment copies the archive to a private temporary directory on the phone. It checks the archive and both package hashes, names, versions and AArch64 metadata on each host. Pacman installs both packages together with `--noconfirm`. The script enables `damage.service`, runs `erm-dm check` and `erm-dm enable --yes`, then requires positive confirmation from `sudo erm-dm status` before scheduling a reboot five seconds later. With `--no-reboot`, it makes the same installation and boot changes without scheduling a reboot.

On a fresh phone, follow **First owner** below to provision the wallet. Until then the node service waits for `owner.config`. Deployments never initialize or replace the wallet. If a check fails after installation, inspect `sudo erm-dm status` before rebooting. Installed packages may already have changed. Use `sudo erm-dm restore --yes` to restore the previous boot selection.

### Keep one Xorg server through login

On a PinePhone Pro with a working SSH recovery login, use this to install the full build, select the shared server and reboot. It preserves the current boot splash configuration.

```sh
packaging/pinephone/deploy.sh --shared-xorg steven@pinephone
```

First installs default to separate rootless X servers. Later deployments preserve the selected mode when no mode flag is supplied. Use `--no-reboot` to inspect the result first. The splash-only command cannot install the new display service.

**Trade-off.** In shared mode, `erm-phone-seat.service` runs the native Xorg server as root on tty1. This increases the privilege of the display server. The controller drops to the dedicated `erm-seat` account before accepting requests. Greetd uses its terminal-free mode and retains responsibility for PAM and the login lifetime. The two private PAM services include the existing greetd policy and pass the X11 seat and VT to logind. The package leaves the distribution's PAM files alone.

The controller checks the connecting process and its active local logind session. The greeter and the authenticated user receive different private Xauthority files. After the greeter exits, the controller revokes its X SECURITY authorization, disconnects clients using it and waits for the server before granting desktop access. The ERM logo stays on the X root window between the two window managers. GTKGS first paint removes the cover. Both window managers require trusted X11 access, so only use a trusted system greeter. A shared server does not isolate arbitrary hostile X clients. Logout ends the entire X server before the next greeter.

The shared path needs greetd 0.10.3 or newer with `vt = "none"`, the stock single greetd PAM policy, logind on seat0, `/usr/lib/Xorg` with SECURITY, and a kernel with SO_PEERPIDFD. Preflight checks the installed files, policy layout, version and kernel support. The display extension and active logind seat can only be checked during a real login. Failure to verify a session denies access. No user receives the server's startup cookie.

After login, check the journal from the build host.

```sh
ssh -xt steven@pinephone 'sudo journalctl -b -u erm-phone-seat -u greetd --no-pager'
```

Look for the same Xorg PID in the greeter, revocation and desktop entries. Try a rejected password, then a successful login. Check touch input, the desktop, idle blanking and wake. Log out and confirm a new PID for the next greeter. A display driver can still change the panel mode independently.

To recover the previous two-server ERM mode over SSH, save your work and run

```sh
ssh -xt steven@pinephone 'sudo erm-dm enable --separate-xorg --yes && sudo systemctl reboot'
```

### Power button and screen timeout

On the ERM desktop open **Power & screen** or hold the power button and tap **Power settings**. Changes take effect when you tap **Save settings**. Each login has its own `$XDG_CONFIG_HOME/erm/phone-power.json`, normally `~/.config/erm/phone-power.json`. The greeter uses the defaults independently. These controls run only in the managed ERM phone environment.

| Control | Default | Choices |
| --- | --- | --- |
| Short press while awake | Turn screen off | Screen off, power menu, do nothing |
| Long press while awake | Power menu | Screen off, power menu, do nothing |
| Hold duration | 0.8 seconds | 0.5, 0.8, 1.2 or 1.5 seconds |
| Idle screen timeout | 15 seconds | Never, 15 or 30 seconds, 1, 2, 5 or 10 minutes |

Press the power key to wake a blanked display. That entire press is consumed. Screen off leaves your session unlocked and running. A driver without hardware DPMS can still blank through the X screen saver. Use **Power menu** on the desktop if the physical buttons are unavailable. Logout and shutdown require a second tap to confirm. The greeter has no logout or per-user settings and avoids opening the menu during authentication.

Volume up and down adjust the signed-in user's default audio output in 5% steps through `wpctl` or, when absent, `pactl`. Install the matching audio client and run its audio service. Only ERM's greetd override requests the power-key inhibitor. No global logind configuration changes are required. After a manual upgrade, run `sudo erm-dm check && sudo erm-dm enable --yes` to refresh that override before rebooting. The SSH deploy script does this automatically.

### ERM boot screen

Save your work and keep a bootable recovery microSD available. If ERM DM, its artwork and Plymouth are already installed, run this from a trusted checkout on the build host. This also works with build 71's older extlinux-only helper.

```sh
packaging/pinephone/deploy.sh --splash-only steven@pinephone
```

This sends the current checkout's helper and verifies its SHA-256 before running a private, temporary copy with sudo. It checks that ERM is selected, configures the splash and schedules a reboot. It leaves the package manager, wallet and installed helper alone. Add `--no-reboot` to inspect the results first. Use `--dry-run` to check the local helper without connecting. These commands need no archive or Docker build.

To install both packages and set up the splash in one deployment, use a new build containing the updated helper.

```sh
packaging/pinephone/deploy.sh --boot-splash steven@pinephone
```

This optional switch installs Plymouth if missing, checks the layout and enables the splash before scheduling the reboot. Add `--no-reboot` to inspect the result first. An error stops the scheduled reboot. Normal deployments leave boot files alone, including an already enabled splash.

For manual setup with the updated package installed, run `sudo erm-phone-boot check` then `sudo erm-phone-boot enable`. Both layouts require a matching mkinitcpio default image preset and a literal HOOKS array. The helper checks a freshly staged default initramfs for the ERM theme before publishing it.

* **Manjaro PinePhone Pro** uses the existing mounted `/boot` with `Image`, `boot.txt`, `boot.scr` and `initramfs-linux.img`. The helper verifies the script checksum and exact match with its source, then uses `mkimage` to repack a staged script with the original ARM or ARM64 header. It replaces the stock Manjaro `bootsplash.bootfile` token with `splash plymouth.ignore-serial-consoles`. Serial diagnostics remain enabled. GPIO commands, partition IDs, kernel loading and fallback boot commands stay intact. The helper supplies `boot.bmp` if missing and writes the verified `boot.scr` last. It never flashes firmware or creates an extlinux directory.
* **Extlinux** uses one identifiable default Linux entry in `/boot/extlinux/extlinux.conf`. The helper installs the menu background and preserves the fallback entries. It refuses an ambiguous boot partition with both loaders.

Some Manjaro Pro installations still request `panel_simple` in `/etc/mkinitcpio.conf`. If that module is missing, the helper checks the preset kernel's `modules.builtin` for the HX8394 panel driver. Only then does it remove the obsolete entry from the literal `MODULES` list. For example, `MODULES=(rockchipdrm panel_simple pwm_bl)` becomes `MODULES=(rockchipdrm pwm_bl)`. The correction stays active for future kernel builds. Other missing modules still stop setup and prevent reboot.

The 720×1440 U-Boot background, Plymouth, greeter and desktop startup all use the same ERM artwork. The first greeter requests framebuffer preservation. In separate-server mode, greetd clears tty1 before starting each session. ERM sets a matching background and renders a lower-resolution version of the logo in text cells while Xorg starts. The bootloader, kernel or display driver can still briefly blank the physical panel when switching modes.

Each new X server displays the full-resolution logo over the starting windows. GTKGS signals the first painted frame of the ERM sign-in window, where the chooser fades in over 240 ms. A successful sign-in reveals the logo again. The fresh user session keeps it until the ERM Desktop launcher paints. The panel and node can finish independently. Cancelling or failing authentication keeps the sign-in controls visible. No screenshots, X cookies or saved frames pass between logins.

On the phone the X11 cover pauses automatic idle blanking while visible. It closes on first paint, on owner exit or after 45 seconds. If the X server lacks the Composite extension or another compositor already owns the display, startup continues without the cover. Signing in still works without Plymouth. The optional boot splash controls only the earlier boot stages.

In separate-server mode the phone's greetd service reserves tty1 and hides its text cursor until the service stops. Both ERM hosts keep tty1 as Xorg's controlling terminal and send startup output to the journal. Inspect it with `sudo journalctl -b -t erm-phone-greeter -t erm-phone-session`. Without the journal socket the host writes a private `$XDG_RUNTIME_DIR/erm-dm/<role>.<id>/host.log` for that launch. Serial and other login consoles retain their normal output.

For a phone with the splash already enabled, deploy the updated DM package with `packaging/pinephone/deploy.sh steven@pinephone` after rebuilding the bundle. This refreshes the greetd override for the next boot and leaves the boot partition alone. The splash-only command updates neither the desktop launcher nor the greetd override.

To undo the splash from the build host, run the following before removing Plymouth or ERM. This restores the previous boot settings and leaves the phone running.

```sh
packaging/pinephone/deploy.sh --restore-splash steven@pinephone
```

Restore returns the exact original `mkinitcpio.conf`. If it contains an unavailable `panel_simple`, the restore build uses a temporary corrected copy. After restore, review that entry before the next kernel upgrade or manual initramfs rebuild.

With the updated package, `sudo erm-phone-boot restore` also works directly on the phone. Build 71 needs the host command for PinePhone Pro. Restoration uses the current kernel preset and the saved boot files under `/var/lib/erm-phone-boot/active/original`. The separate `pre-enable-initramfs.img` is for offline recovery with the matching original kernel only. Conflicting local edits stop automatic restore. Changing the login manager separately uses `sudo erm-dm restore --yes`.

## Install on the phone manually

Use a trusted build or independently verified release CID. Verify the tar digest from the build log before extracting. The checksum file inside the archive detects damage in transit. It cannot authenticate the source on its own.

If the files came from IPFS, use the directory containing the phone files and skip extraction. The separate stock `damage.pkg.tar.zst` installs the regular system service. Choose the phone node package on this device. The two conflict. An existing server, user deployment or wallet needs a separate, backed-up migration. No keys or state are imported automatically.

```sh
mkdir -p pinephone
tar -xf damage-pinephone-aarch64.tar -C pinephone
cd pinephone
sha256sum -c SHA256SUMS.pinephone
```

### Check the build before installing

Check the `git_sha` field in `pinephone.json` against `git rev-parse HEAD` on the build host. Deploy the archive printed by the last successful `phone` run. The separate `smoke` command never writes a package. The package launcher calls `damage_phone_setup` through its own bundled ERTS. The user installer includes the GTKGS dashboard. No system Erlang, Python, browser or additional setup file is needed on the phone.

### Install the node and ERM DM

Keep a working SSH or serial recovery login. Check for a direct Phosh, Plasma or auto-login service that owns tty1 outside `display-manager.service`. Resolve any conflict first. The DM package conflicts with the desktop `erm-user` package. Its first install selects ERM for the next graphical boot and saves the previous display manager. Upgrades keep your existing selection.

```sh
sudo pacman -U ./damage-pinephone-node.pkg.tar.zst ./erm-pinephone-dm.pkg.tar.zst &&
    sudo erm-dm check &&
    sudo erm-dm status
```

If ERM is unselected and you want it at boot, run `sudo erm-dm enable --yes` after preflight succeeds. Confirm `sudo erm-dm status` shows ERM selected before rebooting. Restore the saved manager with `sudo erm-dm restore --yes`. These operations leave the live display running.

To keep the current graphical environment instead, install just `sudo pacman -U ./damage-pinephone-node.pkg.tar.zst` and follow the private installer instructions below.

### First owner

Run setup from the regular local login that should own the phone. The first user to complete `sudo damage-phone-setup` gets local control of the node wallet. Setup prompts twice for a new wallet password. It runs the bundled Damage wallet code as `damage`, checks that the encrypted keystore can be reopened and adds the generated public `ak_` address to `node_admins`. No external address, network connection or separate wallet initialization is required.

**Unlock node** in ERM opens the native GTKGS **DamageBDD dashboard** as **Administrator** when the unlocked wallet matches the configured administrator. No browser is required. Setup creates no website account or cookie. Web authentication and wallet-only login restrictions are unchanged.

The following commands are for a clean device. Install missing GTK4, X11/XCB, OpenSSL, ncurses, zstd and util-linux runtime dependencies through your distribution. The node package declares its core dependencies. For optional post-quantum operations the compatible liboqs shared library must also be installed.

```sh
sudo systemd-sysusers /usr/lib/sysusers.d/damage-pinephone.conf
/usr/bin/damage-phone-setup --version &&
    sudo /usr/bin/damage-phone-setup &&
    sudo -u damage /usr/bin/damage-phone-setup --check &&
    sudo systemctl enable --now damage.service
sudo journalctl -b -u damage.service -n 50 --no-pager
```

Wait for the journal to show `Damage and ECAI are ready.` On an ERM DM installation, reboot after checking the selection above. Sign in with your Linux account. The searchable ERM Desktop and panel start automatically. The panel shows battery percentage and charging state from `/sys/class/power_supply`, or `BAT —` if unavailable. Tap it for system activity.

Use the panel's **ERM Launcher** action to return to the desktop. **System apps** opens the separate desktop entry picker. Tap the window count for a list of open windows. The phone panel defaults to 96 screen pixels at its native scale. Window buttons are 88 pixels tall with 8 pixels between rows. An existing `ERM_PANEL_HEIGHT` override takes precedence.

The launcher opens in icon view with search at the bottom. Tap **List** or **Icons** to switch views. Tap **Top** or **Bottom** beside the search field to move it. The current query stays in place while you change views. Only the results scroll, including while the keyboard is open. Each user’s choices are saved to `$XDG_CONFIG_HOME/erm/launcher.json` (normally `~/.config/erm/launcher.json`). For example, `{"view":"list","search":"top"}` selects a list with search at the top on next launch.

The launcher combines ERM commands, local tools and installed applications. Access to **Unlock node** remains owner-only. Optional apps still depend on their runtime features. Listing an app leaves the phone’s media, voice and map settings unchanged.

Choose **Unlock node** and enter the wallet password. The temporary setup process exits before the long-running service starts, so the wallet starts locked. Skip `erm-phone init` in this flow. Before funding the wallet, back up `/etc/damage-pinephone/` and `/var/lib/damage-pinephone/`, including the encrypted `keys/damage.key`. Keep the password separately. The bridge never returns a recovery phrase.

Rerunning the no-argument command as the same owner validates the existing binding. It cannot change the administrator or replace a key. If interrupted, retry `sudo damage-phone-setup` from the same login. A protected pending record reserves that setup for the original name and UID. If it already wrote a wallet, the original password is required to finish. An existing wallet without a pending record requires restoration of the original owner file. Never delete the keystore to retry. Provisioning cannot overwrite an existing owner.

For a separate admin address on a **fresh** phone, replace the no-argument setup command above with `sudo damage-phone-setup "$ADMIN_AK" USERNAME`. Verify the address and user before continuing. This option keeps the existing administrator address independent of the node wallet. In this flow only, run `~/.local/bin/erm-phone init` once after installing ERM if there is no wallet yet. Stop the service before renaming or deleting an owner and avoid reusing their UID and name.

If `/etc/damage-pinephone/owner.config` is absent, systemd skips startup. Start the unit after setup. A malformed binding still fails the pre-start check. If the phone already had an owner, restore the original protected file from backup and verify it with `sudo -u damage damage-phone-setup --check`. Never create an empty owner file or initialize another wallet to recover an existing installation.

### Private installer only

Skip this section with ERM DM. On an existing desktop, run these commands as each graphical user. The icon opens the GTKGS home window. The user service follows the graphical login on desktops that activate `graphical-session.target`.

```sh
bash ./erm-phone-aarch64.run
~/.local/bin/erm-phone open home
```

### Every other login

Each person opens **DamageBDD dashboard** and signs in with their own Damage email and password. This requires an unlocked node and a working account provider. It opens a **User** view even if the owner has already unlocked the wallet. The user package has no Damage or ECAI server applications. The wallet action is hidden for other logins. The service independently checks the connected peer UID and the saved local account name. The first web signup or ERM launch cannot claim ownership.

### Native dashboard

- Open the dashboard or ECAI Chat from the desktop. For CLI examples, use `/opt/erm-user/erm-phone` with ERM DM wherever the private installer uses `~/.local/bin/erm-phone`. Chat keeps its own authentication and metering.
- On a phone with automatic owner setup, choose **Unlock node** and enter the wallet password. A different, explicitly configured administrator address permits wallet unlock only. No one gains admin rights by opening a window or checking wallet status.
- This read-only screen shows the signed-in address. Tap **Refresh balances** to retrieve DAMAGE, AE and sats. Stale or missing balances show **Unavailable**. Administrators also see local Damage and ECAI status, VM uptime, memory and process count. This screen cannot send funds or change node settings.
- **Sign out**, closing the dashboard, ending ERM or losing the connection ends the session. Sessions expire after 15 minutes, including while in use. Sign-out leaves the shared node unlocked. The owner can use **Unlock node** again and re-enter the wallet password to sign back in.
- Upgrade the node and your selected ERM package together. Preserve the wallet and owner configuration. An existing phone does not need to repeat first-owner setup.

## Operation

- The private service state is in `/var/lib/damage-pinephone`. The package preserves `/etc/damage-pinephone/sys.config` on upgrade. Setup separately creates `/etc/damage-pinephone/owner.config` as root with group damage and mode 0640. Do not add normal logins to the damage group.
- The bridge uses `/run/damage-erm/bridge.sock`. Local accounts can query their role and submit normal credentials. Wallet status, initialization and unlock require the owner. The client verifies the service UID before sending a password. The authenticated connection accepts only a refresh for its own account. It carries no web token, private key or shared Erlang cookie.
- Local HTTP services remain on `127.0.0.1:4888` and `127.0.0.1:9003`. Loopback is accessible to all local accounts. Keep application authentication enabled. The phone blocks both HTTP wallet password routes.
- The ERM VM uses a per-login distribution cookie and local GTK peer. Its HTTP listener, automatic terminals, file indexing, speech and media workers are disabled. ERM DM uses a dedicated panel renderer and the native ERM launcher under the authenticated user. It uses X11, GTK scale 2 and a maximized layout. The private installer uses the existing compositor and keeps the compact Home screen.
- The phone node disables automatic contract and schedule bootstrap, CLN, relay listeners, the trading supervisor, SMTP listener, SSH listeners, managed Kubo, browser provisioning, cloud setup, bulk indexing, code learning and demos. The service uses two normal schedulers. ECAI keeps local search, conversation history and the chat pool. Settings for supported integrations are in the profile. Some omitted workers require a different release.
- Chat retains account authentication and metering. Configure the account provider or provision a model, funded account and required chain/contract services for node inference. Local Ollama defaults to `127.0.0.1:11434` and `qwen3:0.6b`. No weights, blockchain, IPFS daemon or credentials are bundled.

```sh
systemctl status damage.service
sudo journalctl -u damage.service -n 80 --no-pager
systemctl --user status erm-pinephone.service erm-pinephone-panel.service
journalctl --user -b -u erm-pinephone -u erm-pinephone-home -u erm-pinephone-panel
/opt/erm-user/erm-phone doctor
```

### Optional autostart with the private installer

To show ERM Home after login, run the following as the phone user. This writes an XDG autostart entry on desktops that support it. The entry survives upgrades. The key stays locked until the owner enters its password.

```sh
~/.local/bin/erm-phone autostart enable
~/.local/bin/erm-phone autostart status
```

Use `~/.local/bin/erm-phone autostart disable` to remove only this managed entry. On a compositor without XDG autostart, use its session startup setting to run `~/.local/bin/erm-phone open home`.

### Upgrade from the longer phone unit names

Keep the existing owner file, wallet and configuration. Back them up before the upgrade. Stop ERM under each installed login with `~/.local/bin/erm-phone stop`. Check for a custom `damage.service` and any drop-ins with `systemctl cat damage.service` before switching. If another deployment already owns this name, resolve the conflict before installing.

For a previously enabled phone node with the old **primary** name, migrate the boot link once. If the long name is already an alias of `damage.service`, skip the disable step. If the existing package never completed first setup, use the first-owner steps after upgrading.

```sh
sudo systemctl disable --now damage-pinephone-node.service &&
    sudo pacman -U ./damage-pinephone-node.pkg.tar.zst &&
    sudo systemctl daemon-reload
systemctl cat damage.service
```

Check that the installed unit uses `/opt/damage-pinephone/run-node` and review any `.pacnew` files before starting it. If the node was intentionally disabled, leave it disabled.

```sh
sudo -u damage damage-phone-setup --check &&
    sudo systemctl enable --now damage.service
```

With ERM DM, upgrade the DM package with the node and check the boot selection above. For the private installer only, run `bash ./erm-phone-aarch64.run` as each graphical user, then `~/.local/bin/erm-phone open home`. The installer migrates the managed unit under `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/` and keeps the previous release under `~/.local/opt/erm-phone/previous`. It refuses to overwrite an unrelated unit or mask. Use **Unlock node** for an existing wallet.

## Build from a complete DamageBDD checkout

Use a native AArch64 build host or the existing linux/arm64 Docker builder. Build as a regular user with a local passwd entry. The host needs a full OTP 28+ toolchain with compiler, NIF headers and erl_interface, rebar3, git, makepkg, base-devel, util-linux, zstd, GTK4, Cairo with Xlib, libXau, libXext, libsystemd, X11/XCB including Composite, DPMS and screensaver, GMP, OpenSSL, libsodium and liboqs. The original publishing feature also checks Shumate. Set `ERM_BUILD_OTP_ROOT` and `ERM_BUILD_REBAR3` if the tools are installed in custom locations.

From the repository root, run the source and installer tests first. The final command is the local build only. It does not upload or mint anything.

```sh
bash packaging/pinephone/test.sh .
bash packaging/pinephone/build.sh check-source
bash packaging/pinephone/build.sh check
PHONE_RELEASE=0.1.0 bash packaging/pinephone/build.sh build
```

Use the actual release version in place of the example. The builder clones committed HEAD, applies the two phone overlays inside that clone, checks the lockfile and builds `damage_phone_node` and `erm_phone`. It verifies ARM64 ELF files and both boot graphs, tests the owner bridge with disposable wallet fixtures, and boots both real releases headlessly with isolated state and temporary ports. A failure stops assembly. Transfer `_build/pinephone/damage-pinephone-aarch64.tar` to the phone. Move previous output aside before a repeat build or select an empty `PHONE_OUT` for the separate files.

The supplied `features/devops/docker_build_manjaro_arm_aarch64.feature` checks out `develop`. Make the changes available on that ref before running it. That scenario publishes and mints using the existing release flow. The standard manifest still references the regular system package. The same IPFS directory contains the transfer tar, `phone-tar.sha256`, node, DM, private installer, guide, checksums and `pinephone.json`. The local build produces the archive without publishing it.

### Check a committed change with the cached ARM image

Run from the repository root on the Linux Docker host. The builder uses the image ID already stored locally and host networking. A cross-architecture host needs ARM64 emulation. Dependency downloads can still need network access. The default image is `damagebdd/manjaro-arm-builder:aarch64-v5`. Private `--local-head` checks, phone builds and smoke tests can reuse an already cached v4 toolchain if v5 is absent. The old image still has its own Python tool probe. The phone runtime and new build scripts do not execute Python. Publication uses only the pinned v5 image.

```sh
bash packaging/pinephone/test-cached.sh check --local-head
bash packaging/pinephone/test-cached.sh phone --local-head
```

Both commands use committed HEAD only. The check runs isolated GTKGS tests before the ARM toolchain checks. The phone build repeats the checks and returns a verified transfer archive and log under `_build/pinephone-local/`. Omit `--local-head` to fetch `develop`. The optional `release` mode runs the pinned v5 feature's build block against remote `develop`. None of these modes publishes or mints.

### Retry a failed smoke test

The first `phone` run fills a named Docker volume. It saves Rebar downloads, compiled dependencies and plugins, then saves the verified `damage_phone_node` and `erm_phone` releases together **before** any bridge or boot smoke test. Each attempt uses a fresh checkout and fresh runtime state. A previous run made without this cache cannot seed it.

If the commit and version are unchanged, repeat the same command. A release hit skips both release builds, rechecks the staged files and runs the smoke tests again. Packaging still requires every check to pass.

```sh
bash packaging/pinephone/test-cached.sh phone --local-head
```

After committing a launcher or runtime config fix, use the same image and `PHONE_RELEASE` value for a fast retry.

```sh
bash packaging/pinephone/test-cached.sh smoke --local-head
```

`smoke` prints the compiled and launcher commits. It uses the current scripts and configs, runs the preflight and boot tests, and exits without packaging. It fails if the pair is absent, damaged or incompatible. Run `phone --local-head` again for a package stamped with the new commit. That rebuilds the releases using matching compiled dependencies. Changes to the lockfile or Rebar configuration invalidate those dependencies.

The runner prints the volume name. The local-only `phone --local-head` and `smoke --local-head` modes use a private volume for this checkout and image. Their shallow, tagless checkout can produce a different application version from the same Git commit with full history. Use the release rehearsal below to prepare the publishing cache.

Set `PHONE_CACHE=0` to bypass the volume for one run.

```sh
PHONE_CACHE=0 bash packaging/pinephone/test-cached.sh phone --local-head
```

### Reuse a local rehearsal in the DamageBDD feature

The v5 Dockerfile drops the explicit Python package and tool check. Add this exact file to IPFS from the publishing environment and verify the content ID before running the feature. Only the Dockerfile needs publishing here. The phone build never adds its own files to IPFS.

```sh
cid=$(ipfs add -Q --cid-version=0 --raw-leaves=false packaging/arch/Dockerfile.manjaro-arm-aarch64) &&
    test "$cid" = QmWSJ2Msh2GyNz8Yrh22fKTJHv4cHurzGL5zNRT7WJQowa &&
    printf 'Pinned ARM builder %s\n' "$cid"
```

Install the updated `steps_docker` module on the DamageBDD runner and put these changes on `origin/develop`. Run the following on the same Docker daemon as the feature. Use the v5 image on that daemon.

```sh
bash packaging/pinephone/test-cached.sh release --local-head
```

This runs just the reviewed build block of `features/devops/docker_build_manjaro_arm_aarch64.feature`. It fetches `develop` and requires the remote commit to equal local HEAD. It stops before IPFS upload and minting. Omit `--local-head` to rehearse the current remote tip from another checkout.

For a faster phone-only check on `develop`, run `bash packaging/pinephone/test-cached.sh phone` without a version override. It uses the Git version of the pinned builder. The first full rehearsal or feature run will still need to build the separate system package. Use `bash packaging/pinephone/test-cached.sh smoke` to retry the shared phone pair.

The feature's admin-only `with PinePhone build cache` step requires the pinned Dockerfile CID and v5 image tag. It checks the ARM64 image and runs by immutable ID. The rehearsal and feature both mount `damage-pinephone-develop-<image ID hex>`. A different daemon or image gets a cold cache. A runner already using the volume holds a nonblocking lock. Use a trusted Docker host since the cache contains executable code.

Look for `PinePhone cache hit: system` and `PinePhone cache hit: releases` on the next matching build. A hit skips the system compile, package generation and both phone release builds. The feature checks the embedded commit and lockfile, systemd unit, install hook and ARM64 VM, then verifies and boots both phone releases before repackaging the phone files. The publishing steps still run in the actual feature.

The volume retains Rebar downloads, separate compiled dependency trees for the two build profiles, one verified system package and one phone pair. A new commit or changed Git version invalidates finished artifacts. Cache corruption triggers a rebuild. To reclaim space, run `docker volume rm` with the exact printed name after all containers using it have been removed.

### Test the cache and deployment scripts

Run the cache tests on a Linux development host as a regular user. They simulate the ARM toolchain and Docker CLI and require neither an ARM device nor a Docker daemon.

```sh
bash packaging/pinephone/test-cache.sh
bash packaging/pinephone/test-cached-runner.sh
bash packaging/pinephone/test-deploy.sh
bash packaging/pinephone/test-desktop.sh
bash apps/erm/test/launcher_catalog/run.sh  # Add --with-gtk for the native Xvfb button test.
escript apps/erm/test/panel_otp/run.escript
escript apps/erm/test/menu_isolated/run.escript
bash apps/erm/test/phone_power/run.sh
bash apps/erm/test/phone_power_ui/run.sh
# Install mkimage on the build host to include the real PinePhone Pro script tests.
bash apps/erm/test/phone_boot_splash/run.sh
bash apps/erm/test/phone_dm_boot/run.sh
# Requires xvfb-run, xauth, OTP headers, GTK4, Cairo, X11/XCB, XCB Composite and XCB screensaver.
bash apps/erm/test/phone_splash/run.sh
# Shared mode also uses libsystemd, libXau and libXext. The negative
# reconnection check intentionally produces an X11 invalid-key message.
bash apps/erm/test/phone_seat/run.sh
# Requires xvfb-run, libXtst, X11 and XCB DPMS and screen saver headers.
bash apps/erm/test/phone_keys/run.sh --with-dpms
```

### Device acceptance

Cold boot from the phone, verify the splash and sign in. Check `systemctl is-active erm-phone-key-inhibit.service` and `systemd-inhibit --list` for the ERM power-key handler. Wait 15 seconds with the screen untouched, then wake it with one press. Tap to blank, wake, hold for the menu, release and cancel. Check volume in both directions. Save a different timeout, sign out and check both the independent login default and persistence at the next sign-in. A physical panel and bootloader are required to check backlight and display handoff.

For ERM DM, check touchscreen authentication, the searchable desktop and
the panel after login. Plug and unplug the charger and check the displayed
percentage and state against the battery under `/sys/class/power_supply/`.
Log out, log in again and confirm there is a single panel.

1. Confirm only the system service owns the two loopback listeners. Run `ss -ltnp` with suitable permissions. Check the device journal for startup errors.
2. As the owner, use the masked GTKGS unlock dialog. Confirm that **Administrator** opens without a browser and the address matches the generated one. Sign out and reopen the dashboard. Check that a wrong password fails while the node remains unlocked. Unlock again and verify that stopping Damage clears the screen. With a different explicit administrator, verify that unlock alone never opens an admin session.
3. Under another login, confirm that **Unlock node** is absent and that the dashboard requests credentials. Sign in as a user and verify the address and absence of node statistics. Check that `~/.local/bin/erm-phone init` fails before prompting and both HTTP wallet routes return 403. Stopping that session must leave the node and first session running.
4. Check home, chat history, sign-in, soft keyboard, scrolling and rotation on the actual screen. Leave the dashboard open for 15 minutes and confirm that the sign-in form replaces the account details. Test inference only after configuring its provider and payment requirements.
