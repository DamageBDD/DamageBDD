#!/bin/sh
# Exercise the real Cowboy listener without starting ERM's desktop or player.
# Dependencies must already be built (normally by rebar3 compile).
# ERL selects an OTP runtime. ERL_LIBS or ERM_SUBSONIC_CODE_PATHS (colon-separated
# ebin paths) may supply Cowboy, cowlib, Ranch and JSX outside the repository.
# EUnit and xmerl are needed by the protocol unit tests only.
set -eu
ERM_SUBSONIC_APP_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ERM_SUBSONIC_TEST_DIR=$(mktemp -d)
export ERM_SUBSONIC_APP_ROOT ERM_SUBSONIC_TEST_DIR
trap 'rm -rf "$ERM_SUBSONIC_TEST_DIR"' EXIT INT TERM

"${ERL:-erl}" -noshell -eval '
App=os:getenv("ERM_SUBSONIC_APP_ROOT"), Tmp=os:getenv("ERM_SUBSONIC_TEST_DIR"),
Repo=filename:dirname(filename:dirname(App)),
Extra=case os:getenv("ERM_SUBSONIC_CODE_PATHS") of false->[]; S->string:lexemes(S, ":") end,
Paths=Extra++filelib:wildcard(filename:join([Repo,"_build","*","lib","*","ebin"])),
[code:add_patha(P)||P<-Paths],
case [M||M<-[cowboy,cow_qs,ranch,jsx,eunit,xmerl_scan],code:which(M)=:=non_existing] of
 []->ok;
 Missing->io:format("Missing built dependencies: ~p. Run rebar3 compile or set ERL_LIBS / ERM_SUBSONIC_CODE_PATHS.~n",[Missing]),halt(1)
end,
Source=filelib:wildcard(filename:join([App,"src","erm_subsonic*.erl"])),
Tests=filelib:wildcard(filename:join([App,"test","erm_subsonic*_tests.erl"])),
Fixture=filename:join([App,"test","subsonic_isolated","erm_subsonic_fixture.erl"]),
case Source of []->io:format("Subsonic sources not found~n"),halt(1);_->ok end,
Options=[warnings_as_errors,return_errors,return_warnings,{d,list_to_atom("TEST")},
         {i,filename:join(App,"include")},{outdir,Tmp}],
Results=[compile:file(F,Options)||F<-Source++Tests++[Fixture]],
case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
 true->ok;
 false->io:format("~p~n",[Results]),halt(1)
end,
true=code:add_patha(Tmp),
Modules=[list_to_atom(filename:basename(F,".erl"))||F<-Tests],
case eunit:test(Modules,[verbose]) of ok->ok;_->halt(1) end,
RuntimePaths=lists:usort([Tmp|[filename:dirname(code:which(M))||M<-[cowboy,cow_qs,ranch,jsx]]]),
ok=file:write_file(filename:join(Tmp,"runtime.paths"),[[P,"\n"]||P<-RuntimePaths]),
halt(0).'

"${PYTHON:-python3}" "$ERM_SUBSONIC_APP_ROOT/test/subsonic_isolated/test_http.py"
