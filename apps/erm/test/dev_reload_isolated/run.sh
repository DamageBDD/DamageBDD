#!/bin/sh
# Isolated source-reload regressions. Never run against an operator VM.
set -eu
ERM_RELOAD_TEST_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
ERM_RELOAD_TEST_TMP=$(mktemp -d)
export ERM_RELOAD_TEST_ROOT ERM_RELOAD_TEST_TMP
export XDG_CONFIG_HOME="$ERM_RELOAD_TEST_TMP/config" ECAI_LOCATE_HOME="$ERM_RELOAD_TEST_TMP/locate"
export ERM_USER_SERVICE=1
trap 'rm -rf "$ERM_RELOAD_TEST_TMP"' EXIT HUP INT TERM
unset ERL_AFLAGS ERL_FLAGS ERL_ZFLAGS ERL_LIBS ERL_COMPILER_OPTIONS
cp "$ERM_RELOAD_TEST_ROOT/apps/erm/test/dev_reload_isolated/erm_reload_test_sup.erl.fixture" "$ERM_RELOAD_TEST_TMP/erm_reload_test_sup.erl"
cp "$ERM_RELOAD_TEST_ROOT/apps/erm/test/dev_reload_isolated/erm_share.erl.fixture" "$ERM_RELOAD_TEST_TMP/erm_share.erl"
cp "$ERM_RELOAD_TEST_ROOT/apps/erm/test/dev_reload_isolated/erm_sup.erl.fixture" "$ERM_RELOAD_TEST_TMP/erm_sup.erl"
"${ERL:-erl}" +S 4:4 -boot start_clean -noshell -noinput -eval '
 Root=os:getenv("ERM_RELOAD_TEST_ROOT"),Tmp=os:getenv("ERM_RELOAD_TEST_TMP"),
 Files=[filename:join([Root,"apps","damage","src",N++".erl"])||N<-
   ["damage_reload_config","damage_reload_build","damage_reload"]]++
   [filename:join([Root,"apps","erm","src","erm_dev_reload.erl"]),
    filename:join([Root,"apps","erm","src","erm_locate_schedule.erl"]),
    filename:join([Root,"apps","erm","src","erm_locate_watch.erl"]),
    filename:join([Root,"apps","erm","src","erm_subsonic.erl"]),
    filename:join([Root,"apps","erm","src","erm_optional_services.erl"]),
    filename:join(Tmp,"erm_reload_test_sup.erl"),filename:join(Tmp,"erm_share.erl"),filename:join(Tmp,"erm_sup.erl"),
    filename:join([Root,"apps","erm","test","dev_reload_isolated","erm_dev_reload_tests.erl"])],
 Results=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
   true->ok;false->io:format("~p~n",[Results]),halt(1) end,
 true=code:add_patha(Tmp),ok=file:set_cwd(Tmp),
 {ok,_}=application:ensure_all_started(crypto),
 {ok,_}=application:ensure_all_started(compiler),
 case eunit:test(erm_dev_reload_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
