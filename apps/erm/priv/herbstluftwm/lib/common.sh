# Bash helpers shared by sourced configuration.
hc() { herbstclient "$@"; }

# Use the final native rule list so a later matching rule can override an
# earlier tag before the WM moves the client. Keep launch-time tag switches
# out of the replay, except for media when its dedicated output has changed.
restore_window_rules() {
    local label="erm-reload-quiet-$$"
    local -a quiet=(switchtag=off)
    if [[ -n $changed_media_role ]]; then
        quiet=(not class=erm_mpv switchtag=off)
    fi

    # One WM command keeps the temporary rule invisible to new clients.
    # 'chain' removes it even on replay failure; the temporary boolean carries
    # that failure past cleanup. Native --all suppresses client focus changes.
    hc mktemp bool RESTORED and , rule "label=$label" "${quiet[@]}" \
        , chain . and : apply_rules --all : set_attr RESTORED true . unrule "$label" \
        , compare RESTORED = true || return 1

    if [[ -n $changed_media_role ]]; then
        hc chain , try new_attr string my_erm_media_role \
            , set_attr my_erm_media_role "$changed_media_role"
    fi
}

exists() { command -v "$1" >/dev/null 2>&1; }
service_state_dir() {
    local base=${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}} display=${DISPLAY:-default}
    local dir="$base/herbstluftwm-services-${display//[^a-zA-Z0-9_.-]/_}"
    (umask 077; mkdir -p -- "$dir") && printf '%s\n' "$dir"
}
read_file() { [[ -r $1 ]] && tr -d '\0' < "$1" 2>/dev/null || true; }
run_once() {
    local proc=$1
    shift
    exists "$1" || return 0
    # Background only the program, not the existence check.
    if ! pgrep -u "$(id -u)" -x "$proc" >/dev/null 2>&1; then
        "$@" >/dev/null 2>&1 &
    fi
}

# `spawn` is executed by the WM, so autostart's shell exports are not enough.
# Keep its environment synchronized, including removing old software overrides.
sync_wm_environment() {
    local name
    for name in DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS \
        GTK_USE_PORTAL XDG_CURRENT_DESKTOP XDG_CONFIG_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR \
        XDG_DATA_HOME XDG_DATA_DIRS PASSWORD_STORE_DIR CM_DIR \
        GDK_BACKEND QT_QPA_PLATFORM QT_QUICK_BACKEND QSG_RHI_BACKEND \
        QT_AUTO_SCREEN_SCALE_FACTOR QT_ENABLE_HIGHDPI_SCALING \
        XCURSOR_SIZE XCURSOR_THEME XFT_DPI ERM_TERM_FONT ERM_TERM_FONT_SIZE HLWM_CONFIG HLWM_BIN HLWM_RUNTIME_DIR \
        HLWM_X11_ENV_FILE HLWM_X11_DISPLAY ERM_HLWM_X11_RESTART_PORTALS ERM_HLWM_TMUX_CLIPBOARD \
        ERM_HLWM_DISPLAY_PROFILE ERM_HLWM_SECONDARY_OUTPUT ERM_HOTLOTUS_ENABLED ERM_HOTLOTUS_OUTPUT \
        ERM_HOTLOTUS_MASTER ERM_HOTLOTUS_ACCEL_SPEED ERM_MEDIA_ON_HOTLOTUS \
        ERM_MANAGED_SESSION ERM_HLWM_SESSION_TOKEN; do
        if [[ -v $name ]]; then
            export "$name"
            hc setenv "$name" "${!name}"
        else
            hc unsetenv "$name"
        fi
    done
}
