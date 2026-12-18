# Session startup runs after releasing the WM repaint lock.
# Keep the original root background available if the surface is stopped.
if [[ -f $HOME/.wallpaper ]] && exists feh; then feh --bg-scale "$HOME/.wallpaper" & fi

# Both managed and standalone logins reach this point after WM setup. A second
# start forwards the display settings to the existing surface on this X server.
desk_mode=
if [[ -x $HLWM_BIN/erm-desk ]]; then
    if [[ ${ERM_DESK:-on} != off ]]; then
        desk_mode=start
        hc setenv ERM_DESK_ACTIVE 1
    elif [[ $(hc getenv ERM_DESK_ACTIVE 2>/dev/null) == 1 ]]; then
        # Turning off via local.sh and reload also retires the running surface.
        hc unsetenv ERM_DESK_ACTIVE
        desk_mode=stop
    fi
    if [[ -n $desk_mode ]]; then
        (
            export PLATFORM TOUCH_MODE ERM_PANEL ERM_PANEL_EDGE ERM_PANEL_HEIGHT ERM_DESKTOP_RELEASE
            export ERM_PANEL_PRIMARY="${terminal_primary:-0}"
            exec "$HLWM_BIN/erm-desk" "$desk_mode"
        ) </dev/null &
    fi
fi
if exists xset; then
    if [[ $TOUCH_MODE == 1 ]]; then
        xset s 600; xset dpms 900 1200 1800
    else
        xset s 1300; xset dpms 1900 2200 2800
    fi
fi
exists xsetroot && xsetroot -cursor_name left_ptr
# The authenticated runtime starts its companion at login and on every ERM
# restart. Reload the companion after publishing any changed WM settings.
if [[ ${ERM_MANAGED_SESSION:-0} == 1 ]]; then
    if [[ ${panel_reload:-0} == 1 ]] && systemctl --user is-active --quiet erm-user.service; then
        systemctl --user --no-block restart erm-panel.service
    fi
    return 0
fi
# A standalone WM has no ERM service dependency.
hc emit_hook quit_panel
if [[ ${ERM_PANEL:-auto} != off ]]; then
    (
        export PLATFORM ERM_PANEL_EDGE ERM_PANEL_HEIGHT ERM_PANEL_ZONES
        export ERM_PANEL_PRIMARY="${terminal_primary:-0}"
        release=${ERM_DESKTOP_RELEASE:-} ebin=
        if [[ -z $release ]]; then
            case $HLWM_CONFIG in
                */lib/erm-*/priv/herbstluftwm)
                    release=${HLWM_CONFIG%/lib/erm-*/priv/herbstluftwm} ;;
                */apps/erm/priv/herbstluftwm)
                    ebin=${HLWM_CONFIG%/apps/erm/priv/herbstluftwm}/_build/default/lib/erm/ebin ;;
                */lib/erm/priv/herbstluftwm)
                    ebin=${HLWM_CONFIG%/priv/herbstluftwm}/ebin ;;
            esac
            if [[ -n $ebin && -r $ebin/erm_panel.beam ]] && exists erl; then
                exec erl +S 2:2 +A 1 -noshell -noinput -pa "$ebin" -s erm_panel main
            fi
        fi
        exec "${release:-/opt/erm-user}/bin/erm-desktop" panel
    ) </dev/null &
fi
