#!/usr/bin/env bash
MON=${1:-0}; TAG=${2:-1}; NAME=${3:-term}
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
"$HERE/focus-tag.sh" "$MON" "$TAG" || exit 1
# One IPC/process for all titles, exact title equality (term1 != term10).
# X11 titles containing newlines are deliberately not reused by this helper.
while IFS= read -r row; do
    wid=${row%%[[:space:]]*}
    title=${row#"$wid"}; title=${title#"${title%%[![:space:]]*}"}
    if [[ $wid =~ ^0x[[:xdigit:]]+$ && $title == "$NAME" ]]; then
        exec herbstclient jumpto "$wid"
    fi
done < <(herbstclient list_clients --tag="$TAG" --title 2>/dev/null)
exec "$HERE/term.sh" "$NAME"
