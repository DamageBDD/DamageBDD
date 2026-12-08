# Resolve the supplied physical layout before herbst assigns logical monitors.
# An absent Hotlotus device or a partial/different topology leaves outputs alone.
if exists python3 && exists xrandr && [[ -x $HLWM_BIN/display-layout ]]; then
    "$HLWM_BIN/display-layout" apply >/dev/null || \
        printf '%s\n' 'HLWM: display setup was incomplete; continuing with available monitors.' >&2
fi
hc detect_monitors

# Optional manual tag locks only if monitors exist.
# Avoid hard crashing on small/touch devices with fewer monitors.
mapfile -t monitor_lines < <(hc list_monitors)
MON_COUNT=${#monitor_lines[@]}
monitor_ids=()
for line in "${monitor_lines[@]}"; do monitor_ids+=("${line%%:*}"); done
if (( MON_COUNT >= 2 )); then hc rule title=term0 monitor=1; fi

hint_tag_monitor() {
    hc chain \
        , try new_attr string tags.by-name."$1".my_monitor \
        , set_attr tags.by-name."$1".my_monitor "$2"
}
if [ "$TOUCH_MODE" = 0 ] && [ "$MON_COUNT" -ge 4 ]; then
    hint_tag_monitor 2 0
fi

# RandR output names are not herbst monitor indices. Match the active Hotlotus
# rectangle after detection, so output enumeration changes cannot send media
# to an unrelated monitor. Without a match, 60-rules keeps new media visible
# on the current tag.
hotlotus_monitor=
if [[ ${ERM_MEDIA_ON_HOTLOTUS:-1} == 1 ]] && exists python3 && exists xrandr && \
        [[ -x $HLWM_BIN/display-layout ]]; then
    hotlotus_rectangle=$("$HLWM_BIN/display-layout" status --rectangle 2>/dev/null) || hotlotus_rectangle=
    for line in "${monitor_lines[@]}"; do
        read -r monitor_id monitor_rectangle _ <<< "$line"
        if [[ -n $hotlotus_rectangle && $monitor_rectangle == "$hotlotus_rectangle" && \
                $monitor_id =~ ^[0-9]+:$ ]]; then
            hotlotus_monitor=${monitor_id%:}
            break
        fi
    done
fi

if [[ -n $hotlotus_monitor ]]; then
    media_tag=5
    [[ $TOUCH_MODE == 1 ]] && media_tag=media
    media_rule=(class=erm_mpv "tag=$media_tag" "monitor=$hotlotus_monitor" focus=on switchtag=on)
    hc unrule erm-media
    if hc rule label=erm-media "${media_rule[@]}"; then
        hint_tag_monitor "$media_tag" "$hotlotus_monitor"
        media_role="$hotlotus_rectangle:$hotlotus_monitor:$media_tag"
        previous_media_role=$(hc get_attr my_erm_media_role 2>/dev/null) || previous_media_role=
        if [[ $previous_media_role != "$media_role" ]]; then
            # Also recover an already-open window on the first upgraded reload
            # or after a layout change. Do not refocus it on every later reload.
            hc apply_tmp_rule --all "${media_rule[@]}"
        fi
        hc try new_attr string my_erm_media_role
        hc set_attr my_erm_media_role "$media_role"
    else
        hc rule label=erm-media class=erm_mpv focus=on switchtag=on
        hc remove_attr my_erm_media_role 2>/dev/null || true
    fi
else
    hc remove_attr my_erm_media_role 2>/dev/null || true
fi

# Lock current tag to monitor
hc keybind "$Mod-t" chain \
    , try new_attr string tags.focus.my_monitor \
    , substitute M monitors.focus.index set_attr tags.focus.my_monitor M \
    , try and \
        . compare monitors.focus.name != "" \
        . substitute M monitors.focus.name set_attr tags.focus.my_monitor M

hc keybind "$Mod-Shift-t" remove_attr tags.focus.my_monitor

# my_monitor is a user-defined hint consumed by custom hooks; it does not
# itself pin a tag. Native monitor lock_tag controls the current monitor.
