#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
for module in erm_user_bridge damage_node_unlock; do
    cp "$here/$module.erl.fixture" "$tmp/$module.erl"
done
erlc -Werror -Derm_isolated -o "$tmp" "$tmp"/*.erl "$here"/../../src/erm_node_unlock_client.erl "$here"/erm_node_unlock_client_tests.erl
erl -noshell -pa "$tmp" -eval 'case eunit:test(erm_node_unlock_client_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
