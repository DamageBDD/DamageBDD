#!/usr/bin/env bash
# Named terminals preserve tmux sessions across WM/browser reloads.
NAME=${1:-term}
[[ $NAME =~ ^[a-zA-Z0-9_-]+$ ]] || { printf 'Invalid terminal name\n' >&2; exit 2; }
if command -v st >/dev/null 2>&1; then
    terminal=st
    FONT=${ERM_TERM_FONT:-Hack:pixelsize=15}
    args=(-f "$FONT" -T "$NAME" -t "$NAME" -c "$NAME")
elif command -v xterm >/dev/null 2>&1; then
    terminal=xterm
    args=(-fa "${ERM_TERM_FONT:-Hack}" -fs "${ERM_TERM_FONT_SIZE:-12}"
          -T "$NAME" -name "$NAME" -class "$NAME")
else
    printf '%s\n' 'Install st or xterm to open ERM terminals.' >&2
    exit 69
fi
if [[ ${ERM_MANAGED_SESSION:-0} == 1 || -n ${ERM_TMUX_OUTER_SOCKET:-} ]]; then
    # ERM publishes the resolved endpoint after reconciling outer and inner
    # workspaces. Never create a second default/-L server from a desktop hotkey.
    socket=${ERM_TMUX_OUTER_SOCKET:-}
    if [[ -z $socket ]]; then
        socket=$(herbstclient getenv ERM_TMUX_OUTER_SOCKET 2>/dev/null) || socket=''
    fi
    if [[ -z $socket ]]; then
        printf '%s\n' 'ERM tmux workspaces are not ready; inspect erm_tmux:status().' >&2
        exit 1
    fi
    tmux_path=${ERM_TMUX_PATH:-tmux}
    if [[ ! -S $socket || ! -O $socket || -L $socket ]]; then
        printf '%s\n' 'ERM outer tmux endpoint is unavailable or not owned by this user.' >&2
        exit 1
    fi
    "$tmux_path" -N -S "$socket" has-session -t "=$NAME" || exit 1
    args+=(-e env -u TMUX -u TMUX_PANE "$tmux_path" -N -S "$socket" attach-session -E -t "=$NAME")
elif command -v tmux >/dev/null 2>&1; then
    args+=(-e tmux new-session -A -s "$NAME")
fi
exec "$terminal" "${args[@]}"
