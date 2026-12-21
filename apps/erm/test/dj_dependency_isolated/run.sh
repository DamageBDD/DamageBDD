#!/bin/sh
set -eu
DJ_DEP_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
DJ_DEP_TMP=$(mktemp -d)
export DJ_DEP_APP DJ_DEP_TMP
trap 'rm -rf "$DJ_DEP_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("DJ_DEP_APP"),Tmp=os:getenv("DJ_DEP_TMP"),
 case os:getenv("JSX_EBIN") of false->ok; Ebin->true=code:add_patha(Ebin) end,
 case code:which(jsx) of non_existing->io:format("Real JSX is required; add its ebin path to ERL_FLAGS.~n"),halt(1);_->ok end,
 %% Copy only JSX beams before removing any optional ECAI code paths. This
 %% guarantees the missing-dependency cases even in an umbrella developer VM.
 JSXDir=filename:dirname(code:which(jsx)),
 [ {ok,_}=file:copy(P,filename:join(Tmp,filename:basename(P))) || P<-filelib:wildcard(filename:join(JSXDir,"jsx*.beam")) ],
 [code:del_path(P)||P<-code:get_path(),
    filelib:is_regular(filename:join(P,"ecai_dj_package.beam")) orelse
    filelib:is_regular(filename:join(P,"ecai_music_recommender.beam"))],
 Files=[filename:join([App,"src",N++".erl"])||N<-
    ["erm_dj","erm_dj_policy","erm_dj_ranker","erm_dj_engine","erm_dj_media","erm_dj_http","erm_dj_ektoplazm"]]++
    [filename:join(App,"test/dj_dependency_isolated/erm_dj_dependency_tests.erl")],
 Results=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
    true->ok;false->io:format("~p~n",[Results]),halt(1) end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_dj_dependency_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
