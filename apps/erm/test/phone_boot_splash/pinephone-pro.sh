#!/usr/bin/env bash
# Real U-Boot headers and payloads, private filesystem, no privileged commands.
set -euo pipefail
umask 077
if ! command -v mkimage >/dev/null; then
    echo 'skip - install mkimage for the PinePhone Pro boot script test'
    exit 0
fi
script=$(cd "$(dirname "$0")/../../packaging/desktop/pinephone" && pwd)/erm-phone-boot
lab=$(mktemp -d /tmp/erm-phone-pro.XXXXXXXX)
trap 'rm -rf -- "$lab"' EXIT
export FIXTURE=$lab/root BIN=$lab/bin
mkdir -p "$BIN" "$FIXTURE"/{boot/dtbs,proc/device-tree,etc/{plymouth,mkinitcpio.d,systemd/system},usr/{bin,lib/initcpio/install,share/{erm-pinephone,plymouth/themes/erm-pinephone}}}
sed -e 's|^root=$|root=$FIXTURE|' -e 's|^export PATH=.*|export PATH=$BIN LC_ALL=C|' \
    -e 's/\$EUID == 0/1 == 1/' "$script" > "$lab/boot"
grep -Fxq 'root=$FIXTURE' "$lab/boot"
grep -Fxq 'export PATH=$BIN LC_ALL=C' "$lab/boot"
for tool in awk cat chmod cmp cp diff flock grep head mkdir mkimage mktemp od rm sed sha256sum stat tail tr wc; do
    ln -s "$(command -v "$tool")" "$BIN/$tool"
done
cat > "$BIN/mkinitcpio" <<'MOCK'
#!/bin/bash
set -eu
if [[ $1 == --help ]]; then echo --nopost; exit 0; fi
[[ $1 == -p && $2 == "$FIXTURE"/var/lib/erm-phone-boot/work.*/linux-pinephonepro.preset ]]
grep -Fxq 'PRESETS=(default)' "$2"
grep -Fxq "default_image=${2%/*}/initramfs-linux.img" "$2"
grep -Fq -- '--nopost' "$2"
echo rebuilt > "${2%/*}/initramfs-linux.img"
[[ ${FAIL_BUILD:-} != 1 ]]
MOCK
cat > "$BIN/lsinitcpio" <<'MOCK'
#!/bin/bash
set -eu
[[ $1 == "$FIXTURE"/*/initramfs-linux.img && -s $1 ]]
echo usr/share/plymouth/themes/erm-pinephone/erm-pinephone.plymouth
echo usr/share/plymouth/themes/erm-pinephone/erm-pinephone.script
echo usr/share/plymouth/themes/erm-pinephone/logo.png
MOCK
cat > "$BIN/mountpoint" <<'MOCK'
#!/bin/bash
[[ ${!#} == "$FIXTURE/boot" && ${UNMOUNTED:-} != 1 ]]
MOCK
cat > "$BIN/mv" <<'MOCK'
#!/bin/bash
# Simulate a failed last rename after the replacement initramfs is live.
if [[ ${FAIL_SCRIPT:-} == 1 && ${!#} == "$FIXTURE/boot/boot.scr" && ! -e $FIXTURE/failed-rename ]]; then
    grep -Fxq rebuilt "$FIXTURE/boot/initramfs-linux.img" && echo yes > "$FIXTURE/failed-rename"
    exit 1
fi
exec /usr/bin/mv "$@"
MOCK
printf '#!/bin/bash\ncase "$1" in -m) echo aarch64 ;; -r) echo 6.11.3-1-MANJARO-ARM ;; *) exit 1 ;; esac\n' > "$BIN/uname"
printf '#!/bin/bash\n[[ $1 == daemon-reload ]]\n' > "$BIN/systemctl"
printf '#!/bin/bash\n[[ $1 == -f && $2 == "$FIXTURE"/* ]]\n' > "$BIN/sync"
chmod +x "$BIN"/{mkinitcpio,lsinitcpio,systemctl,mountpoint,mv,sync,uname}
run() { bash -p "$lab/boot" "$@"; }
reject() {
    if run "$@" > "$lab/rejected" 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi
}
cd "$FIXTURE"
cp "$BIN/systemctl" usr/bin/plymouth
for file in erm-pinephone.plymouth erm-pinephone.script logo.png; do
    echo theme > "usr/share/plymouth/themes/erm-pinephone/$file"
done
mkdir -p usr/lib/modules/6.11.3-1-MANJARO-ARM
echo hook > usr/lib/initcpio/install/plymouth
echo bitmap > usr/share/erm-pinephone/erm.bmp
printf 'Pine64 PinePhone Pro\0' > proc/device-tree/model
for file in Image initramfs-linux.img idbloader.img u-boot.itb dtbs/test.dtb; do
    echo "original $file" > "boot/$file"
done
cat > boot/boot.txt <<'CFG'
#
# /boot/boot.txt
# After modifying, run "ppp-uboot-mkscr" to re-generate the U-Boot boot script.
#

#
# This is the description of the GPIO lines used in this boot script:
#
# GPIO #105 is GPIO3_B1, or RK3399 ball C27, which controls the vibrator motor
# GPIO #154 is GPIO4_D2, or RK3399 ball AH3, which controls the red part of the multicolor LED
# GPIO #157 is GPIO4_D5, or RK3399 ball AJ3, which controls the green part of the multicolor LED
# GPIO #158 is GPIO4_D6, or RK3399 ball AG4, which controls the blue part of the multicolor LED
#

gpio set 105
gpio set 154

# Set root partition to the second partition of boot device
part uuid ${devtype} ${devnum}:1 uuid_boot
part uuid ${devtype} ${devnum}:2 uuid_root

setenv bootargs loglevel=4 console=ttyS2,1500000 console=tty0 earlycon=uart8250,mmio32,0xff1a0000 consoleblank=0 boot=PARTUUID=${uuid_boot} root=PARTUUID=${uuid_root} rw rootwait quiet audit=0 bootsplash.bootfile=bootsplash-themes/manjaro/bootsplash

if load ${devtype} ${devnum}:${distro_bootpart} ${kernel_addr_r} /Image; then
  gpio clear 105
  if load ${devtype} ${devnum}:${distro_bootpart} ${fdt_addr_r} /dtbs/${fdtfile}; then
    if load ${devtype} ${devnum}:${distro_bootpart} ${ramdisk_addr_r} /initramfs-linux.img; then
      gpio set 157
      booti ${kernel_addr_r} ${ramdisk_addr_r}:${filesize} ${fdt_addr_r};
    else
      gpio set 158
      booti ${kernel_addr_r} - ${fdt_addr_r};
    fi;
  fi;
fi

# EOF
CFG
cat > etc/mkinitcpio.d/linux-pinephonepro.preset <<'CFG'
# mkinitcpio preset file for the 'linux-pinephonepro' package

ALL_config="/etc/mkinitcpio.conf"
ALL_kver="6.11.3-1-MANJARO-ARM"

PRESETS=('default')

#default_config="/etc/mkinitcpio.conf"
default_image="/boot/initramfs-linux.img"
#default_options=""
CFG
cat > etc/mkinitcpio.conf <<'CFG'
MODULES=(rockchipdrm panel_simple pwm_bl)
HOOKS=(base udev plymouth autodetect modconf block filesystems keyboard fsck)
CFG

[[ $(stat -c %s boot/boot.txt) == 1441 ]]
[[ $(stat -c %s etc/mkinitcpio.d/linux-pinephonepro.preset) == 252 ]]
cp -R etc "$lab/original-etc"
sed 's|bootsplash\.bootfile=bootsplash-themes/manjaro/bootsplash$|splash plymouth.ignore-serial-consoles|' boot/boot.txt > "$lab/expected.txt"
for arch in arm arm64; do
    # Check both a missing bootloader logo and an existing owner's image.
    if [[ $arch == arm64 ]]; then echo 'existing boot logo' > boot/boot.bmp; fi
    mkimage -A "$arch" -O linux -T script -C none -n 'U-Boot boot script' \
        -d boot/boot.txt boot/boot.scr >/dev/null
    [[ $(stat -c %s boot/boot.scr) == 1513 ]]
    before=$lab/original-$arch
    cp -R boot "$before"
    run check
    diff -r "$before" boot
    UNMOUNTED=1 reject enable
    echo 'default_options="-g /boot/unrelated.img"' >> etc/mkinitcpio.d/linux-pinephonepro.preset
    reject check
    cp "$lab/original-etc/mkinitcpio.d/linux-pinephonepro.preset" etc/mkinitcpio.d/
    mkdir boot/extlinux
    echo 'LABEL second-loader' > boot/extlinux/extlinux.conf
    reject check
    rm boot/extlinux/extlinux.conf
    rmdir boot/extlinux
    printf 'Wrong model\0' > proc/device-tree/model
    reject enable
    printf 'Pine64 PinePhone Pro\0' > proc/device-tree/model
    # Same size, different valid boot text. The payload must match exactly.
    sed -i 's/^gpio set 154$/gpio set 158/' boot/boot.txt
    reject enable
    cmp boot/boot.scr "$before/boot.scr"
    cp "$before/boot.txt" boot/
    # Keep the text intact but invalidate the checksum of the image header.
    printf Z | dd of=boot/boot.scr bs=1 seek=32 conv=notrunc status=none
    reject enable
    cp "$before/boot.scr" boot/
    FAIL_BUILD=1 reject enable
    diff -r "$before" boot
    FAIL_SCRIPT=1 reject enable
    grep -Fxq yes failed-rename
    rm failed-rename
    diff -r "$before" boot
    cmp etc/mkinitcpio.conf "$lab/original-etc/mkinitcpio.conf"
    [[ ! -e etc/plymouth/plymouthd.conf && ! -e var/lib/erm-phone-boot/active ]]
    run enable
    run enable
    if [[ -e $before/boot.bmp ]]; then
        cmp "$before/boot.bmp" boot/boot.bmp
    else
        cmp usr/share/erm-pinephone/erm.bmp boot/boot.bmp
    fi
    cmp "$lab/expected.txt" boot/boot.txt
    mkimage -l boot/boot.scr >/dev/null
    tail -c +73 boot/boot.scr | cmp - boot/boot.txt
    # The architecture byte is at offset 29 in the legacy image header.
    cmp -i 29:29 -n 1 boot/boot.scr "$before/boot.scr"
    cmp etc/mkinitcpio.conf "$lab/original-etc/mkinitcpio.conf"
    grep -Fxq rebuilt boot/initramfs-linux.img
    cmp "$before/initramfs-linux.img" var/lib/erm-phone-boot/active/pre-enable-initramfs.img
    for file in Image idbloader.img u-boot.itb dtbs/test.dtb; do cmp "boot/$file" "$before/$file"; done
    [[ ! -e boot/extlinux ]]
    cp -R boot "$lab/enabled-$arch"
    echo '# local edit' >> boot/boot.txt
    reject restore
    grep -Fxq '# local edit' boot/boot.txt
    cp "$lab/expected.txt" boot/boot.txt
    FAIL_BUILD=1 reject restore
    diff -r "$lab/enabled-$arch" boot
    run restore
    run restore
    # A restore rebuilds the current kernel's image rather than rolling it back.
    grep -Fxq rebuilt boot/initramfs-linux.img
    diff -r -x initramfs-linux.img "$before" boot
    cmp etc/mkinitcpio.conf "$lab/original-etc/mkinitcpio.conf"
    cmp etc/mkinitcpio.d/linux-pinephonepro.preset "$lab/original-etc/mkinitcpio.d/linux-pinephonepro.preset"
    [[ ! -e etc/plymouth/plymouthd.conf && ! -e var/lib/erm-phone-boot/active ]]
    cp "$before/initramfs-linux.img" boot/
    echo "ok - PinePhone Pro $arch legacy script, verified payload, rollback and exact script restore"
done
