#!/usr/bin/env bash
# ~/.config/herbstluftwm/panel.sh
# Native herbstluftwm/dzen2 panel, styled for ERM desktop/touch modes.

monitor="${1:-0}"

hc() {
    herbstclient "$@"
}

exists() {
    command -v "$1" >/dev/null 2>&1
}

read_file() {
    [ -r "$1" ] && tr -d '\0' < "$1" 2>/dev/null || true
}

lower() {
    tr '[:upper:]' '[:lower:]'
}

###############################################################################
# Platform detection
###############################################################################

DMI_PRODUCT="$(read_file /sys/devices/virtual/dmi/id/product_name | lower)"
DMI_VENDOR="$(read_file /sys/devices/virtual/dmi/id/sys_vendor | lower)"
DT_MODEL="$(read_file /proc/device-tree/model | lower)"
HOST="$(hostname | lower)"
ARCH="$(uname -m | lower)"

PLATFORM="desktop"

case "$DMI_PRODUCT $DMI_VENDOR $DT_MODEL $HOST $ARCH" in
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

[ -n "$ERM_HLWM_PLATFORM" ] && PLATFORM="$ERM_HLWM_PLATFORM"

case "$PLATFORM" in
    surface)
        PANEL_HEIGHT=38
        PANEL_FONT="Noto Sans:bold:size=12"
        SMALL_FONT="Noto Sans:size=10"
        TAG_PAD=5
        TITLE_MAX=90
        RIGHT_WIDTH=330
        ;;
    pinephone)
        PANEL_HEIGHT=46
        PANEL_FONT="Noto Sans:bold:size=13"
        SMALL_FONT="Noto Sans:size=11"
        TAG_PAD=7
        TITLE_MAX=64
        RIGHT_WIDTH=280
        ;;
    *)
        PANEL_HEIGHT=28
        PANEL_FONT="Noto Sans:bold:size=9"
        SMALL_FONT="Noto Sans:size=8"
        TAG_PAD=4
        TITLE_MAX=96
        RIGHT_WIDTH=300
        ;;
esac

###############################################################################
# Colours
###############################################################################

BG="#111418"
BG2="#171C21"
FG="#D7DDE4"
MUTED="#7D8790"

ACTIVE_BG="#365C1F"
ACTIVE_FG="#FFFFFF"
ACTIVE_BORDER="#8FB96B"

OCCUPIED_FG="#B9C7B0"
EMPTY_FG="#59616A"
URGENT_BG="#6D2EA8"
URGENT_FG="#FFFFFF"

TITLE_FG="#E6EAF0"
RIGHT_FG="#AEB7C2"
WARN="#E6B450"

###############################################################################
# Geometry
###############################################################################

# monitor_rect prints: X Y W H
read -r x y w h < <(hc monitor_rect "$monitor")

# dzen geometry
PANEL_X="$x"
PANEL_Y="$y"
PANEL_W="$w"

###############################################################################
# Helpers
###############################################################################

trim_title() {
    local max="${1:-120}"
    local s="$2"

    s="${s//$'\n'/ }"
    s="${s//$'\t'/ }"

    if [ "${#s}" -gt "$max" ]; then
        printf "%s…" "${s:0:$max}"
    else
        printf "%s" "$s"
    fi
}

battery_text() {
    local bat cap status
    bat="$(ls -d /sys/class/power_supply/BAT* 2>/dev/null | head -n1)"

    [ -z "$bat" ] && return

    cap="$(cat "$bat/capacity" 2>/dev/null)"
    status="$(cat "$bat/status" 2>/dev/null)"

    [ -n "$cap" ] || return

    case "$status" in
        Charging) printf "⚡ %s%%" "$cap" ;;
        Discharging) printf "🔋 %s%%" "$cap" ;;
        Full) printf "● %s%%" "$cap" ;;
        *) printf "🔋 %s%%" "$cap" ;;
    esac
}

network_text() {
    if exists nmcli; then
        nmcli -t -f ACTIVE,SSID dev wifi 2>/dev/null |
            awk -F: '$1=="yes" {print "wifi " $2; exit}'
    fi
}

format_tags() {
    local tag status name out
    out=""

    for tag in $(hc tag_status "$monitor"); do
        status="${tag:0:1}"
        name="${tag:1}"

        case "$status" in
            "#")
                out+="^bg($ACTIVE_BG)^fg($ACTIVE_FG)^p($TAG_PAD)${name}^p($TAG_PAD)^fg()^bg() "
                ;;
            "+")
                out+="^fg($ACTIVE_BORDER)^p($TAG_PAD)${name}^p($TAG_PAD)^fg() "
                ;;
            ":")
                out+="^fg($OCCUPIED_FG)^p($TAG_PAD)${name}^p($TAG_PAD)^fg() "
                ;;
            "!")
                out+="^bg($URGENT_BG)^fg($URGENT_FG)^p($TAG_PAD)${name}^p($TAG_PAD)^fg()^bg() "
                ;;
            ".")
                out+="^fg($EMPTY_FG)^p($TAG_PAD)${name}^p($TAG_PAD)^fg() "
                ;;
            "-"|"%")
                out+="^fg($MUTED)^p($TAG_PAD)${name}^p($TAG_PAD)^fg() "
                ;;
            *)
                out+="^fg($MUTED)^p($TAG_PAD)${name}^p($TAG_PAD)^fg() "
                ;;
        esac
    done

    printf "%s" "$out"
}

###############################################################################
# Event loop
###############################################################################

# Kill old panel on this monitor.
hc emit_hook quit_panel "$monitor"

# Send initial events.
{
    echo "reload"
    while true; do
        date +"date %H:%M  %Y-%m-%d"
        sleep 20
    done &
    clock_pid=$!

    hc --idle
    kill "$clock_pid" 2>/dev/null
} 2>/dev/null | {
    tags="$(format_tags)"
    title=""
    date_text="$(date +"%H:%M  %Y-%m-%d")"
    bat_text="$(battery_text)"
    net_text="$(network_text)"

    while read -r hook rest; do
        case "$hook" in
            tag_changed|tag_flags|tag_added|tag_removed|tag_renamed|reload)
                tags="$(format_tags)"
                ;;
            focus_changed|window_title_changed)
                title="$(hc attr clients.focus.title 2>/dev/null)"
                title="$(trim_title 110 "$title")"
                ;;
            date)
                date_text="$rest"
                bat_text="$(battery_text)"
                net_text="$(network_text)"
                ;;
            quit_panel)
                [ "$rest" = "$monitor" ] && exit 0
                ;;
        esac

        [ -z "$title" ] && title="ERM / herbstluftwm"

        title="$(trim_title "$TITLE_MAX" "$title")"

        LEFT_X=8
        TITLE_X=$((PANEL_W / 2 - 260))
        RIGHT_X=$((PANEL_W - RIGHT_WIDTH))

        # If you run a tray on the right, leave more room.
        if pgrep -x stalonetray >/dev/null 2>&1 || pgrep -x trayer >/dev/null 2>&1; then
            RIGHT_X=$((PANEL_W - RIGHT_WIDTH - 140))
        fi

        left="^pa($LEFT_X)^bg($BG)^fg($FG)${tags}^fg()^bg()"
        mid="^pa($TITLE_X)^fg($TITLE_FG)${title}^fg()"

        right_parts=""
        [ -n "$net_text" ] && right_parts="$right_parts ^fg($MUTED)$net_text^fg()"
        [ -n "$bat_text" ] && right_parts="$right_parts ^fg($RIGHT_FG)$bat_text^fg()"
        right_parts="$right_parts ^fg($ACTIVE_BORDER)$PLATFORM^fg() ^fg($FG)$date_text^fg()"

        right="^pa($RIGHT_X)$right_parts"

        printf "%s%s%s\n" "$left" "$mid" "$right"
    done
} | dzen2 \
    -dock \
    -ta l \
    -x "$PANEL_X" \
    -y "$PANEL_Y" \
    -w "$PANEL_W" \
    -h "$PANEL_HEIGHT" \
    -fn "$PANEL_FONT" \
    -bg "$BG" \
    -fg "$FG"
