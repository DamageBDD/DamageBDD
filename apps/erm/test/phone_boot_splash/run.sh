#!/usr/bin/env bash
# Exercise the boot transactions in disposable trees. No live commands.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
script=$here/../../packaging/desktop/pinephone/erm-phone-boot
lab=$(mktemp -d /tmp/erm-splash-test.XXXXXXXX)
trap 'rm -rf "$lab"' EXIT
export FIXTURE=$lab/root BIN=$lab/bin
mkdir -p "$BIN" "$FIXTURE"/{boot/extlinux,etc/{plymouth,mkinitcpio.d,systemd/system},usr/{bin,lib/initcpio/install,share/{erm-pinephone,plymouth/themes/erm-pinephone}}}
# The production script has no override for its root or privileged command path.
sed -e 's|^root=$|root=$FIXTURE|' -e 's|^export PATH=.*|export PATH=$BIN LC_ALL=C|' \
    -e 's/\$EUID == 0/1 == 1/' "$script" > "$lab/boot"
grep -Fxq 'root=$FIXTURE' "$lab/boot"
grep -Fxq 'export PATH=$BIN LC_ALL=C' "$lab/boot"
for tool in awk cat cmp cp chmod diff flock grep mkdir mktemp mv rm stat sync; do
    ln -s "$(command -v "$tool")" "$BIN/$tool"
done
cat > "$BIN/mkinitcpio" <<'MOCK'
#!/bin/bash
set -eu
[[ $1 == -p && $2 == "$FIXTURE"/var/lib/erm-phone-boot/work.*/linux.preset ]]
grep -Fxq 'PRESETS=(default)' "$2"
echo rebuilt > "${2%/*}/initramfs-linux.img"
[[ ${FAIL_BUILD:-} != 1 ]]
MOCK
cat > "$BIN/lsinitcpio" <<'MOCK'
#!/bin/bash
set -eu
[[ $1 == "$FIXTURE"/*/initramfs-linux.img && -s $1 ]]
echo usr/share/plymouth/themes/erm-pinephone/erm-pinephone.plymouth
echo usr/share/plymouth/themes/erm-pinephone/erm-pinephone.script
if [[ ${MISSING:-} != 1 ]]; then echo usr/share/plymouth/themes/erm-pinephone/logo.png; fi
MOCK
printf '#!/bin/bash\n[[ $1 == daemon-reload ]]\n' > "$BIN/systemctl"
chmod +x "$BIN"/{mkinitcpio,lsinitcpio,systemctl}
cd "$FIXTURE"
cp "$BIN/systemctl" usr/bin/plymouth
for file in erm-pinephone.plymouth erm-pinephone.script logo.png; do
    echo theme > "usr/share/plymouth/themes/erm-pinephone/$file"
done
echo hook > usr/lib/initcpio/install/plymouth
echo bitmap > usr/share/erm-pinephone/erm.bmp
printf 'PRESETS=(default fallback)\ndefault_image="/boot/initramfs-linux.img"\n' > etc/mkinitcpio.d/linux.preset
echo 'HOOKS=(base udev autodetect kms keyboard encrypt filesystems fsck)' > etc/mkinitcpio.conf
printf '[Daemon]\nTheme=old\nShowDelay=5\n[Other]\nTheme=other\n' > etc/plymouth/plymouthd.conf
echo original > boot/initramfs-linux.img
menu=boot/extlinux/extlinux.conf
cat > "$menu" <<'CFG'
DEFAULT 0
TIMEOUT 20
LABEL 0
  KERNEL ../Image
  APPEND initrd=../initramfs-linux.img root=UUID=123 rw quiet console=tty1 # original
LABEL rescue
  KERNEL ../Rescue
  APPEND root=/dev/mmcblk0p2 ro
CFG
cp -R boot "$lab/orig"
cp -R etc "$lab/etc"
run() { bash -p "$lab/boot" "$@"; }
reject() { if run "$@" >"$lab/err" 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi; }
run check
diff -r "$lab/orig" boot
diff -r "$lab/etc" etc
FAIL_BUILD=1 reject enable
MISSING=1 reject enable
diff -r "$lab/orig" boot
diff -r "$lab/etc"/mkinitcpio.conf etc/mkinitcpio.conf
diff -r "$lab/etc"/plymouth etc/plymouth
[[ ! -e var/lib/erm-phone-boot/active ]]
echo 'ok - dry-run, failed regeneration and absent Plymouth assets leave the original boot intact'
run enable
run enable
grep -Fxq rebuilt boot/initramfs-linux.img
grep -Fxq 'MENU BACKGROUND erm-pinephone.bmp' "$menu"
grep -Fq -- '--retain-splash' etc/systemd/system/plymouth-quit.service.d/erm-phone.conf
grep -Fq -- '/run/erm-phone-splash' etc/systemd/system/plymouth-quit.service.d/erm-phone.conf
grep -Fxq '  APPEND initrd=../initramfs-linux.img root=UUID=123 rw quiet console=tty1 splash # original' "$menu"
grep -Fxq '  APPEND root=/dev/mmcblk0p2 ro' "$menu"
grep -Fxq 'HOOKS=(base udev plymouth autodetect kms keyboard encrypt filesystems fsck)' etc/mkinitcpio.conf
[[ $(stat -c %a etc/mkinitcpio.conf) == 600 ]]
grep -Fxq 'Theme=erm-pinephone' etc/plymouth/plymouthd.conf
grep -Fxq 'Theme=other' etc/plymouth/plymouthd.conf
grep -Fq -- '--retain-splash' etc/systemd/system/plymouth-quit.service.d/erm-phone.conf
cmp boot/extlinux/erm-pinephone.bmp usr/share/erm-pinephone/erm.bmp
cp "$menu" "$lab/installed"
echo '# user edit' >> "$menu"
reject restore
grep -Fxq '# user edit' "$menu"
cp "$lab/installed" "$menu"
FAIL_BUILD=1 reject restore
cmp "$lab/installed" "$menu"
run restore
run restore
diff -r "$lab/orig"/extlinux boot/extlinux
diff -r "$lab/etc"/plymouth etc/plymouth
cmp "$lab/etc"/mkinitcpio.conf etc/mkinitcpio.conf
[[ ! -e etc/systemd/system/plymouth-quit.service.d/erm-phone.conf ]]
echo 'ok - default-only activation, idempotence, conflict detection and restore'
sed -i '/^DEFAULT/d' "$menu"
reject enable
printf 'label Linux\nlinux /boot/Image\ninitrd /boot/initramfs-linux.img\nappend root=LABEL=ROOT_MNJRO splash\n' > "$menu"
rm etc/plymouth/plymouthd.conf
echo 'HOOKS=(base systemd plymouth autodetect keyboard sd-encrypt filesystems)' > etc/mkinitcpio.conf
run enable
grep -Fxq 'append root=LABEL=ROOT_MNJRO splash quiet' "$menu"
grep -Fxq 'HOOKS=(base systemd plymouth autodetect keyboard sd-encrypt filesystems)' etc/mkinitcpio.conf
run restore
[[ ! -e etc/plymouth/plymouthd.conf ]]
echo 'HOOKS=($(echo bad))' > etc/mkinitcpio.conf
reject enable
rm "$menu"
reject enable
echo 'ok - systemd hooks, single label, dynamic hook rejection and unsupported loaders'
bash "$here/pinephone-pro.sh"
