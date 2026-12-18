# Private per-display locks also work if XDG_RUNTIME_DIR is unavailable.
service_state_base=${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}}
service_display=${DISPLAY:-default}
service_display=${service_display//[^a-zA-Z0-9_.-]/_}
service_state="$service_state_base/herbstluftwm-services-$service_display"
(umask 077; mkdir -p -- "$service_state") || service_state=''
# Revalidate the session periodically and repair drift/cookie rotation. The
# helper owns a singleton lock and exits when the WM emits its reload hook.
if [[ ${ERM_HLWM_FIX_AUTH:-1} == 1 && -n $service_state ]]; then
    (umask 077; exec "$HLWM_BIN/x11-env" watch --interval "${ERM_HLWM_X11_INTERVAL:-20}") \
        >>"$service_state/x11-env.log" 2>&1 &
fi
# Long-running integrations are optional. Window index owns its per-display lock.
if [[ ${ERM_MENU_WARM:-1} == 1 && -x $HLWM_BIN/erm-menu ]]; then
    "$HLWM_BIN/erm-menu" start || printf '%s\n' 'HLWM: ERM menu will start on demand.' >&2
elif [[ ${ERM_MENU_WARM:-1} == 0 ]]; then
    hc silent set_attr my_erm_menu off || true
fi
if exists python3 && [[ -x $HLWM_BIN/window-index ]]; then
    "$HLWM_BIN/window-index" daemon >/dev/null 2>&1 &
fi
run_once dunst dunst
if [[ ${ERM_HLWM_NOTIFY:-0} == 1 ]] && exists notify-send; then
    notify-send 'ERM / HLWM' "Platform: $PLATFORM | touch=$TOUCH_MODE"
fi
if [[ -x $HLWM_CONFIG/kde-fix.sh ]]; then "$HLWM_CONFIG/kde-fix.sh" & fi
# A new clipboard daemon belongs to this authenticated login, like dunst and
# kdeconnectd. The distro clipmenud.service can be a persistent default.target
# service and would otherwise survive logout. Leave pre-existing daemons alone.
if [[ ${ERM_MANAGED_SESSION:-0} == 1 ]]; then
    run_once clipmenud clipmenud
elif exists systemctl; then
    systemctl --user start clipmenud.service 2>/dev/null || true
fi
run_once kdeconnectd kdeconnectd
# pgrep Linux comm names are limited to 15 bytes; use a per-display lock instead.
if [[ ${ERM_KDECONNECT_INDICATOR:-1} == 1 && -n $service_state ]] && exists kdeconnect-indicator && exists flock; then
    (flock -n 9 || exit 0; exec kdeconnect-indicator) \
        9>"$service_state/kdeconnect-indicator.lock" &
fi
if [[ $TOUCH_MODE == 1 ]]; then run_once touchegg touchegg; fi
# Never pkill broad command lines on reload. The lock follows this daemon.
if [[ ${desk_mode:-} != start && -n $service_state && -x $HOME/.local/bin/hourwall ]] && exists flock; then
    (flock -n 9 || exit 0; exec "$HOME/.local/bin/hourwall" daemon) \
        9>"$service_state/hourwall.lock" &
fi
