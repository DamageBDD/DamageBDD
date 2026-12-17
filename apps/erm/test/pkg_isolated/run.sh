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
    Path = filename:join(filename:dirname(os:getenv("ERL_CRASH_DUMP")), "erm.log"),
    ok = application:set_env(erm,log_file,Path),
    ok = erm_log:ensure_handler(),
    logger:warning("package-log-probe", [], #{domain => [erm, packages]}),
    logger:warning("foreign-log-probe", [], #{domain => [other]}),
    ok = logger_std_h:filesync(erm_file),
    {ok,Log} = file:read_file(Path),
    {_,_} = binary:match(Log, <<"package-log-probe">>),
    nomatch = binary:match(Log, <<"foreign-log-probe">>),
    case eunit:test(erm_pkg_ui_tests,[verbose]) of ok -> halt(0); _ -> halt(1) end.'
