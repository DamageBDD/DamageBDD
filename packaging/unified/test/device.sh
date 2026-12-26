#!/usr/bin/env bash
set -euo pipefail
kit=$(cd "$(dirname "$0")/.." && pwd -P)
top=$(cd "$kit/../.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
source "$kit/erm-device"
source "$kit/node-capacity"
unset XDG_SEAT ERM_DEVICE_PROFILE ERM_VIRTUAL_KEYBOARD ERM_LAYOUT_PROFILE ERM_MENU_TOUCH
[[ $(erm_probe_device "$tmp") == desktop ]]
mkdir -p "$tmp"/{sys/class/input/event5,run/udev/data,proc/device-tree}
echo 13:69 > "$tmp/sys/class/input/event5/dev"
data="$tmp/run/udev/data/c13:69"
echo E:ID_INPUT_TOUCHPAD=1 > "$data"
[[ $(erm_probe_device "$tmp") == desktop ]]
printf 'E:ID_INPUT_TOUCHSCREEN=1\nE:ID_SEAT=seat1\n' > "$data"
[[ $(erm_probe_device "$tmp") == desktop ]]
[[ $(XDG_SEAT=seat1 erm_probe_device "$tmp") == touch ]]
for board in pine64,pinephone-1.2 pine64,pinephone-pro; do
    printf 'another,id\0%s\0rockchip,rk3399\0' "$board" > "$tmp/proc/device-tree/compatible"
    [[ $(erm_probe_device "$tmp") == pinephone ]]
done
( ERM_DEVICE_PROFILE=pinephone; erm_apply_device user
  [[ $ERM_LAYOUT_PROFILE == pinephone && $ERM_VIRTUAL_KEYBOARD == 1 && $ERM_MENU_TOUCH == 1 ]] )
( ERM_DEVICE_PROFILE=touch; ERM_VIRTUAL_KEYBOARD=0; erm_apply_device panel
  [[ $ERM_MENU_TOUCH == 1 && $ERM_VIRTUAL_KEYBOARD == 0 && $ERM_LAYOUT_PROFILE == touch ]] )
( ERM_DEVICE_PROFILE=pinephone; erm_apply_device session
  [[ -z ${ERM_LAYOUT_PROFILE:-} && $ERM_HLWM_PLATFORM == pinephone ]] )
if ERM_DEVICE_PROFILE=admin erm_apply_device user 2>/dev/null; then exit 1; fi
[[ $(node_limit 64 131072) == 0 && $(node_limit 1 65536) == 1 ]]
[[ $(node_limit 6 4096) == 2 && $(node_limit 8 1024) == 1 && $(node_limit 8 0) == 0 ]]
[[ $(node_schedulers) =~ ^[012]$ ]]
# Interactive desktop launch must not create a system node, even if it is down.
if [[ $(id -un) != damage ]]; then
    rc=0
    USER=damage "$kit/damage-node" 2>/dev/null || rc=$?
    [[ $rc == 77 ]]
fi
if env -i PATH=/usr/bin:/bin "$top/apps/erm/packaging/userspace/erm-session-ready" 2>/dev/null; then exit 1; fi
echo 'Passed headless, desktop, seat-specific touch, PinePhone, identity and capacity checks.'
