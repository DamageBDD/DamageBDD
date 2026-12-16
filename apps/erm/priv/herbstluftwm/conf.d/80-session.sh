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
# One shell on this X display. Its DOCK windows own the work-area struts.
# Never pad an empty desktop, or race a separate tray manager at login.
hc emit_hook quit_panel
case $PLATFORM in
    pinephone) panel_height=54 ;;
    surface) panel_height=48 ;;
    *) panel_height=38 ;;
esac

erm_legacy_panel() {
    local monitor
    if [[ ! -x $HLWM_CONFIG/panel.sh ]] || ! exists dzen2; then
        printf '%s\n' 'ERM: legacy dzen2 panel unavailable.' >&2
        return
    fi
    run_once stalonetray stalonetray
    for monitor in "${monitor_ids[@]}"; do "$HLWM_CONFIG/panel.sh" "$monitor" & done
}

case ${ERM_PANEL:-auto} in
    off) ;;
    legacy) erm_legacy_panel ;;
    *)
        # No user login, runtime restart or WM repaint depends on the UI.
        (
            edge=${ERM_PANEL_EDGE:-top}
            [[ $edge == bottom ]] || edge=top
            if [[ ${ERM_PANEL_HEIGHT:-} =~ ^[0-9]{1,3}$ ]]; then panel_height=$ERM_PANEL_HEIGHT; fi
            args=(--edge "$edge" --height "$panel_height" --primary "${terminal_primary:-0}")
            [[ ! -v ERM_PANEL_ZONES ]] || args+=("--zones=$ERM_PANEL_ZONES")
            if [[ -x /usr/bin/python3 && -r $HLWM_CONFIG/panel/main.py ]]; then
                /usr/bin/python3 -B "$HLWM_CONFIG/panel/main.py" "${args[@]}" && exit 0
                [[ $? == 78 ]] || exit 1
            fi
            printf '%s\n' 'ERM: install the GTK3 panel dependencies. Trying dzen2.' >&2
            erm_legacy_panel
        ) </dev/null &
        ;;
esac
