#!/bin/sh
set -eu
DJ_MATCH_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
DJ_MATCH_TMP=$(mktemp -d)
export DJ_MATCH_APP DJ_MATCH_TMP
trap 'rm -rf "$DJ_MATCH_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell ${JSX_EBIN:+-pa "$JSX_EBIN"} -eval '
 App=os:getenv("DJ_MATCH_APP"), Tmp=os:getenv("DJ_MATCH_TMP"),
 Files=[filename:join([App,"src",N++".erl"])||N<-
   ["erm_dj_match","erm_dj","erm_dj_media","erm_dj_http","erm_dj_ektoplazm","erm_dj_policy","erm_dj_ranker","erm_dj_engine","playlist","media_scan"]]++
   [filename:join(App,"test/dj_matching_isolated/erm_dj_match_tests.erl")],
 R=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,
    {i,filename:join(App,"include")},{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,R) of
   false->io:format("~p~n",[R]),halt(1);true->ok end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_dj_match_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
