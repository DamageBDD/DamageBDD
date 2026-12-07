DMI_PRODUCT="$(read_file /sys/devices/virtual/dmi/id/product_name)"
DMI_VENDOR="$(read_file /sys/devices/virtual/dmi/id/sys_vendor)"
DT_MODEL="$(read_file /proc/device-tree/model)"
HOST="${HOSTNAME:-$(hostname)}"
ARCH="$(uname -m)"

PLATFORM="desktop"

hardware="$DMI_PRODUCT $DMI_VENDOR $DT_MODEL $HOST $ARCH"
case "${hardware,,}" in
    *surface*pro*|*microsoft*surface*)
        PLATFORM="surface"
        ;;
    *pinephone*|*pine64*pinephone*)
        PLATFORM="pinephone"
        ;;
    *)
        PLATFORM="desktop"
        ;;
esac

# Optional manual override:
#   ERM_HLWM_PLATFORM=surface herbstluftwm
#   ERM_HLWM_PLATFORM=pinephone herbstluftwm
#   ERM_HLWM_PLATFORM=desktop herbstluftwm
case ${ERM_HLWM_PLATFORM:-} in
    surface|pinephone|desktop) PLATFORM=$ERM_HLWM_PLATFORM ;;
    '') ;;
    *) printf 'Unknown ERM_HLWM_PLATFORM=%s; using detection\n' "$ERM_HLWM_PLATFORM" >&2 ;;
esac

case "$PLATFORM" in
    surface|pinephone)
        TOUCH_MODE=1
        ;;
    *)
        TOUCH_MODE=0
        ;;
esac


export PLATFORM TOUCH_MODE
