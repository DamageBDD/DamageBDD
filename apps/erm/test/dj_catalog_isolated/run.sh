#!/bin/sh
set -eu
DJ_CATALOG_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
DJ_CATALOG_TMP=$(mktemp -d)
export DJ_CATALOG_APP DJ_CATALOG_TMP
trap 'rm -rf "$DJ_CATALOG_TMP"' EXIT INT TERM
"${ERL:-erl}" -noshell ${JSX_EBIN:+-pa "$JSX_EBIN"} -eval '
 App=os:getenv("DJ_CATALOG_APP"), Tmp=os:getenv("DJ_CATALOG_TMP"),
 Test=filename:join(App,"test/dj_catalog_isolated"),
 Mods=[erm_music_index,erm_music_index_data,erm_dj_car,erm_dj_disk,erm_dj_starter,erm_dj_catalog,erm_dj_ipfs,erm_dj_media,erm_dj_http,erm_dj_ektoplazm,
       erm_dj,erm_dj_intent,erm_dj_engine,erm_dj_ranker,erm_dj_match,erm_dj_policy,erm_dj_session,
       erm_subsonic_media,playlist,media_scan],
 BackendSuites=[erm_dj_car_tests,erm_dj_starter_tests,erm_dj_disk_tests,erm_dj_catalog_media_tests,erm_dj_ipfs_tests,erm_dj_ektoplazm_tests],
 Suites=[erm_dj_catalog_tests,erm_dj_catalog_playback_tests,erm_dj_catalog_starter_tests|BackendSuites],
 Player=filename:join(Tmp,"erm_mpv_proc.erl"),
 {ok,_}=file:copy(filename:join(Test,"erm_mpv_proc.erl.fixture"),Player),
 Files=[filename:join([App,"src",atom_to_list(M)++".erl"]) || M<-Mods] ++
       [filename:join([App,"test",atom_to_list(M)++".erl"]) || M<-BackendSuites] ++ [Player] ++
       filelib:wildcard(filename:join(Test,"*.erl")),
 Results=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,{d,list_to_atom("TEST")},
                          {i,filename:join(App,"include")},{outdir,Tmp}]) || F<-Files],
 case [R || R<-Results,element(1,R)=/=ok] of
     [] -> ok; Errors -> io:format("~p~n",[Errors]), halt(1)
 end,
 true=code:add_patha(Tmp),ok=file:set_cwd(filename:join(App,"../..")),
 Selected=case os:getenv("ERM_ISOLATED_MODULE") of
    false -> Suites;
    Name -> [Only]=[M || M<-Suites,atom_to_list(M)=:=Name], [Only]
 end,
 case eunit:test(Selected,[verbose]) of ok->halt(0);_->halt(1) end.'
