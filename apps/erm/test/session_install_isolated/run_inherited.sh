#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir "$tmp/ebin" "$tmp/bin"
for command in Xorg xauth xdpyinfo herbstluftwm herbstclient systemctl loginctl dbus-update-activation-environment; do
    cp "$here/../dm_isolated/fake_command.py.fixture" "$tmp/bin/$command"
    chmod +x "$tmp/bin/$command"
done
export ERM_DM_TEST_ROOT="$tmp"
export PATH="$tmp/bin:$PATH"
"${ERLC:-erlc}" -Werror -Derm_isolated -o "$tmp/ebin" "$app/src"/erm_dm*.erl "$app/src/erm_display.erl" \
    "$app/src/erm_desktop.erl" "$here/erm_inherited_session_tests.erl"
"${ERL:-erl}" +S 2:2 -noshell -pa "$tmp/ebin" -eval '
case eunit:test(erm_inherited_session_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
