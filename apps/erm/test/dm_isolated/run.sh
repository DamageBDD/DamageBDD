#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir "$tmp/ebin" "$tmp/bin"
cp "$here/erm_dm_tests.erl.fixture" "$tmp/erm_dm_tests.erl"
cp "$here/erm_dm_users.erl.fixture" "$tmp/erm_dm_users.erl"
cp "$here/erm_dm_switch.erl.fixture" "$tmp/erm_dm_switch.erl"
cp "$here/gtkgs.erl.fixture" "$tmp/gtkgs.erl"
cp "$here/auth_helper.py.fixture" "$tmp/bin/auth-helper"
chmod +x "$tmp/bin/auth-helper"
for command in Xorg xauth xdpyinfo herbstluftwm herbstclient systemctl loginctl dbus-update-activation-environment; do
    cp "$here/fake_command.py.fixture" "$tmp/bin/$command"
    chmod +x "$tmp/bin/$command"
done
export ERM_DM_TEST_ROOT="$tmp"
export PATH="$tmp/bin:$PATH"
erlc -Werror -o "$tmp/ebin" \
    "$root/apps/erm/src"/erm_dm*.erl "$root/apps/erm/src/gtkgs_motion.erl" \
    "$tmp/erm_dm_tests.erl" "$tmp/erm_dm_users.erl" "$tmp/erm_dm_switch.erl" "$tmp/gtkgs.erl"
erl +S 2:2 -noshell -pa "$tmp/ebin" -eval '
case eunit:test(erm_dm_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end.'
