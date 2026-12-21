#!/bin/sh
set -eu
ERM_NATIVE_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ERM_NATIVE_TMP=$(mktemp -d)
export ERM_NATIVE_APP ERM_NATIVE_TMP
trap 'rm -rf "$ERM_NATIVE_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell ${JSX_EBIN:+-pa "$JSX_EBIN"} -eval '
 App=os:getenv("ERM_NATIVE_APP"), Tmp=os:getenv("ERM_NATIVE_TMP"),
 Ecai=filename:join(filename:dirname(App),"ecai"),
 Files=[filename:join([App,"src",N++".erl"]) || N <-
   ["erm_music_index","erm_music_index_data","erm_dj_match","erm_dj","erm_dj_media",
    "erm_dj_http","erm_dj_ektoplazm","erm_dj_policy","erm_dj_ranker","erm_dj_engine",
    "playlist","media_scan"]] ++
   [filename:join([Ecai,"src",N++".erl"]) || N <-
   ["ecai_music_index","ecai_terms","ecai_tokenizer","ecai_private_policy",
    "ecai_private_store","ecai_disk_segment","ecai_disk_docstore",
    "ecai_disk_manifest","ecai_text_query"]] ++
   [filename:join(App,"test/music_index_ecai_isolated/erm_music_index_ecai_tests.erl")],
 Results=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,
   {i,filename:join(App,"include")},{outdir,Tmp}]) || F <- Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
   true -> ok; false -> io:format("~p~n",[Results]),halt(1) end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_music_index_ecai_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
