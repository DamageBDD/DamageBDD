#!/bin/sh
set -eu
ERM_SCAN_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ERM_SCAN_TMP=$(mktemp -d)
export ERM_SCAN_APP ERM_SCAN_TMP
trap 'rm -rf "$ERM_SCAN_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("ERM_SCAN_APP"), Tmp=os:getenv("ERM_SCAN_TMP"),
 Files=[filename:join(App,"src/media_scan.erl"),
        filename:join(App,"test/media_scan_isolated/media_scan_tests.erl")],
 R=[compile:file(F,[warnings_as_errors,return_errors,return_warnings,{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,R) of
   false->io:format("~p~n",[R]),halt(1);true->ok end,
 true=code:add_patha(Tmp),
 case eunit:test(media_scan_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
