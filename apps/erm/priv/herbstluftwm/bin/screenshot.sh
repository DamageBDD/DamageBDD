#!/usr/bin/env bash
# Probe without starting a VM or accessing the display during WM reload.
set -eu
[[ $# -le 1 ]] || exit 64
mode=${1-region}
case $mode in region|window|full|--probe) ;; *) exit 64 ;; esac

ready() {
    local module
    for module in erm_shot erm_shot_x11 erm_shot_export erm_panel_x11_wire; do
        [[ -r $1/$module.beam ]] || return 1
    done
}

dir=$(readlink -f -- "$0")
dir=${dir%/*}
release=${ERM_DESKTOP_RELEASE:-} ebin=
if [[ -x $dir/erm-desktop ]]; then
    release=${dir%/*}
elif [[ -z $release ]]; then
    case $dir in
        */lib/erm-*/priv/herbstluftwm/bin)
            release=${dir%/lib/erm-*/priv/herbstluftwm/bin} ;;
        */apps/erm/priv/herbstluftwm/bin)
            ebin=${dir%/apps/erm/priv/herbstluftwm/bin}/_build/default/lib/erm/ebin ;;
        */lib/erm/priv/herbstluftwm/bin)
            ebin=${dir%/priv/herbstluftwm/bin}/ebin ;;
    esac
fi

umask 077
ulimit -c 0
if [[ -n $ebin ]] && ready "$ebin" && command -v erl >/dev/null; then
    if [[ $mode == --probe ]]; then echo erm; exit 0; fi
    unset ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ERL_LIBS
    export ERL_CRASH_DUMP=/dev/null ERL_EPMD_ADDRESS=127.0.0.1
    exec erl +S 2:2 +A 1 -boot no_dot_erlang -pa "$ebin" -noshell -noinput -s erm_shot main -extra "$mode"
fi
release=${release:-/opt/erm-user}
dirs=("$release"/lib/erm-*/ebin)
if [[ -x $release/bin/erm-desktop && ${#dirs[@]} == 1 ]] && ready "${dirs[0]}"; then
    if [[ $mode == --probe ]]; then echo erm; exit 0; fi
    exec "$release/bin/erm-desktop" shot "$mode"
fi

# Only fall back before a region editor starts. Never capture on cancel/error.
if [[ $mode == region || $mode == --probe ]]; then
    if command -v flameshot >/dev/null; then
        if [[ $mode == --probe ]]; then echo flameshot; exit 0; fi
        exec flameshot gui
    elif command -v maim >/dev/null; then
        if [[ $mode == --probe ]]; then echo maim; exit 0; fi
        pictures=${XDG_PICTURES_DIR:-$HOME/Pictures}
        mkdir -p -- "$pictures"
        exec maim -s "$pictures/screenshot-$(date +%F-%H%M%S-%N).png"
    fi
fi
[[ $mode == --probe ]] || echo 'Build ERM Shot to use this capture mode.' >&2
exit 69
