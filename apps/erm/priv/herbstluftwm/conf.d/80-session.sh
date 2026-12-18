# Session startup runs after releasing the WM repaint lock.
# Keep the original root background available if the surface is stopped.
if [[ -f $HOME/.wallpaper ]] && exists feh; then feh --bg-scale "$HOME/.wallpaper" & fi

# Publish policy independently of readiness. Only the mapped GTK owner may
# advertise ERM_DESK_ACTIVE. A second start updates the existing display owner.
desk_mode=
if [[ ${ERM_DESK:-on} != off ]]; then
    hc setenv ERM_DESK_POLICY on
    desk_mode=start
else
    hc setenv ERM_DESK_POLICY off
    if [[ $(hc getenv ERM_DESK_ACTIVE 2>/dev/null) == 1 ]]; then desk_mode=stop; fi
fi
if [[ -n $desk_mode ]]; then
    desk_bin=$HLWM_BIN/erm-desk
    if [[ ! -x $desk_bin ]]; then desk_bin=$(type -P erm-desk) || desk_bin=; fi
    if desk_dir=$(service_state_dir) && (umask 077; : >>"$desk_dir/desk.log"); then
        hc setenv ERM_DESK_LOG "$desk_dir/desk.log"
    else
        desk_dir=
        hc unsetenv ERM_DESK_LOG
    fi
    (
        # Managed WM stderr is usually discarded. Keep diagnostics per display.
        if [[ -n $desk_dir ]]; then exec >>"$desk_dir/desk.log" 2>&1; fi
        if [[ -z $desk_bin ]]; then
            printf '%s\n' 'ERM Desk launcher missing from HLWM_BIN and PATH.' >&2
            exit 69
        fi
        export PLATFORM TOUCH_MODE ERM_PANEL ERM_PANEL_EDGE ERM_PANEL_HEIGHT ERM_DESKTOP_RELEASE
        export ERM_PANEL_PRIMARY="${terminal_primary:-0}"
        exec "$desk_bin" "$desk_mode"
    ) </dev/null &
    if [[ -z $desk_bin ]]; then desk_mode=; fi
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
