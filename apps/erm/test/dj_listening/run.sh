#!/bin/sh
set -eu
DJ_LISTEN_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
DJ_LISTEN_TMP=$(mktemp -d)
export DJ_LISTEN_APP DJ_LISTEN_TMP
trap 'rm -rf "$DJ_LISTEN_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("DJ_LISTEN_APP"), Tmp=os:getenv("DJ_LISTEN_TMP"),
 Sources=["erm_dj_intent","erm_dj_voice","erm_dj_session","erm_mpv_proc","erm_sup","erm_voice_settings","whisper_trigger_srv","erm_voice","erm_voice_boundary",
          "erm_dj_artwork","erm_dj_beats","erm_dj_beat_clock","media_scan"],
 Tests=[erm_dj_intent_tests,erm_dj_voice_tests,erm_dj_mpv_tests,erm_dj_artwork_tests,
        erm_dj_beats_tests,erm_dj_beat_clock_tests],
 Files=[filename:join([App,"src",N++".erl"])||N<-Sources]++
       [filename:join([App,"test",atom_to_list(N)++".erl"])||N<-Tests],
 R=[compile:file(F,[warnings_as_errors,return_errors,return_warnings,{d,'"'"'TEST'"'"'},
                   {i,filename:join(App,"include")},{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,R) of
   false->io:format("~p~n",[R]),halt(1);true->ok end,
 true=code:add_patha(Tmp),
 case eunit:test(Tests,[verbose]) of ok->halt(0);_->halt(1) end.'
sh "$DJ_LISTEN_APP/test/dj_intent_isolated/run.sh"
sh "$DJ_LISTEN_APP/test/media_scan_isolated/run.sh"
sh "$DJ_LISTEN_APP/test/dj_scan_isolated/run.sh"
sh "$DJ_LISTEN_APP/test/media_autoplay_isolated/run.sh"
sh "$DJ_LISTEN_APP/test/dj_matching_isolated/run.sh"
sh "$DJ_LISTEN_APP/test/dj_session_isolated/run.sh"
"${ESCRIPT:-escript}" "$DJ_LISTEN_APP/test/dj_ui_isolated/run.escript"
