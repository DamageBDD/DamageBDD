#!/bin/sh
# No change to the checkout, installed release or live desktop.
set -eu
base=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/erm/ebin"
ln -s "$base/priv" "$tmp/erm/priv"
out=$tmp/erm/ebin
cd "$base"
set_mode=tests
case "$#" in
    0) ;;
    1) case "$1" in preview|tests) set_mode=$1 ;; *) exit 64 ;; esac ;;
    *) exit 64 ;;
esac
if [ "$set_mode" = preview ]; then
    erlc -Werror -o "$out" src/erm_desk.erl src/erm_desk_weather.erl src/erm_menu_exec.erl \
        src/erm_dm_ops.erl src/erm_panel_x11_wire.erl
    export ERM_DESK_PATH="$PATH"
    erl +S 2:2 +A 1 -boot no_dot_erlang -noshell -noinput -pa "$out" -s erm_desk main -extra preview
    exit
fi
erlc -DTEST -Werror -o "$out" src/erm_desk.erl src/erm_desk_weather.erl test/desk/erm_desk*_tests.erl
TMPDIR=$tmp erl +S 2:2 +A 1 -boot no_dot_erlang -noshell -noinput -pa "$out" -eval '
    case eunit:test([erm_desk_tests,erm_desk_weather_tests],[verbose]) of
        ok -> halt(); _ -> halt(1)
    end.'
/usr/bin/python3 -B -m unittest discover -s test/desk -v
