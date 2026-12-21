#!/bin/sh
set -eu
DJ_SCAN_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
DJ_SCAN_TMP=$(mktemp -d)
export DJ_SCAN_APP DJ_SCAN_TMP
trap 'rm -rf "$DJ_SCAN_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("DJ_SCAN_APP"), Tmp=os:getenv("DJ_SCAN_TMP"),
 Files=[filename:join([App,"src",N++".erl"])||N<-["playlist","media_scan","erm_dj_match"]]++
   [filename:join(App,"test/dj_scan_isolated/erm_dj_scan_tests.erl")],
 Results=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,
    {i,filename:join(App,"include")},{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
   false->io:format("~p~n",[Results]),halt(1);true->ok end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_dj_scan_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
