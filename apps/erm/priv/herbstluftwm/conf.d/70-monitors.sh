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

terminal_primary=${monitor_ids[0]:-0}
terminal_secondary=${monitor_ids[1]:-$terminal_primary}
if (( MON_COUNT > 1 )) && exists python3; then
    if read -r primary secondary < <("$HLWM_BIN/display-layout" terminal-monitors) &&
            [[ $primary =~ ^[0-9]+$ && $secondary =~ ^[0-9]+$ ]]; then
        terminal_primary=$primary
        terminal_secondary=$secondary
    fi
fi

# Show the desktop on the same output as F1. Use the primary's own history,
# even if focus moved to another monitor between presses. Never swap away
# another screen's workspace. Create a spare only if desk is busy or visible.
hc keybind "$Mod-Control-d" and \
    , compare "monitors.$terminal_primary.lock_tag" = false \
    , focus_monitor "$terminal_primary" \
    , or . and : or / compare tags.focus.name = desk / compare tags.focus.name = desk-2 \
               : substitute OLD_SWAP settings.swap_monitors_to_get_tag chain \
                 + set swap_monitors_to_get_tag false \
                 + use_previous \
                 + set swap_monitors_to_get_tag OLD_SWAP \
         . and : try add desk : compare tags.by-name.desk.visible = false \
               : compare tags.by-name.desk.client_count = 0 : use desk \
         . and : try add desk-2 : compare tags.by-name.desk-2.visible = false \
               : compare tags.by-name.desk-2.client_count = 0 : use desk-2

# Route F1 to the primary without looking up or selecting any client.
# Restore the user's swap setting even if a monitor's tag is locked.
if (( MON_COUNT > 1 )); then
    hc keybind F1 chain \
        , try focus_monitor "$terminal_primary" \
        , substitute OLD_SWAP settings.swap_monitors_to_get_tag chain \
          : set swap_monitors_to_get_tag true \
          : use "$F1_TAG" \
          : set swap_monitors_to_get_tag OLD_SWAP
fi

# Match ERM's stable class (or a legacy terminal's named instance). On a
# multi-monitor desktop the WM can present a new workspace on its own screen.
term_tags=("$F11_TAG" "$F12_TAG" "$TERM2_TAG")
term_monitors=("$terminal_secondary" "$terminal_primary")
for i in "${!term_tags[@]}"; do
    placement=("tag=${term_tags[i]}")
    if [[ $terminal_primary != "$terminal_secondary" && -n ${term_monitors[i]:-} ]]; then
        placement+=("monitor=${term_monitors[i]}" switchtag=on focus=off)
    fi
    hc rule "class=term$i" "${placement[@]}"
    hc rule 'class~([Ss][Tt]|[Uu]?[Xx][Tt][Ee][Rr][Mm])' "instance=term$i" "${placement[@]}"
done

hint_tag_monitor() {
    hc chain \
        , try new_attr string tags.by-name."$1".my_monitor \
        , set_attr tags.by-name."$1".my_monitor "$2"
}
if [ "$TOUCH_MODE" = 0 ] && [ "$MON_COUNT" -ge 4 ]; then
    hint_tag_monitor 2 "$terminal_primary"
fi

# RandR output names are not herbst monitor indices. Match the active Hotlotus
# rectangle after detection, so output enumeration changes cannot send media
# to an unrelated monitor. Without a match, 60-rules keeps new media visible
# on the current tag.
hotlotus_monitor=
changed_media_role=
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
            changed_media_role=$media_role
        fi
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
