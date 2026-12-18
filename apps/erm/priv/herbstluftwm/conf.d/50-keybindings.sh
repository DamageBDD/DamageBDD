# Map old numeric tags onto new touch tag names when in touch mode.
if [ "$TOUCH_MODE" = 1 ]; then
    F1_TAG="${tag_names[1]:-${tag_names[0]}}"      # old tag 2 → web
    F11_TAG="${tag_names[3]:-${tag_names[0]}}"     # old tag 4 → code
    F12_TAG="${tag_names[0]}"                      # old tag 1 → main
    TERM2_TAG="${tag_names[2]:-${tag_names[0]}}"   # old tag 3 → term
else
    F1_TAG="2"
    F11_TAG="4"
    F12_TAG="1"
    TERM2_TAG="3"
fi

# Let HLWM restore the tag's selection. 70-monitors adds primary display
# routing on multi-monitor desktops once the RandR layout is known.
hc keybind F1 use "$F1_TAG"
hc keybind F11 spawn env "ERM_TERM_FONT=$ERM_TERM_FONT" "$HLWM_BIN/focus-term.sh" secondary "$F11_TAG" term0
hc keybind F12 spawn env "ERM_TERM_FONT=$ERM_TERM_FONT" "$HLWM_BIN/focus-term.sh" primary "$F12_TAG" term1

# Keep old hardware launch behaviour on desktop.
# On touch devices, XF86Launch5 opens the application picker.
if [ "$TOUCH_MODE" = 0 ]; then
    hc keybind XF86Launch5 spawn env "ERM_TERM_FONT=$ERM_TERM_FONT" "$HLWM_BIN/focus-term.sh" 2 "$TERM2_TAG" term2
else
    # Touch mode: leave XF86Launch5 as app menu, but add F10 for term2.
    hc keybind F10 spawn env "ERM_TERM_FONT=$ERM_TERM_FONT" "$HLWM_BIN/focus-term.sh" 2 "$TERM2_TAG" term2
fi

###############################################################################
# Keybindings
###############################################################################

# XKB's Terminate_Server action bypasses the WM and any confirmation prompt.
# Remove only its standard Ctrl+Alt+Backspace option in this X session. Keep
# every other option, and let setxkbmap retain the current rules/model/layout.
# No system keyboard configuration is written and no environment text is eval'd.
erm_prepare_quit_key() {
    local query key value option remove_terminate=0
    local -a options retained=() args=(-option '')
    exists setxkbmap || return 1
    query=$(LC_ALL=C setxkbmap -query) || return 1
    while IFS=: read -r key value; do
        [[ $key == options ]] || continue
        IFS=, read -r -a options <<< "$value"
        for option in "${options[@]}"; do
            option=${option#"${option%%[![:space:]]*}"}
            option=${option%"${option##*[![:space:]]}"}
            [[ -n $option ]] || continue
            if [[ $option == terminate:ctrl_alt_bksp ]]; then
                remove_terminate=1
            else
                retained+=("$option")
            fi
        done
    done <<< "$query"
    [[ $remove_terminate == 1 ]] || return 0
    for option in "${retained[@]}"; do args+=(-option "$option"); done
    setxkbmap "${args[@]}"
}

# Both exit shortcuts open the session menu.
hc keybind "$Mod-Shift-q" spawn "$HLWM_BIN/session-menu"
if erm_prepare_quit_key; then
    hc keybind Control-Mod1-BackSpace spawn "$HLWM_BIN/session-menu"
else
    printf 'HLWM: could not prepare Ctrl+Alt+Backspace; an existing X-server termination action may remain. Check setxkbmap -query; use %s for the ERM session menu.\n' "$Mod-Shift-q" >&2
fi
hc keybind "$Mod-Shift-r" reload
if [[ ${ERM_PANEL:-auto} != off ]]; then
    hc keybind "$Mod-Control-t" emit_hook erm_panel clock
    hc keybind "$Mod-Control-i" emit_hook erm_panel activity
fi
hc keybind "$Mod-q" close
hc keybind "$Mod-Shift-Escape" spawn xkill

# All native modes open the editor before anything is copied or saved.
if [[ -x $HLWM_BIN/screenshot.sh ]] && shot_backend=$("$HLWM_BIN/screenshot.sh" --probe); then
    if [[ -v ERM_SHOT_DIR ]]; then hc setenv ERM_SHOT_DIR "$ERM_SHOT_DIR"
    else hc unsetenv ERM_SHOT_DIR; fi
    hc keybind "$Mod-Shift-c" spawn "$HLWM_BIN/screenshot.sh"
    hc keybind Print spawn "$HLWM_BIN/screenshot.sh"
    if [[ $shot_backend == erm ]]; then
        hc keybind Mod1-Print spawn "$HLWM_BIN/screenshot.sh" window
        hc keybind Shift-Print spawn "$HLWM_BIN/screenshot.sh" full
    fi
fi

# Keep a plain terminal available while the ERM/tmux service is starting or
# unavailable. Use the same st/xterm choice as the named terminal hotkeys.
hc keybind "$Mod-Return" spawn env "ERM_TERM_FONT=$ERM_TERM_FONT" "$HLWM_BIN/term.sh" --plain

# The WM spawns every menu (including the panel's actions) in this environment.
# window-index retains its MRU snapshot and browser activation protocol.
hc setenv ERM_MENU_TOUCH "$TOUCH_MODE"
hc keybind XF86HomePage spawn "$HLWM_BIN/erm-menu" launch apps
hc keybind "$Mod-Delete" spawn "$HLWM_BIN/erm-menu" launch apps
if exists erm; then
    hc keybind "$Mod-Control-f" spawn erm locate
fi
hc keybind "$Mod-Escape" spawn "$HLWM_BIN/erm-menu" launch windows
hc keybind "$Mod-Control-Escape" spawn "$HLWM_BIN/erm-menu" launch tabs
if [[ $TOUCH_MODE == 1 ]]; then
    hc keybind XF86Launch5 spawn "$HLWM_BIN/erm-menu" launch apps
fi
if exists onboard; then
    hc keybind XF86Launch1 spawn "$HLWM_BIN/toggle-keyboard.sh"
fi

# File manager
if exists kitty; then
    hc keybind "$Mod-e" spawn kitty kitten choose-files --mode=files "$HOME"
elif exists dolphin; then
    hc keybind "$Mod-e" spawn dolphin "$HOME"
fi


# Arrow keys: cycle visible windows / stack

hc keybind "$Mod-Up"   cycle -1
hc keybind "$Mod-Down" cycle +1

# Left/right still move across layout
hc keybind "$Mod-Left"  focus left
hc keybind "$Mod-Right" focus right

# Vim keys: proper directional focus
hc keybind "$Mod-h" focus left
hc keybind "$Mod-j" focus down
hc keybind "$Mod-k" focus up
hc keybind "$Mod-l" focus right

# Move clients
hc keybind "$Mod-Shift-Left"  shift left
hc keybind "$Mod-Shift-Down"  shift down
hc keybind "$Mod-Shift-Up"    shift up
hc keybind "$Mod-Shift-Right" shift right

hc keybind "$Mod-Shift-h" shift left
hc keybind "$Mod-Shift-j" shift down
hc keybind "$Mod-Shift-k" shift up
hc keybind "$Mod-Shift-l" shift right

# Splitting
hc keybind "$Mod-u" split bottom 0.5
hc keybind "$Mod-o" split right 0.5
hc keybind "$Mod-Control-space" split explode
hc keybind "$Mod-Control-Shift-space" remove

# Resize
if [ "$TOUCH_MODE" = 1 ]; then
    resizestep=0.08
else
    resizestep=0.03
fi

hc keybind "$Mod-Control-h" resize left +"$resizestep"
hc keybind "$Mod-Control-j" resize down +"$resizestep"
hc keybind "$Mod-Control-k" resize up +"$resizestep"
hc keybind "$Mod-Control-l" resize right +"$resizestep"

hc keybind "$Mod-Control-Left"  resize left +"$resizestep"
hc keybind "$Mod-Control-Down"  resize down +"$resizestep"
hc keybind "$Mod-Control-Up"    resize up +"$resizestep"
hc keybind "$Mod-Control-Right" resize right +"$resizestep"

# Layout controls
hc keybind "$Mod-r" remove
hc keybind "$Mod-s" floating toggle
hc keybind "$Mod-f" fullscreen toggle
hc keybind "$Mod-Shift-f" set_attr clients.focus.floating toggle
hc keybind "$Mod-Shift-d" set_attr clients.focus.decorated toggle
hc keybind "$Mod-Shift-m" set_attr clients.focus.minimized true
hc keybind "$Mod-Control-m" jumpto last-minimized
hc keybind "$Mod-p" pseudotile toggle

hc keybind "$Mod-space" \
    or , and . compare tags.focus.curframe_wcount = 2 \
             . cycle_layout +1 vertical horizontal max vertical grid \
       , cycle_layout +1

# Tag cycling
hc keybind "$Mod-period" use_index +1 --skip-visible
hc keybind "$Mod-comma"  use_index -1 --skip-visible

# Focus cycling
hc keybind "$Mod-BackSpace" cycle_monitor
hc keybind "$Mod-Tab" cycle_all +1
hc keybind "$Mod-Shift-Tab" cycle_all -1
hc keybind "$Mod-c" cycle
hc keybind "$Mod-i" jumpto urgent

# Avoid overriding Mod-Up/Down focus; use Page keys for stack cycle
hc keybind "$Mod-Page_Up" cycle -1
hc keybind "$Mod-Page_Down" cycle +1

# History restores a selection. The separate paste key still types the clipboard.
hc keybind "$Mod-Control-v" spawn "$HLWM_BIN/erm-menu" launch clipmenu

if exists xclip && exists xdotool; then
    hc keybind "$Mod-Shift-v" spawn "$HLWM_BIN/paste-clipboard.sh"
fi

# Notifications
hc keybind "$Mod-d" spawn dunstctl close
hc keybind "$Mod-apostrophe" spawn dunstctl history-pop
hc keybind "$Mod-Shift-apostrophe" spawn dunstctl history
hc keybind "$Mod-Control-Delete" spawn dunstctl close-all

# Type the selected password into the previously focused window.
hc keybind "$Mod-Shift-p" spawn "$HLWM_BIN/erm-menu" launch passmenu

# Audio
hc keybind XF86AudioRaiseVolume spawn pactl set-sink-volume @DEFAULT_SINK@ +5%
hc keybind XF86AudioLowerVolume spawn pactl set-sink-volume @DEFAULT_SINK@ -5%
hc keybind XF86AudioMute spawn pactl set-sink-mute @DEFAULT_SINK@ toggle
hc keybind XF86AudioMicMute spawn pactl set-source-mute @DEFAULT_SOURCE@ toggle

if exists pavucontrol-qt; then
    hc keybind "$Mod-XF86AudioRaiseVolume" spawn pavucontrol-qt
elif exists pavucontrol; then
    hc keybind "$Mod-XF86AudioRaiseVolume" spawn pavucontrol
fi

hc mousebind "$Mod-Button1" move
hc mousebind "$Mod-Button2" zoom
hc mousebind "$Mod-Button3" resize

# Alt fallback
hc mousebind Mod1-Button1 move
hc mousebind Mod1-Button3 resize

