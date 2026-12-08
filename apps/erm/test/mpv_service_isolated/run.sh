#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir "$tmp/ebin"
cp "$here/erm_mpv_service_tests.erl.fixture" "$tmp/erm_mpv_service_tests.erl"
cp "$here/erm_dm_ops.erl.fixture" "$tmp/erm_dm_ops.erl"
erlc -Werror -I "$app/include" -o "$tmp/ebin" \
    "$app/src/erm_mpv_service.erl" "$app/src/erm_mpv_proc.erl" \
    "$tmp/erm_dm_ops.erl" "$tmp/erm_mpv_service_tests.erl"
erl +S 2:2 -noshell -pa "$tmp/ebin" -eval '
case eunit:test(erm_mpv_service_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
