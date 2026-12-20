# ERM login on PinePhone A64

Install this optional Arch Linux ARM or Manjaro ARM package to select the
ERM touchscreen login on tty1 for the next boot. The package uses greetd
with PAM, rootless Xorg and herbstluftwm. The DM does not run Damage or
unlock its wallet. A successful system login starts ERM Home under the
authenticated UID. Damage access still requires the normal ERM unlock or
sign-in.

## Build and install

Use an AArch64 Arch build environment with base-devel, GTK4, libX11, zstd
and the full development Erlang installation matching the major OTP version
of a trusted ERM PinePhone installer. Build as a regular user. Verify the
installer against a trusted release digest before use. Internal checksums
only detect corruption. Use the original archive member, never a deployed
user directory.

```sh
apps/erm/packaging/desktop/build.sh pinephone "$HOME/erm-phone-aarch64.run"
```

This reads the installer without executing it. It bundles the phone runtime,
rebuilds the DM and GTKGS modules plus the native renderer, PAM helper and
VT broker, and writes an `erm-pinephone-dm-*.pkg.tar.zst` to the current
directory. No edits to the outer phone build or separate per-user installs
are required. The desktop `erm-user` system package owns the same paths and
conflicts with this one.

Keep a working SSH or serial recovery login. Check for a direct Phosh,
Plasma or auto-login service outside `display-manager.service` that owns
tty1. Resolve that conflict before installing. The package only manages
systemd's display-manager selection. Install exactly the new artifact on
the phone.

```sh
sudo pacman -U ./erm-pinephone-dm-*.pkg.tar.zst
sudo erm-dm check
sudo erm-dm status
```

The first installation checks the release as `erm-greeter`, saves the old
manager, drop-in and boot target, selects greetd with the ERM configuration
and sets `graphical.target`. It leaves the live display running. If preflight
fails, fix the reported dependency or configuration, then run
`sudo erm-dm enable`. Upgrades respect any subsequent manager change.
Only reboot after status confirms ERM is selected and preflight passes.

## Check on the device

1. At boot, pick your account. With no attached keyboard, enter a mixed-case
   password including a digit and punctuation. Check that the entry stays
   masked, suggestions stay hidden, and Cancel returns to the chooser.
   Verify a rejected password leaves no old text for the next attempt.
2. Sign in and check that only one ERM runtime starts. The system-installed
   `erm-pinephone.service` runs as a **user** unit and conflicts with older
   per-user runtime units for this login. It leaves private releases intact.
   The session uses X11 with GTK scale 2 and a single maximized layout.
   To reopen Home, run `/opt/erm-user/erm-phone open home` from the session.
   Use `Mod4+Shift+Q` with an external keyboard or `herbstclient quit` from
   the session to log out.
3. Check `sudo journalctl -b -u greetd` and
   `journalctl --user -b -u erm-pinephone -u erm-pinephone-home` for errors.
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
