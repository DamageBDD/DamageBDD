#!/bin/sh
set -eu
MUSIC_REV_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
MUSIC_REV_TMP=$(mktemp -d)
export MUSIC_REV_APP MUSIC_REV_TMP
trap 'rm -rf "$MUSIC_REV_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("MUSIC_REV_APP"), Tmp=os:getenv("MUSIC_REV_TMP"),
 Files=[filename:join([App,"src",N++".erl"])||N<-["playlist","media_scan","erm_dj_match"]]++
   [filename:join(App,"test/music_revision_isolated/erm_music_revision_tests.erl")],
 Results=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,
    {i,filename:join(App,"include")},{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
   false->io:format("~p~n",[Results]),halt(1);true->ok end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_music_revision_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
