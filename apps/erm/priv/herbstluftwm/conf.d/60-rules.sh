# Touch platforms: float by default.
if [ "$TOUCH_MODE" = 1 ]; then
    hc rule floating=on floatplacement=smart focus=on
else
    hc rule focus=on
    hc rule floatplacement=smart
fi

# Menus/popups should not be tiled.
hc rule windowtype~'_NET_WM_WINDOW_TYPE_(DROPDOWN_MENU|POPUP_MENU)' manage=off focus=on

# Dialogs
hc rule windowtype~'_NET_WM_WINDOW_TYPE_(DIALOG|UTILITY|SPLASH)' floating=on floatplacement=center focus=on
hc rule windowtype=_NET_WM_WINDOW_TYPE_DIALOG focus=on

# Notifications/docks/desktops unmanaged.
hc rule windowtype~'_NET_WM_WINDOW_TYPE_(NOTIFICATION|DOCK|DESKTOP)' manage=off

# Fixed-size windows float.
hc rule fixedsize floating=on floatplacement=center focus=on

# On-screen keyboard.
hc rule class~'(Onboard|onboard)' floating=on sticky=on focus=off floatplacement=bottomleft

# Launchers.
hc rule class~'(Rofi|rofi|jgmenu|Jgmenu|Xfce4-appfinder|xfce4-appfinder)' floating=on floatplacement=center focus=on

# KDE portal dialogs.
hc rule class="xdg-desktop-portal-kde" floating=on floatplacement=center focus=on

# Common app placement.
if [ "$TOUCH_MODE" = 1 ]; then
    hc rule class~'(Firefox|floorp|Chromium|Google-chrome|Brave-browser)' tag=web focus=on switchtag=on
    hc rule class~'(st|Alacritty|kitty|XTerm|Konsole)' tag=term focus=on
    hc rule class~'(Emacs|Code|codium)' tag=code focus=on
    hc rule class~'(mpv|vlc|Celluloid|spotify)' tag=media floating=on focus=on
    hc rule class~'(.*[Dd]iscord.*|.*[Tt]elegram.*|[Ww]hatsie|Signal)' tag=chat focus=on
    hc rule class~'(Dolphin|Thunar|Pcmanfm|org.gnome.Nautilus)' tag=files focus=on
else
    hc rule class~'(.*[Dd]iscord.*|.*[Tt]elegram.*|[Ww]hatsie)' tag=8 monitor=0
    hc rule class=pavucontrol tag=5 floating=on floatplacement=center
    hc rule class=pavucontrol-qt tag=5 floating=on floatplacement=center
    hc rule class=spotify tag=7 floating=on
fi

# Keep ERM Media visible on the current tag until monitor setup selects a
# dedicated display. The monitor module can replace this named rule.
hc rule label=erm-media class=erm_mpv focus=on switchtag=on

# Your specific rules
hc rule title=erm-bar tag="${tag_names[0]}" floating=on focus=off manage=on
if [[ $TOUCH_MODE == 1 ]]; then
    hc rule title="WhatsApp Web" tag=chat
else
    hc rule title="WhatsApp Web" tag=8
fi

# ERM terminals use the workspace name as WM_CLASS. Older st/xterm launches
# kept a generic class and set the instance instead. tmux can change the title.
term_tags=("$F11_TAG" "$F12_TAG" "$TERM2_TAG")
for i in "${!term_tags[@]}"; do
    hc rule "class=term$i" "tag=${term_tags[i]}"
    hc rule 'class~([Ss][Tt]|[Uu]?[Xx][Tt][Ee][Rr][Mm])' "instance=term$i" "tag=${term_tags[i]}"
done

# File chooser placement was previously appended after startup.
hc rule class=filechooser floating=on floatplacement=center \
    floating_geometry=1100x700+0+0 focus=on
