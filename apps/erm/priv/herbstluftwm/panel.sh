#!/usr/bin/env bash
# ~/.config/herbstluftwm/panel.sh
# Native herbstluftwm/dzen2 panel, styled for ERM desktop/touch modes.

monitor="${1:-0}"

hc() {
    timeout 3s herbstclient "$@"
}

exists() {
    command -v "$1" >/dev/null 2>&1
}

# Missing panel tools must not leave a hook subscriber waiting behind a failed
# pipeline. The idle subscriber below is launched directly and owned by us.
for tool in herbstclient dzen2 flock timeout; do exists "$tool" || exit 0; done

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
        timeout 3s nmcli -t -f ACTIVE,SSID dev wifi 2>/dev/null |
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

# Serialize replacements per X server and monitor. A quit hook is a shutdown
# request, not a singleton mechanism: concurrent starts can miss that hook.
display_key=${DISPLAY:-default}
if [[ $display_key =~ ^(unix)?:([0-9]+)(\.[0-9]+)?$ ]]; then
    display_key=:${BASH_REMATCH[2]}
fi
display_key=${display_key//[^a-zA-Z0-9_.-]/_}
monitor_key=${monitor//[^a-zA-Z0-9_.-]/_}
state_base=${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}}
state_dir=$state_base/herbstluftwm-panels-$display_key
umask 077
mkdir -p -- "$state_dir" || exit 1
[[ ! -L $state_dir && -d $state_dir && -O $state_dir ]] || exit 1
chmod 0700 -- "$state_dir" || exit 1
lock_file=$state_dir/panel-$monitor_key.lock
[[ ! -L $lock_file ]] || exit 1
exec {lock_fd}>"$lock_file" || exit 1
hc emit_hook quit_panel "$monitor" >/dev/null 2>&1 || true
flock -w 5 "$lock_fd" || exit 0

hook_pid= dzen_pid= hook_fd= dzen_fd=
cleanup() {
    trap - EXIT
    trap '' HUP INT TERM PIPE
    [[ -z $dzen_fd ]] || exec {dzen_fd}>&-
    [[ -z $hook_fd ]] || exec {hook_fd}<&-
    # Only our direct children are signalled. The inherited process group may
    # contain the WM and unrelated applications, so never kill that group.
    local pid running attempt
    for pid in "$hook_pid" "$dzen_pid"; do
        [[ -z $pid ]] || kill -TERM "$pid" 2>/dev/null || true
    done
    for attempt in {1..20}; do
        running=false
        for pid in "$hook_pid" "$dzen_pid"; do
            if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then running=true; fi
        done
        [[ $running == true ]] || break
        sleep 0.05
    done
    for pid in "$hook_pid" "$dzen_pid"; do
        [[ -n $pid ]] || continue
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 0' PIPE

coproc HOOKS {
    trap - EXIT HUP INT TERM PIPE
    exec {lock_fd}>&-
    exec herbstclient --idle --hook-ready-text panel_ready
}
hook_pid=$!
# Duplicate the read descriptor: Bash unsets a coprocess array on child exit.
[[ -n ${HOOKS[0]:-} ]] || exit 1
exec {hook_fd}<&"${HOOKS[0]}" || exit 1
hook_original=${HOOKS[0]}
hook_input=${HOOKS[1]}
exec {hook_original}<&-
exec {hook_input}>&-

exec {dzen_fd}> >(
    trap - EXIT HUP INT TERM PIPE
    exec {lock_fd}>&-
    exec {hook_fd}<&-
    exec dzen2 -dock -ta l -x "$PANEL_X" -y "$PANEL_Y" -w "$PANEL_W" \
        -h "$PANEL_HEIGHT" -fn "$PANEL_FONT" -bg "$BG" -fg "$FG"
)
dzen_pid=$!

tags="$(format_tags)"
title=""
date_text="$(date +"%H:%M  %Y-%m-%d")"
bat_text="$(battery_text)"
net_text="$(network_text)"
next_clock=$((SECONDS + 20))

render_panel() {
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
}

render_panel >&"$dzen_fd" || exit 0
# The parent owns rendering and the clock. A bounded read detects a dead dzen
# even when the desktop is idle; no clock shell or pipeline reader can orphan.
while kill -0 "$hook_pid" 2>/dev/null && kill -0 "$dzen_pid" 2>/dev/null; do
    changed=false
    if IFS=$'\t' read -r -t 1 hook rest <&"$hook_fd"; then
        case "$hook" in
            reload) break ;;
            quit_panel) [[ -z $rest || $rest == "$monitor" ]] && break ;;
            tag_changed|tag_flags|tag_added|tag_removed|tag_renamed)
                tags="$(format_tags)"; changed=true ;;
            focus_changed|window_title_changed)
                title="$(hc attr clients.focus.title 2>/dev/null)"
                title="$(trim_title 110 "$title")"; changed=true ;;
        esac
    else
        # read returns >128 on timeout; ordinary EOF ends the subscription.
        [[ $? -gt 128 ]] || break
    fi
    if (( SECONDS >= next_clock )); then
        date_text="$(date +"%H:%M  %Y-%m-%d")"
        bat_text="$(battery_text)"
        net_text="$(network_text)"
        next_clock=$((SECONDS + 20))
        changed=true
    fi
    if [[ $changed == true ]]; then render_panel >&"$dzen_fd" || break; fi
done
