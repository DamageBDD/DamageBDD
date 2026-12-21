#!/bin/sh
set -eu
ERM_DEFAULT_INDEX_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ERM_DEFAULT_INDEX_TMP=$(mktemp -d)
export ERM_DEFAULT_INDEX_APP ERM_DEFAULT_INDEX_TMP
trap 'rm -rf "$ERM_DEFAULT_INDEX_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("ERM_DEFAULT_INDEX_APP"), Tmp=os:getenv("ERM_DEFAULT_INDEX_TMP"),
 Files=[filename:join([App,"src",N++".erl"]) || N <-
   ["erm_music_index","erm_music_index_data","erm_dj_match","playlist","media_scan",
    "erm_sup","erm_voice_events","erm_tts","whisper_trigger_srv","erm_voice_settings","erm_tmux",
    "erm_cli_server","erm_dj_session"]] ++
   [filename:join(App,"test/default_music_index_isolated/erm_default_music_index_tests.erl")],
 Results=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,
   {i,filename:join(App,"include")},{outdir,Tmp}]) || F <- Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
   true -> ok; false -> io:format("~p~n",[Results]),halt(1) end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_default_music_index_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
