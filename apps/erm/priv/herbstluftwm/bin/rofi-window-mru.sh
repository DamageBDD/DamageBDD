#!/usr/bin/env bash
# Actual focus history for herbstluftwm, across all tags and monitors.
# State lives on WM objects: it survives reloads and disappears with clients.

hc() { herbstclient "$@"; }

remember_window() {
    local wid="$1" class
    [[ "$wid" =~ ^0x[0-9a-fA-F]+$ && "$wid" != 0x0 ]] || return 0
    class=$(hc get_attr "clients.$wid.class" 2>/dev/null) || return 0
    [[ "${class,,}" != rofi ]] || return 0
    # A single WM command keeps increments atomic, including menu startup.
    hc chain \
        , try new_attr uint clients.my_rofi_mru_counter 0 \
        , set_attr clients.my_rofi_mru_counter +=1 \
        , try new_attr uint "clients.$wid.my_rofi_mru" 0 \
        , substitute MRU clients.my_rofi_mru_counter \
            set_attr "clients.$wid.my_rofi_mru" MRU >/dev/null 2>&1
}

if [[ "${1:-}" == --watch ]]; then
    # Reload stops the old listener; this lock also prevents duplicates.
    umask 077
    state_dir="${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}}/herbstluftwm"
    mkdir -p "$state_dir" || exit 1
    display_key="${DISPLAY:-default}"
    display_key="${display_key//[^a-zA-Z0-9_.-]/_}"
    exec 9>"$state_dir/rofi-mru-$display_key.lock"
    flock -w 5 9 || exit 0

    coproc HOOKS { exec herbstclient --idle --hook-ready-text mru_ready \
        '^(focus_changed|reload)$'; }
    hook_pid=$HOOKS_PID
    hook_fd=${HOOKS[0]}
    cleanup() {
        kill "$hook_pid" 2>/dev/null || true
        wait "$hook_pid" 2>/dev/null || true
    }
    trap cleanup EXIT
    trap 'exit 0' HUP INT TERM
    while IFS=$'\t' read -r event wid rest <&"$hook_fd"; do
        case "$event" in
            mru_ready)
                remember_window "$(hc get_attr clients.focus.winid 2>/dev/null)"
                ;;
            focus_changed) remember_window "$wid" ;;
            reload) break ;;
        esac
    done
    exit 0
fi

# Include the current window even if focus changed just before opening Rofi.
current=$(hc get_attr clients.focus.winid 2>/dev/null)
remember_window "$current"

window_rows() {
    local object wid rank tag class title active
    # Enumerate the client object tree, not just the currently visible tag.
    while IFS= read -r object; do
        wid=${object#clients.}
        [[ "$wid" =~ ^0x[0-9a-fA-F]+$ ]] || continue
        class=$(hc get_attr "$object.class" 2>/dev/null) || continue
        [[ "${class,,}" != rofi ]] || continue
        rank=$(hc get_attr "$object.my_rofi_mru" 2>/dev/null) || rank=0
        tag=$(hc get_attr "$object.tag" 2>/dev/null) || continue
        title=$(hc get_attr "$object.title" 2>/dev/null) || continue
        # Titles are display data only; keep each client on one menu row.
        class=${class//[$'\t\r\n']/ }
        tag=${tag//[$'\t\r\n']/ }
        title=${title//[$'\t\r\n']/ }
        active=0
        [[ "$wid" == "$current" ]] && active=1
        printf '%s\t%s\t%s\t[%s]  %s  —  %s\n' \
            "$active" "$rank" "$wid" "$tag" "$class" "$title"
    done < <(hc foreach C clients. --filter-name='0x[0-9a-fA-F]+' echo C)
}

mapfile -t rows < <(window_rows | LC_ALL=C sort -s -t $'\t' -k1,1nr -k2,2nr | cut -f3-)
(( ${#rows[@]} )) || exit 0

# Return an index into this exact snapshot; identical titles remain distinct.
# -no-sort preserves recency while filtering. Escape never switches windows.
selection=$(printf '%s\n' "${rows[@]}" | rofi -dmenu -i -no-sort \
    -no-custom -no-markup-rows -format i -display-columns 2 \
    -p Windows -font "${1:-Noto Sans 14}") || exit 0
[[ "$selection" =~ ^[0-9]+$ ]] || exit 0
(( selection < ${#rows[@]} )) || exit 0
wid=${rows[selection]%%$'\t'*}
hc jumpto "$wid"
