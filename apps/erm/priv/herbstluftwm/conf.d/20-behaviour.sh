hc set auto_detect_monitors true
hc set auto_detect_panels true
hc set focus_crosses_monitor_boundaries true
hc set swap_monitors_to_get_tag false
hc set focus_stealing_prevention off
hc set raise_on_click true
hc set update_dragged_clients true
hc set tabbed_max true
hc set tree_style '╾│ ├└╼─┐'

if [ "$TOUCH_MODE" = 1 ]; then
    hc set focus_follows_mouse false
    hc set default_frame_layout max
    hc set default_direction_external_only true
    hc set snap_distance 42
    hc set snap_gap 18
    hc set mouse_recenter_gap 80
else
    hc set focus_follows_mouse false
    hc set default_frame_layout vertical
    hc set default_direction_external_only false
    hc set snap_distance 12
    hc set snap_gap 6
    hc set mouse_recenter_gap 0
fi

