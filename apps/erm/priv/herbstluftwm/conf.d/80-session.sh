# Session startup runs after releasing the WM repaint lock.
if [[ -f $HOME/.wallpaper ]] && exists feh; then feh --bg-scale "$HOME/.wallpaper" & fi
if exists xset; then
    if [[ $TOUCH_MODE == 1 ]]; then
        xset s 600; xset dpms 900 1200 1800
    else
        xset s 1300; xset dpms 1900 2200 2800
    fi
fi
exists xsetroot && xsetroot -cursor_name left_ptr
case $PLATFORM in pinephone) PANEL_PAD=50 ;; surface) PANEL_PAD=42 ;; *) PANEL_PAD=32 ;; esac
# Panels consume reload/quit_panel hooks; avoid duplicating them.
run_once stalonetray stalonetray
panel="$HLWM_CONFIG/panel.sh"
[[ -x $panel ]] || panel=/etc/xdg/herbstluftwm/panel.sh
if [[ -x $panel ]]; then
    hc emit_hook quit_panel
    for monitor in "${monitor_ids[@]}"; do "$panel" "$monitor" & done
fi
for monitor in "${monitor_ids[@]}"; do hc pad "$monitor" "$PANEL_PAD" 0 0 0; done
