#!/bin/bash
# Run INSIDE the virtual Linux desktop.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")" && pwd -P)
port=${ECAI_PORT:-/dev/virtio-ports/org.ecai.compute.0}
if [[ ! -c "$port" || ! -r "$port" || ! -w "$port" ]]; then
    echo "No accessible compute channel $port. Check the VM channel and guest access." >&2
    exit 1
fi
shopt -s nullglob
for entry in /sys/class/drm/card[0-9]*/device/driver; do
    echo "Display $entry -> $(readlink -f "$entry")" >&2
done
case ${1:---verify} in
    --play) cd "$root"; cmd=(./build/rift-guest) ;;
    --verify) cd "$root"; cmd=(./build/rift-guest --verify) ;;
    --client) cd "$root"; cmd=(./build/client lighting.ptx) ;;
    --run) shift; (( $# )) || { echo 'Supply a program and arguments' >&2;exit 2; }; cmd=("$@") ;;
    *) echo 'Choose --client, --verify, --play or --run PROGRAM [ARG ...]' >&2;exit 2;;
esac
[[ -f "$root/build/guest/libcuda.so.1" ]] || { echo 'Run make first.' >&2;exit 1; }
ECAI_PORT="$port" LD_LIBRARY_PATH="$root/build/guest${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" exec "${cmd[@]}"
