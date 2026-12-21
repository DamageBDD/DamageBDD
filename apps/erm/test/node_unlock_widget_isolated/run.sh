#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
src="$here/../../src"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
cp "$here/erm_node_unlock_client.erl.fixture" "$tmp/erm_node_unlock_client.erl"
erlc -Werror -o "$tmp" "$src/gtknode4_backend.erl"
erlc -Werror -Derm_isolated -pa "$tmp" -o "$tmp" \
    "$src/erm_log.erl" "$src/gtknode4.erl" "$src/gtknode4_fake.erl" \
    "$src/gtknode4_sup.erl" "$src/gtkgs.erl" "$src/erm_node_unlock.erl" \
    "$tmp/erm_node_unlock_client.erl" "$here/erm_node_unlock_widget_tests.erl"
erl +S 2:2 -noshell -pa "$tmp" -eval '
case eunit:test(erm_node_unlock_widget_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
