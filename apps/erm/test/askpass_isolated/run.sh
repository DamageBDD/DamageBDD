#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
src="$here/../../src"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
erlc -Werror -o "$tmp" "$src/gtknode4_backend.erl"
erlc -Werror -pa "$tmp" -o "$tmp" \
    "$src/erm_log.erl" "$src/gtknode4.erl" "$src/gtknode4_fake.erl" \
    "$src/gtknode4_sup.erl" "$src/gtkgs.erl" "$src/erm_gtk_session.erl" \
    "$src/erm_askpass.erl" "$here/erm_askpass_tests.erl"
erl +S 2:2 -noshell -pa "$tmp" -eval '
case eunit:test(erm_askpass_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
