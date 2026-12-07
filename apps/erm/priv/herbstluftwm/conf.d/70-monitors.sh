hc detect_monitors

# Optional manual tag locks only if monitors exist.
# Avoid hard crashing on small/touch devices with fewer monitors.
mapfile -t monitor_lines < <(hc list_monitors)
MON_COUNT=${#monitor_lines[@]}
monitor_ids=()
for line in "${monitor_lines[@]}"; do monitor_ids+=("${line%%:*}"); done
if (( MON_COUNT >= 2 )); then hc rule title=term0 monitor=1; fi

if [ "$TOUCH_MODE" = 0 ] && [ "$MON_COUNT" -ge 4 ]; then
    lock_tag_to_monitor() {
        hc chain \
            , try new_attr string tags.by-name."$1".my_monitor \
            , set_attr tags.by-name."$1".my_monitor "$2"
    }

    lock_tag_to_monitor 2 0
    lock_tag_to_monitor 5 3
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
