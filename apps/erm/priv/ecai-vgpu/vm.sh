#!/bin/bash
# Start a trusted, powered-off, BIOS-bootable Linux QCOW2 lab image.
# The overlay is temporary. No network or physical GPU is made available.
set -euo pipefail
if [[ $# != 1 || ! -f "$1" ]]; then
    echo 'Usage: ./vm.sh /path/to/linux-lab.qcow2' >&2; exit 2
fi
disk=$(realpath "$1")
[[ "$disk" != *,* ]] || { echo 'Image path cannot contain commas.' >&2;exit 2; }
cd -- "$(dirname -- "$0")"
command -v qemu-system-x86_64 >/dev/null || { echo 'QEMU x86_64 required.' >&2;exit 1; }
[[ -x build/ecai-host && -r build/guest.tar ]] || { echo 'Run make vm-kit first.' >&2;exit 1; }
run=$(mktemp -d)
host=; vm=
cleanup(){
    for pid in "$host" "$vm"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    done
    rm -f -- "$run/compute"
    rmdir -- "$run" || true
}
trap cleanup EXIT
accel=(-accel tcg -cpu max)
if [[ -r /dev/kvm && -w /dev/kvm ]]; then accel=(-accel kvm -cpu host); fi
qemu-system-x86_64 -name ECAI-Lab -machine q35 "${accel[@]}" -m 4096 -smp 4 \
  -nic none -vga virtio -display gtk,gl=off \
  -drive "if=virtio,format=qcow2,file=$disk,snapshot=on" \
  -drive if=none,id=kit,file=build/guest.tar,format=raw,readonly=on \
  -device virtio-blk-pci,drive=kit,serial=ECAIKIT \
  -device virtio-serial-pci,id=ecbus \
  -chardev "pty,id=ecport,path=$run/compute" \
  -device virtserialport,bus=ecbus.0,chardev=ecport,name=org.ecai.compute.0 &
vm=$!
for i in {1..300}; do
    if [[ -c "$run/compute" ]]; then break;fi
    kill -0 "$vm" 2>/dev/null || { echo 'QEMU stopped during startup' >&2;exit 1; }
    sleep .05
done
[[ -c "$run/compute" ]] || { echo 'QEMU did not create its PTY link.' >&2;exit 1; }
./build/ecai-host --port "$(readlink -f "$run/compute")" &
host=$!
echo 'In the guest, copy the read-only kit and run ./guest.sh --verify. See README.md.'
while kill -0 "$vm" 2>/dev/null; do
    if ! kill -0 "$host" 2>/dev/null; then
        echo 'Compute channel stopped. Shut down the guest to finish.' >&2;break
    fi
    sleep 1
done
rc=0;wait "$vm" || rc=$?; vm=
exit "$rc"
