#!/usr/bin/env bash
# Named terminals preserve tmux sessions across WM/browser reloads. Attachment
# runs inside the terminal so a failed workspace still leaves a usable shell.
mode=workspace
MATCH_TAG=''
case ${1:-} in
    --plain) mode=plain; NAME=term ;;
    --attach) mode=attach; NAME=${2:-term} ;;
    --focus) mode=focus; MON=${2:-0}; MATCH_TAG=${3:-1}; NAME=${4:-term} ;;
    --exec-terminal)
        mode=exec; NAME=${2:-}
        [[ ${3:-} == -- && -n ${4:-} ]] || exit 2
        terminal=$4; shift 4; args=("$@") ;;
    *) NAME=${1:-term} ;;
esac
if [[ $mode == exec ]]; then
    # Match tmux_py:session_name/1 for the runtime's internal argv interface.
    [[ -n $NAME && ${#NAME} -le 200 && $NAME != *:* && $NAME != *.* ]] || {
        printf 'Invalid terminal name\n' >&2; exit 2;
    }
else
    [[ $NAME =~ ^[a-zA-Z0-9_-]+$ ]] || { printf 'Invalid terminal name\n' >&2; exit 2; }
fi

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
SELF="$HERE/${BASH_SOURCE[0]##*/}"
role_focus=0
case "$mode:${MON:-}" in focus:primary|focus:secondary) role_focus=1 ;; esac

wm_environment() {
    herbstclient getenv "$1" 2>/dev/null
}

read_attribute() {
    local value
    # Keep trailing newlines in valid internal workspace names. Strip only
    # herbstclient's output newline, not whitespace from the property itself.
    value=$(herbstclient get_attr "$1" 2>/dev/null && printf '\001') || return 69
    erm_attribute=${value%$'\001'}
    erm_attribute=${erm_attribute%$'\n'}
}

find_terminal() {
    local snapshot object class wid first=''
    # list_clients with no --tag still lists only the current tag. Iterate
    # the global client tree and omit mutable titles entirely.
    snapshot=$(herbstclient foreach C clients. \
        --filter-name='0x[0-9a-fA-F]+' echo C 2>/dev/null) || return 69
    while IFS= read -r object; do
        [[ $object =~ ^clients\.(0x[[:xdigit:]]+)$ ]] || continue
        wid=${BASH_REMATCH[1]}
        read_attribute "$object.class" || return 69
        class=$erm_attribute
        if [[ $class != "$NAME" ]]; then
            case ${class,,} in st|xterm|uxterm) ;; *) continue ;; esac
            read_attribute "$object.instance" || return 69
            [[ $erm_attribute == "$NAME" ]] || continue
        fi
        if [[ -n $MATCH_TAG ]]; then
            read_attribute "$object.tag" || return 69
            if [[ $erm_attribute == "$MATCH_TAG" ]]; then
                printf '%s\n' "$wid"
                return 0
            fi
        fi
        [[ -n $first ]] || first=$wid
    done <<< "$snapshot"
    [[ -n $first ]] || return 1
    printf '%s\n' "$first"
}

reuse_terminal() {
    local wid=$1
    # Role shortcuts show the client's live tag, including after a manual move.
    if (( role_focus )); then
        "$HERE/focus-tag.sh" "$MON" "$MATCH_TAG" "$wid"
        return $?
    fi
    # Background runtime ensure requests leave keyboard focus alone.
    if [[ $mode != exec ]]; then
        if [[ $mode == focus ]]; then
            read_attribute "clients.$wid.tag" || return 69
            if [[ $erm_attribute == "$MATCH_TAG" ]]; then
                if ! "$HERE/focus-tag.sh" "$MON" "$MATCH_TAG"; then
                    printf '%s\n' 'ERM: could not select the terminal monitor/tag; trying the existing terminal.' >&2
                fi
            fi
        fi
        herbstclient jumpto "$wid"
    fi
}

recovery_shell() {
    printf '\nERM workspace "%s" is not available.\n%s\n\n' "$NAME" "$1"
    printf '%s\n' \
        'This is a regular shell. Check the runtime with:' \
        '  systemctl --user status erm-user.service --no-pager -l' \
        '  journalctl --user -u erm-user.service -b -n 80 --no-pager' \
        'If your installed erm-user launcher supports it, also run:' \
        '  /opt/erm-user/bin/erm-user logs' \
        '' \
        'After the runtime is ready, attach from this shell with:'
    printf '  %q --attach %q\n\n' "$SELF" "$NAME"
    unset TMUX TMUX_PANE
    user_shell=${SHELL:-/bin/sh}
    [[ $user_shell == /* && -x $user_shell && ! -d $user_shell && $user_shell != "$SELF" ]] || user_shell=/bin/sh
    exec "$user_shell" -i
}

if [[ $mode == attach ]]; then
    # The WM receives refreshed endpoints after ERM restarts. Prefer these to
    # the environment captured when an existing terminal was first opened.
    socket=$(wm_environment ERM_TMUX_OUTER_SOCKET) || socket=''
    socket=${socket:-${ERM_TMUX_OUTER_SOCKET:-}}
    tmux_path=$(wm_environment ERM_TMUX_PATH) || tmux_path=''
    tmux_path=${tmux_path:-${ERM_TMUX_PATH:-tmux}}
    [[ -n $socket ]] || recovery_shell 'ERM has not published its outer tmux endpoint yet.'
    if [[ ! -S $socket || ! -O $socket || -L $socket ]]; then
        recovery_shell 'The outer tmux endpoint is unavailable or is not owned by this user.'
    fi
    if ! command -v -- "$tmux_path" >/dev/null 2>&1; then
        recovery_shell 'The configured tmux executable is unavailable.'
    fi
    unset TMUX TMUX_PANE
    if ! "$tmux_path" -N -S "$socket" has-session -t "=$NAME"; then
        recovery_shell 'The outer tmux server or the requested workspace is not ready.'
    fi
    if "$tmux_path" -N -S "$socket" attach-session -E -t "=$NAME"; then
        exit 0
    fi
    recovery_shell 'Attaching to the outer tmux workspace failed.'
fi

if [[ $mode != plain ]]; then
    if wid=$(find_terminal); then
        if reuse_terminal "$wid"; then
            exit 0
        fi
        if (( role_focus )) && read_attribute "clients.$wid.winid"; then
            # The terminal still exists; a failed role switch (e.g. a locked
            # monitor) is not a request to jump elsewhere or launch a duplicate.
            exit 1
        fi
        # It may have closed between the snapshot and jumpto. Query again
        # under the launch lock before choosing another window or spawning.
        printf 'ERM: could not focus the existing terminal; checking again.\n' >&2
    elif [[ $? != 1 ]]; then
        printf 'Cannot inspect ERM terminal windows on this display.\n' >&2
        exit 69
    fi
    command -v flock >/dev/null 2>&1 || {
        printf 'Opening named ERM terminals requires flock (util-linux).\n' >&2
        exit 69
    }
    command -v sha256sum >/dev/null 2>&1 || exit 69
    erm_previous_umask=$(umask)
    umask 077
    erm_lock_dir=${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/erm-term-$UID
    [[ ! -L $erm_lock_dir ]] && mkdir -p -m 700 -- "$erm_lock_dir" || exit 73
    [[ -d $erm_lock_dir && -O $erm_lock_dir && ! -L $erm_lock_dir ]] || exit 73
    chmod 700 -- "$erm_lock_dir" || exit 73
    erm_display_key=${DISPLAY:-unknown}
    # :0 and :0.0 address the same screen. Preserve other screen numbers.
    if [[ $erm_display_key =~ ^(.*:[0-9]+)(\.0)?$ ]]; then
        erm_display_key=${BASH_REMATCH[1]}
    fi
    erm_lock_key=$(printf '%s\0%s' "$erm_display_key" "$NAME" | sha256sum) || exit 73
    erm_lock_key=${erm_lock_key%% *}
    [[ $erm_lock_key =~ ^[0-9a-f]{64}$ ]] || exit 73
    erm_lock_file=$erm_lock_dir/$erm_lock_key.lock
    [[ ! -L $erm_lock_file && ( ! -e $erm_lock_file || ( -f $erm_lock_file && -O $erm_lock_file ) ) ]] || exit 73
    exec 9>"$erm_lock_file" || exit 73
    umask "$erm_previous_umask"
    if ! flock -w 3 9; then
        printf 'ERM terminal "%s" is already starting.\n' "$NAME" >&2
        exit 75
    fi
    # A concurrent hotkey/runtime launch may have published its window while
    # this process waited for the same lock.
    if wid=$(find_terminal); then
        exec 9>&-
        reuse_terminal "$wid"
        exit $?
    elif [[ $? != 1 ]]; then
        printf 'Cannot inspect ERM terminal windows on this display.\n' >&2
        exit 69
    fi
    if [[ $mode == focus ]]; then
        if ! "$HERE/focus-tag.sh" "$MON" "$MATCH_TAG"; then
            if (( role_focus )); then exit 1; fi
            printf '%s\n' 'ERM: could not select the terminal monitor/tag; opening on the current tag.' >&2
        fi
    fi
fi

if [[ $mode == exec ]]; then
    : # The runtime supplied the terminal and its complete argv.
elif command -v st >/dev/null 2>&1; then
    terminal=st
    FONT=${ERM_TERM_FONT:-Hack:pixelsize=15}
    args=(-f "$FONT" -T "$NAME" -t "$NAME" -c "$NAME" -n "$NAME")
elif command -v xterm >/dev/null 2>&1; then
    terminal=xterm
    args=(-fa "${ERM_TERM_FONT:-Hack}" -fs "${ERM_TERM_FONT_SIZE:-12}"
          -T "$NAME" -name "$NAME" -class "$NAME" -tn xterm-256color)
else
    printf '%s\n' 'Install st or xterm to open ERM terminals.' >&2
    exit 69
fi
if [[ $mode == plain ]]; then
    exec "$terminal" "${args[@]}"
fi
if [[ $mode != exec ]]; then
    # Resolve the WM's current endpoint inside the terminal even if this
    # shell predates publication. Never create an unrelated default server.
    args+=(-e "$SELF" --attach "$NAME")
fi

# Keep the launch lock until the WM sees the window. The child must not inherit
# it: tmux workspaces may outlive this graphical terminal and ERM itself.
"$terminal" "${args[@]}" 9>&- &
erm_terminal_pid=$!
stop_terminal() {
    kill -TERM "$erm_terminal_pid" 2>/dev/null || true
    wait "$erm_terminal_pid" 2>/dev/null || true
    exit "$1"
}
trap 'stop_terminal 129' HUP
trap 'stop_terminal 130' INT
trap 'stop_terminal 143' TERM
for ((erm_try=0; erm_try<30; erm_try++)); do
    if ! kill -0 "$erm_terminal_pid" 2>/dev/null; then
        exec 9>&-
        break
    fi
    if wid=$(find_terminal); then
        exec 9>&-
        if (( role_focus )); then
            reuse_terminal "$wid"
        fi
        break
    fi
    sleep 0.1
done
# If mapping takes longer, retaining the parent-only lock still prevents a
# second launch. A later request can focus the window as soon as it appears.
wait "$erm_terminal_pid"
erm_terminal_status=$?
exec 9>&-
exit "$erm_terminal_status"
