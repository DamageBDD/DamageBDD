# X11/portal integration. Desktop keeps GPU rendering enabled.
export GTK_USE_PORTAL=${GTK_USE_PORTAL:-1}
# Route this session through erm-portals.conf and keep the existing desktop
# names for application visibility and integration with other tools.
export XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-herbstluftwm}
case :$XDG_CURRENT_DESKTOP: in
    *:ERM:*) ;;
    *) XDG_CURRENT_DESKTOP=ERM:$XDG_CURRENT_DESKTOP ;;
esac
export GDK_BACKEND=x11 QT_QPA_PLATFORM=xcb
export QT_AUTO_SCREEN_SCALE_FACTOR=1 QT_ENABLE_HIGHDPI_SCALING=1
case ${ERM_HLWM_SOFTWARE_QT:-$TOUCH_MODE} in
    1) export QT_QUICK_BACKEND=software QSG_RHI_BACKEND=software ;;
    0)
        # Clear software values inherited from an earlier config reload.
        [[ ${QT_QUICK_BACKEND:-} == software ]] && unset QT_QUICK_BACKEND
        [[ ${QSG_RHI_BACKEND:-} == software ]] && unset QSG_RHI_BACKEND
        ;;
esac
case $PLATFORM in
    surface)
        XFT_DPI=192; XCURSOR_SIZE=${ERM_HLWM_CURSOR_SIZE:-48}
        TOUCH_TERM_FONT='Hack:pixelsize=22:antialias=true:hinting=true:hintstyle=hintslight:rgba=rgb' ;;
    pinephone)
        XFT_DPI=220; XCURSOR_SIZE=${ERM_HLWM_CURSOR_SIZE:-56}
        TOUCH_TERM_FONT='Hack:pixelsize=20:antialias=true:hinting=true:hintstyle=hintslight:rgba=rgb' ;;
    *)
        XFT_DPI=110; XCURSOR_SIZE=${ERM_HLWM_CURSOR_SIZE:-28}
        TOUCH_TERM_FONT='Hack:pixelsize=15:antialias=true:hinting=true:hintstyle=hintslight:rgba=rgb' ;;
esac
XFT_DPI=${ERM_HLWM_DPI:-$XFT_DPI}
export XCURSOR_SIZE XCURSOR_THEME=${XCURSOR_THEME:-Adwaita}
export ERM_TERM_FONT=${ERM_TERM_FONT:-$TOUCH_TERM_FONT}
if exists xrdb; then
    xrdb -merge <<EOF
Xft.dpi: $XFT_DPI
Xft.antialias: 1
Xft.hinting: 1
Xft.hintstyle: hintslight
Xft.rgba: rgb
EOF
fi
