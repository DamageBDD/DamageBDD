#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Per-process Mesa software Vulkan test, also used by ERM's one-shot hook.
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
    echo "Run this file as an executable, without sourcing it." >&2
    return 2
fi
set -eu
usage() {
    printf '%s\n' 'Usage: ./doom-eternal.sh --check | --print-options | --steam %command%'
}
case "${1:-}" in
    --print-options)
        [[ $# == 1 ]] || { usage >&2; exit 2; }
        printf '%q --steam %%command%%\n' "$(realpath -- "$0")"
        exit 0 ;;
    --help|-h) usage; exit 0 ;;
    --check) [[ $# == 1 ]] || { usage >&2; exit 2; } ;;
    --steam) [[ $# -ge 2 ]] || { usage >&2; exit 2; } ;;
    --steam-app) [[ $# -ge 3 && $2 =~ ^[0-9]{1,20}$ ]] || { usage >&2; exit 2; } ;;
    --software) [[ $# -ge 2 ]] || { usage >&2; exit 2; } ;;
    *) usage >&2; exit 2 ;;
esac
mode=$1
shift
label=doom-eternal
app=782330
if [[ $mode == --steam-app ]]; then
    app=$1; shift
    label=steam-$app
    mode=--steam
elif [[ $mode == --software ]]; then
    label=software
fi
gate=${ERM_ECAI_GATE:-}
unset ERM_ECAI_GATE
if [[ -n $gate ]]; then
    [[ $mode == --steam && -d $gate && -O $gate && -d $gate/claimed ]] || exit 2
    report() { printf '%s' "$2" >"$gate/.$1" && mv -T -- "$gate/.$1" "$gate/$1"; }
fi

saved_mask=$(umask)
umask 077
root="${XDG_STATE_HOME:-$HOME/.local/state}/ecai/$label"
mkdir -p -- "$root"
logs=$(mktemp -d "$root/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
note() { printf '%s\n' "$*" | tee -a "$logs/launcher.log" >&2; }
fail() {
    note "Stopped. $*"
    if [[ -n $gate ]]; then report failed "$*"; fi
    exit 1
}
note "Log directory $logs"
if [[ -n $gate ]]; then report log "$logs"; fi
if [[ $mode == --steam ]]; then
    found=0
    for id in "${SteamAppId:-}" "${SteamGameId:-}" "${STEAM_COMPAT_APP_ID:-}"; do
        [[ -n $id ]] || continue
        [[ $id == "$app" ]] || fail "Expected Steam app $app."
        found=1
    done
    [[ $found == 1 && $1 != '%command%' ]] || fail "Launch from Steam properties using the printed option."
fi

tools=(vulkaninfo timeout)
if [[ -z $gate && $mode != --software ]]; then tools+=(vkcube); fi
for tool in "${tools[@]}"; do
    command -v "$tool" >/dev/null || fail "$tool is missing. Install vulkan-tools and coreutils."
done
[[ -n ${DISPLAY:-} || -n ${WAYLAND_DISPLAY:-} ]] || fail "Run in an active X11 or Wayland desktop session."

# The current Arch multilib driver uses one shared manifest. Also handle
# older architecture-specific names and the Steam runtime's overrides.
icd=
for dir in /usr/lib/pressure-vessel/overrides/share/vulkan/icd.d /usr/share/vulkan/icd.d /etc/vulkan/icd.d; do
    for file in "$dir/lvp_icd.json" "$dir/lvp_icd.x86_64.json"; do
        if [[ -r $file && -f $file ]]; then icd=$file; break 2; fi
    done
done
[[ -n $icd ]] || fail "No Mesa lavapipe Vulkan manifest found. Install vulkan-swrast."
unset VK_DRIVER_FILES VK_ICD_FILENAMES VK_ADD_DRIVER_FILES VK_LOADER_DRIVERS_DISABLE
export VK_LOADER_DRIVERS_SELECT='lvp_icd*'
note "Host manifest $icd"
note "Driver filter $VK_LOADER_DRIVERS_SELECT"

probe() {
    local stage=$1 result="$logs/$1.txt"
    if ! LC_ALL=C timeout -k 5s 45s vulkaninfo --summary >"$result" 2>"$logs/$stage.err"; then
        fail "vulkaninfo failed. See $stage.err."
    fi
    # Fail closed on mixed devices, missing sections and ambiguous names.
    if ! awk -F= '
        /^[[:space:]]*GPU[0-9]+:[[:space:]]*$/ { gpus++ }
        /^[[:space:]]*deviceType[[:space:]]*=/ {
            types++
            if ($2 ~ /^[[:space:]]*((VK_)?PHYSICAL_DEVICE_TYPE_)?CPU[[:space:]]*$/) cpu++
        }
        /^[[:space:]]*deviceName[[:space:]]*=/ {
            names++
            if (tolower($2) ~ /^[[:space:]]*(llvmpipe|lavapipe)([ (]|$)/) mesa++
        }
        END { exit !(gpus==1 && types==1 && names==1 && cpu==1 && mesa==1) }
    ' "$result"; then
        fail "Expected exactly one lavapipe CPU device. See $stage.txt."
    fi
    note "$stage $(grep -m1 -E '^[[:space:]]*deviceName[[:space:]]*=' "$result")"
}

# Check both the explicit host manifest and the portable container filter.
VK_DRIVER_FILES="$icd" probe explicit
probe filtered
if [[ -z $gate && $mode != --software ]] && ! LC_ALL=C timeout -k 5s 90s vkcube --c 30 >"$logs/vkcube.log" 2>&1; then
    fail "The Vulkan presentation test failed. See vkcube.log."
fi
note "CPU Vulkan preflight passed. The game and its runtime remain unverified."
[[ $mode != --check ]] || exit 0
if [[ $mode == --software ]]; then
    note "Passing the original command to the software renderer."
    umask "$saved_mask"
    exec "$@"
fi

# Pressure-vessel can relocate ICD manifests. Leave their discovery to it.
# Keep the basename filter and request diagnostic logs for this process.
export PROTON_LOG=1 PROTON_LOG_DIR="$logs" VK_LOADER_DEBUG=error,warn,driver
note "Passing Steam's original command to Proton. Check steam.log and any Proton log for the actual device and errors."
if [[ -n $gate ]]; then
    # One-use authorization after both probes. An abandoned request must
    # never authorize a later game or start a game after a failed probe.
    report ready 1
    for attempt in {1..100}; do
        [[ -e $gate/go || ! -d $gate ]] && break
        sleep 0.05
    done
    [[ -f $gate/go ]] || fail "CPU handoff expired."
    # A live parent still holds this request's unique directory lock.
    status=0
    flock -n -E 77 "$gate" true || status=$?
    [[ $status == 77 ]] || fail "CPU launch owner disconnected."
    report ack 1
fi
umask "$saved_mask"
exec "$@" >"$logs/steam.log" 2>&1
