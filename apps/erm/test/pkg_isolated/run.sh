#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
export ERL_CRASH_DUMP="$out/erl_crash.dump"
cp test/pkg_isolated/damage_pkg_view.erl.fixture "$out/damage_pkg_view.erl"
cp test/pkg_isolated/erm_pkg_ui_tests.erl.fixture "$out/erm_pkg_ui_tests.erl"
erlc -Werror -o "$out" src/gtknode4_backend.erl
erlc -Werror -pa "$out" -o "$out" src/erm_log.erl src/gtknode4.erl src/gtknode4_fake.erl \
    src/gtknode4_sup.erl src/gtkgs.erl src/gtkgs_motion.erl test/erm_games_ui_fake.erl \
    src/erm_pkg_ui.erl "$out/damage_pkg_view.erl" "$out/erm_pkg_ui_tests.erl"
erl +S 2:2 -noshell -pa "$out" -eval '
    application:set_env(erm,log_to_file,false),
    case eunit:test(erm_pkg_ui_tests,[verbose]) of ok -> halt(0); _ -> halt(1) end.'
