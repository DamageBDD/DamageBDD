#!/bin/sh
set -eu
MUSIC_INDEX_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
MUSIC_INDEX_TMP=$(mktemp -d)
export MUSIC_INDEX_APP MUSIC_INDEX_TMP
trap 'rm -rf "$MUSIC_INDEX_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("MUSIC_INDEX_APP"), Tmp=os:getenv("MUSIC_INDEX_TMP"),
 Files=[filename:join([App,"src",N++".erl"])||N<-["erm_music_index_data","erm_dj_match"]]++
 [filename:join(App,"test/music_index_data_isolated/erm_music_index_data_tests.erl")],
 R=[compile:file(F,[warnings_as_errors,return_errors,return_warnings,
      {i,filename:join(App,"include")},{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,R) of
   false->io:format("~p~n",[R]),halt(1);true->ok end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_music_index_data_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
