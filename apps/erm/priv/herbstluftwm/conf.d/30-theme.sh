hc attr theme.reset 1
hc attr theme.tiling.reset 1
hc attr theme.floating.reset 1

case "$PLATFORM" in
    surface)
        TITLE_FONT='Noto Sans:size=18:bold'
        TITLE_HEIGHT=48
        TITLE_DEPTH=16
        BORDER_WIDTH=7
        FLOAT_BORDER_WIDTH=8
        INNER_WIDTH=2
        OUTER_WIDTH=2
        DECOR_PAD=7
        FRAME_BORDER_WIDTH=7
        FRAME_GAP=16
        WINDOW_GAP=10
        FRAME_PADDING=8
        SHOW_FRAMES='all'
        SMART_FRAMES='off'
        SMART_WINDOWS='off'
        ;;
    pinephone)
        TITLE_FONT='Noto Sans:size=18:bold'
        TITLE_HEIGHT=54
        TITLE_DEPTH=18
        BORDER_WIDTH=8
        FLOAT_BORDER_WIDTH=9
        INNER_WIDTH=2
        OUTER_WIDTH=2
        DECOR_PAD=8
        FRAME_BORDER_WIDTH=8
        FRAME_GAP=14
        WINDOW_GAP=8
        FRAME_PADDING=8
        SHOW_FRAMES='all'
        SMART_FRAMES='off'
        SMART_WINDOWS='off'
        ;;
    *)
        TITLE_FONT='Noto Sans:size=10:bold'
        TITLE_HEIGHT=24
        TITLE_DEPTH=7
        BORDER_WIDTH=2
        FLOAT_BORDER_WIDTH=3
        INNER_WIDTH=1
        OUTER_WIDTH=1
        DECOR_PAD=1
        FRAME_BORDER_WIDTH=2
        FRAME_GAP=8
        WINDOW_GAP=4
        FRAME_PADDING=3
        SHOW_FRAMES='focused_if_multiple'
        SMART_FRAMES='hide_gaps'
        SMART_WINDOWS='off'
        ;;
esac

# Title and decoration dimensions
hc attr theme.title_font "$TITLE_FONT"
hc attr theme.title_height "$TITLE_HEIGHT"
hc attr theme.title_depth "$TITLE_DEPTH"
hc attr theme.title_align center
hc attr theme.title_when always

hc attr theme.border_width "$BORDER_WIDTH"
hc attr theme.inner_width "$INNER_WIDTH"
hc attr theme.outer_width "$OUTER_WIDTH"
hc attr theme.floating.border_width "$FLOAT_BORDER_WIDTH"
hc set frame_border_width "$FRAME_BORDER_WIDTH"

hc attr theme.padding_top "$DECOR_PAD"
hc attr theme.padding_bottom "$DECOR_PAD"
hc attr theme.padding_left "$DECOR_PAD"
hc attr theme.padding_right "$DECOR_PAD"

# Active: calmer green, less radioactive
hc attr theme.active.color '#2F551Bdd'
hc attr theme.active.title_color '#F4F7F2'
hc attr theme.active.inner_color '#7FA35A'
hc attr theme.active.outer_color '#141A12'

hc attr theme.active.tab_color '#2F551Bdd'
hc attr theme.active.tab_title_color '#FFFFFF'
hc attr theme.active.tab_outer_color '#7FA35A'
hc attr theme.active.tab_outer_width 1

# Normal: cleaner graphite desktop
hc attr theme.normal.color '#262B31dd'
hc attr theme.normal.title_color '#D7DDE4'
hc attr theme.normal.inner_color '#4E5966'
hc attr theme.normal.outer_color '#111418'
hc attr theme.normal.background_color '#111418'

# Urgent: keep purple alert, but cleaner
hc attr theme.urgent.color '#6D2EA8dd'
hc attr theme.urgent.title_color '#FFFFFF'
hc attr theme.urgent.inner_color '#B28BE0'
hc attr theme.urgent.outer_color '#24152F'

# Tabs
hc attr theme.tab_color '#1B1F24dd'
hc attr theme.tab_title_color '#BFC8D2'
hc attr theme.tab_outer_color '#111418'
hc attr theme.tab_outer_width 1


hc attr theme.normal.tab_color '#262B31dd'
hc attr theme.normal.tab_title_color '#D7DDE4'

# Frame decorations
hc set frame_border_active_color '#8FB96B'
hc set frame_border_normal_color '#2E3740'
hc set frame_border_inner_color '#111418'
hc set frame_bg_active_color '#141714'
hc set frame_bg_normal_color '#111418'
hc set frame_bg_transparent off
hc set frame_transparent_width 0

hc set frame_gap "$FRAME_GAP"
hc set window_gap "$WINDOW_GAP"
hc set frame_padding "$FRAME_PADDING"
hc set show_frame_decorations "$SHOW_FRAMES"
hc set smart_frame_surroundings "$SMART_FRAMES"
hc set smart_window_surroundings "$SMART_WINDOWS"

