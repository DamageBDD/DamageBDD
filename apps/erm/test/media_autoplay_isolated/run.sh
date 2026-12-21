#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
ERM_AUTOPLAY_TMP=$(mktemp -d)
export ERM_AUTOPLAY_TMP
trap 'rm -rf "$ERM_AUTOPLAY_TMP"' EXIT HUP INT TERM
cp "$here/playlist.erl.fixture" "$ERM_AUTOPLAY_TMP/playlist.erl"
cp "$here/erm_mpv_proc.erl.fixture" "$ERM_AUTOPLAY_TMP/erm_mpv_proc.erl"
erlc -Werror -Derm_isolated -I "$app/include" -o "$ERM_AUTOPLAY_TMP" \
    "$app/src/erm_media_autoplay.erl" "$app/src/erm_dj_media.erl" "$here/erm_media_autoplay_tests.erl" \
    "$ERM_AUTOPLAY_TMP/playlist.erl" "$ERM_AUTOPLAY_TMP/erm_mpv_proc.erl"
erl -noshell -pa "$ERM_AUTOPLAY_TMP" -eval \
    'case eunit:test(erm_media_autoplay_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
