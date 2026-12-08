# Bash helpers shared by sourced configuration.
hc() { herbstclient "$@"; }
exists() { command -v "$1" >/dev/null 2>&1; }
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
        GDK_BACKEND QT_QPA_PLATFORM QT_QUICK_BACKEND QSG_RHI_BACKEND \
        QT_AUTO_SCREEN_SCALE_FACTOR QT_ENABLE_HIGHDPI_SCALING \
        XCURSOR_SIZE XCURSOR_THEME XFT_DPI ERM_TERM_FONT ERM_TERM_FONT_SIZE HLWM_CONFIG HLWM_BIN HLWM_RUNTIME_DIR \
        HLWM_X11_ENV_FILE HLWM_X11_DISPLAY ERM_HLWM_X11_RESTART_PORTALS ERM_HLWM_TMUX_CLIPBOARD \
        ERM_HLWM_DISPLAY_PROFILE ERM_HOTLOTUS_ENABLED ERM_HOTLOTUS_OUTPUT \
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
