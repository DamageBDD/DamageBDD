# ERM login on PinePhone A64

Install this optional Arch Linux ARM or Manjaro ARM package to select the
ERM touchscreen login on tty1 for the next boot. The package uses greetd
with PAM, herbstluftwm and separate rootless X servers by default. The DM does not run Damage or
unlock its wallet. A successful system login starts ERM Desktop and the
battery panel under the authenticated UID. Damage access still requires
the normal ERM unlock or sign-in.

## Offline verification

From the repository root, run `bash apps/erm/test/phone.sh` as an ordinary
user on Linux. This runs the package fixtures, power manager and UI, X11
keys, splash, seat, login and boot tests. Install OTP with headers, a C
toolchain, pkg-config, the GTK4, Cairo and X11 development dependencies,
Xvfb with xvfb-run and xauth, GNU tar, zstd and mkimage. Exit 77 indicates
a missing prerequisite. No device connection is required.

## Cellular calls

Open **Phone** from the PinePhone desktop or launcher. The package includes
ModemManager as a dependency. The session needs the system ModemManager
service, an enabled voice-capable modem, an unlocked registered SIM and
permission to manage voice calls. ERM uses the signed-in user's permissions.
It leaves SIM unlocking, network configuration and call audio routing to
the system. Verify the handset microphone and earpiece on your image.

Use the keypad for up to 15 digits with an optional leading plus. Tap **Call**
to place a real cellular call. The number is passed as an argument to mmcli
and may briefly be visible in process listings. No call history is saved by
the dialer. It monitors one call at a time while open. Closing the window
stops monitoring and leaves calls connected. Reopen Phone to end a call.
There is no background ringing or emergency calling guarantee.

For a device check, use a consenting test recipient. Verify outgoing ringing,
two-way audio, hangup and return to the keypad. With Phone open, try an
incoming call, decline it, then answer a second call and have the caller
hang up. Check that removing the modem disables calling.

## ARM64 builds

The Docker feature and `bash packaging/pinephone/test-cached.sh phone --local-head`
both include `erm-pinephone-dm.pkg.tar.zst` in `damage-pinephone-aarch64.tar`.
Verify the archive against a trusted digest before extracting it and check
`sha256sum -c SHA256SUMS.pinephone` inside the extracted directory.
The package includes the ERM runtime for all users. Skip the per-user installer.
The desktop `erm-user` system package owns the same paths and conflicts with it.

To rebuild only the login package from a trusted archive, set `archive`
to its path and `archive_sha` to its independently trusted SHA-256 digest.
The archive revision must be available locally. Docker needs a cached
Linux ARM64 builder and either a native host or working ARM64 emulation.
Set `IMAGE` to override the cached builder. The container runs offline.

```sh
kit=apps/erm/packaging/desktop/pinephone
out=$(bash "$kit/repackage.sh" "$archive" "$archive_sha") || exit 1
(cd "$out" && sha256sum -c SHA256SUMS.pinephone) || exit 1
cat "$out/build-commits.txt" "$out/SHA256SUMS.dm"
```

This uses the archive revision's sources and this checkout's phone build
script. Use a fresh full build to include changes to the application or UI.
The output directory contains a new manifest for the rebuilt files.
Keep the DM digest from the trusted build host for the device check.

## Device deployment

Keep a working SSH or serial recovery login. Check for a direct Phosh,
Plasma or auto-login service outside `display-manager.service` that owns
tty1. Resolve that conflict before installing. The package only manages
systemd's display-manager selection. Install exactly the new artifact on
the phone. Copy the verified package and the trusted `device.sh` from this
directory to a private directory on the phone. Set `dm_sha` on the phone
to the digest recorded on the build host. For a full build use the package
digest from the authenticated archive manifest.

```sh
bash device.sh verify ./erm-pinephone-dm.pkg.tar.zst "$dm_sha" &&
sudo bash device.sh install ./erm-pinephone-dm.pkg.tar.zst "$dm_sha"
```

Verification checks the digest, Arch metadata, required files and ARM64
headers of the runtime, renderer, key helper and authentication helper.
Install repeats verification on a private copy, checks the PinePhone device
tree, prompts through pacman and runs the installed preflight and status.
It leaves reboot to the operator. If an upgrade retained another manager,
select ERM explicitly with `sudo erm-dm enable` only if desired.

For manual installation without the helper, after verifying the package,
run the following commands on the phone.

```sh
sudo pacman -U ./erm-pinephone-dm.pkg.tar.zst
sudo erm-dm check
sudo erm-dm enable --yes
sudo erm-dm status
```

The first installation checks the release as `erm-greeter`, saves the old
manager, drop-in and boot target, selects greetd with the ERM configuration
and sets `graphical.target`. It leaves the live display running. If preflight
fails, fix the reported dependency or configuration, then run
`sudo erm-dm enable`. Upgrades respect any subsequent manager change.
Only reboot after status confirms ERM is selected and preflight passes.

## Optional shared Xorg on tty1

On a PinePhone with stock greetd PAM policy, enable one Xorg server per
sign-in and desktop pair for the next boot. Have an SSH login available.

```sh
sudo erm-dm check --shared-xorg &&
sudo erm-dm enable --shared-xorg --yes &&
sudo erm-dm status
```

This moves Xorg into a system service running as root. The controller
drops to `erm-seat` before handling peers. The ERM greeter and desktop
still run under their own UIDs. Greetd and PAM handle authentication.
Use `sudo erm-dm enable --separate-xorg --yes` before reboot to switch back.
See the [deployment guide](../../../../../packaging/pinephone/README.md)
for prerequisites, session checks and the X11 trust boundary.

## Controls and boot artwork

The enable command refreshes greetd's power-key inhibitor on upgrades.
The greeter and session each grab the X11 power and volume key symbols
on their own display. Tap power for screen off or wake. Hold for 800 ms
to open the menu. Screen off does not lock or suspend the device.
Use **Power & screen** on the desktop to change both actions, hold time
or the 15-second screen timeout. Logout and shutdown require confirmation.

The optional ERM splash supports extlinux and the stock Manjaro PinePhone
Pro `boot.txt` and `boot.scr` pair. The latter requires `mkimage` and
a separately mounted boot partition. With mkinitcpio and Plymouth
installed, run `sudo erm-phone-boot check` and then
`sudo erm-phone-boot enable`. The first login fades from the boot artwork.
With separate servers ERM also draws the logo in text cells on tty1.
In both modes it draws the full artwork on X11
until GTKGS paints the sign-in window. After successful authentication the
logo returns until the desktop launcher paints. The X11 cover releases
automatically after 45 seconds if the window fails to appear.
Run `sudo erm-phone-boot restore` before uninstalling. See the
[phone deployment guide](../../../../../packaging/pinephone/README.md)
for supported layouts, hardware limitations and recovery.

## Check on the device

1. At boot, pick your account. With no attached keyboard, enter a mixed-case
   password including a digit and punctuation. Check that the entry stays
   masked, suggestions stay hidden, and Cancel returns to the chooser.
   Verify a rejected password leaves no old text for the next attempt
   and keeps the sign-in screen available. After a successful login, check
   that the logo gives way to the desktop without showing a terminal.
2. Sign in and check that only one ERM runtime starts. The system-installed
   `erm-pinephone.service` runs as a **user** unit and conflicts with older
   per-user runtime units for this login. It leaves private releases intact.
   The session uses X11 with GTK scale 2 and a single maximized layout.
   Check the searchable native GTKGS desktop, application list, dashboard and
   chat shortcuts. The panel shows charge percentage and state, with `BAT —`
   for a missing reading. Tap it for activity and check the state changes
   when connecting the charger. Choose **ERM Launcher** in the panel or
   run `/opt/erm-user/erm-phone open home` from the session. Tap **List**
   and **Icons** to change views. Tap **Top** or **Bottom** beside the
   search field, then open the keyboard and scroll the results. Check
   that search stays visible and the layout survives a new login.
   Use `Mod4+Shift+Q` with an external keyboard or `herbstclient quit` from
   the session to log out.
3. Check `sudo journalctl -b -u greetd` and
   `journalctl --user -b -u erm-pinephone -u erm-pinephone-home -u erm-pinephone-panel` for errors.
   The automatic file checks cannot verify the real touchscreen, seat or PAM
   exchange. Exercise both logout and a second login on hardware.

Restore the previous manager from a console or SSH before removing the
package or to recover a failed graphical login.

```sh
sudo erm-dm restore
sudo erm-dm status
```

Reboot after verifying the previous target. To select ERM again, use
`sudo erm-dm enable`. The offline regression test at
`bash apps/erm/test/phone_dm_boot/run.sh` runs without root or an active display.
