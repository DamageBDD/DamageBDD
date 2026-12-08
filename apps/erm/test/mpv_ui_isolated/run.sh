#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir "$tmp/ebin"
cp "$here/erm_mpv_ui_tests.erl.fixture" "$tmp/erm_mpv_ui_tests.erl"
cp "$here/erm_mpv_proc.erl.fixture" "$tmp/erm_mpv_proc.erl"
export ERM_MPV_UI_TEST_ROOT="$tmp"
export ERM_MPV_UI_RESOURCE_DIR="$app/priv/erm_mpv"
erlc -Werror -I "$app/include" -o "$tmp/ebin" "$app/src/gtknode4_backend.erl"
erlc -Werror -pa "$tmp/ebin" -I "$app/include" -o "$tmp/ebin" \
    "$app/src/erm_log.erl" "$app/src/gtknode4.erl" \
    "$app/src/gtknode4_fake.erl" "$app/src/gtknode4_sup.erl" \
    "$app/src/gtkgs.erl" "$app/src/gtkgs_motion.erl" \
    "$app/src/erm_mpv.erl" "$tmp/erm_mpv_proc.erl" \
    "$tmp/erm_mpv_ui_tests.erl"
erl +S 2:2 -noshell -pa "$tmp/ebin" -eval '
case eunit:test(erm_mpv_ui_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
