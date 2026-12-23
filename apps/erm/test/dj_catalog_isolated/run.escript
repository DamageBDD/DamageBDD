#!/usr/bin/env escript
%%! +S 4:4 -noinput -start_epmd false
-mode(compile).

%% Run in a fresh VM so the fixture player and metadata source cannot
%% replace modules in the calling EUnit, desktop or Workbench process.
main(Args) ->
    Dir = filename:dirname(filename:absname(escript:script_name())),
    App = filename:dirname(filename:dirname(Dir)),
    case os:getenv("JSX_EBIN") of
        false -> ok;
        "" -> ok;
        Ebin -> true = code:add_patha(filename:absname(Ebin))
    end,
    Tmp = filename:join(filename:absname(os:getenv("TMPDIR","/tmp")),
                        "erm-dj-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))),
    ok = file:make_dir(Tmp),
    Result = try
        ok = file:change_mode(Tmp,8#700),
        run(Dir,App,Tmp,Args)
    after
        ok = file:del_dir_r(Tmp)
    end,
    case Result of ok -> ok; error -> halt(1) end.

run(Dir,App,Tmp,Args) ->
    Mods = [erm_music_index,erm_music_index_data,erm_dj_car,erm_dj_disk,erm_dj_starter,
            erm_dj_catalog,erm_dj_ipfs,erm_dj_media,erm_dj_http,erm_dj_ektoplazm,
            erm_dj,erm_dj_intent,erm_dj_engine,erm_dj_ranker,erm_dj_match,erm_dj_policy,
            erm_dj_session,erm_subsonic_media,playlist,media_scan],
    Backend = [erm_dj_car_tests,erm_dj_starter_tests,erm_dj_disk_tests,
               erm_dj_catalog_media_tests,erm_dj_ipfs_tests,erm_dj_ektoplazm_tests],
    Suites = [erm_dj_catalog_tests,erm_dj_catalog_playback_tests,erm_dj_catalog_starter_tests|Backend],
    Selected = select(Args,os:getenv("ERM_ISOLATED_MODULE"),Suites),
    Player = filename:join(Tmp,"erm_mpv_proc.erl"),
    {ok,_} = file:copy(filename:join(Dir,"erm_mpv_proc.erl.fixture"),Player),
    Files = [filename:join([App,"src",atom_to_list(M)++".erl"]) || M <- Mods] ++
            [filename:join([App,"test",atom_to_list(M)++".erl"]) || M <- Backend] ++
            [Player] ++ filelib:wildcard(filename:join(Dir,"*.erl")),
    Opts = [{d,erm_isolated},{d,'TEST'},warnings_as_errors,report,
            {i,filename:join(App,"include")},{outdir,Tmp}],
    lists:foreach(fun(F) ->
        Extra = case filename:basename(F) of
            "playlist.erl" -> [{d,'PLAYLIST_METADATA_FIXTURE',erm_dj_catalog_playback_tests}];
            _ -> []
        end,
        {ok,_} = compile:noenv_file(F,Extra++Opts)
    end,Files),
    true = code:add_patha(Tmp),
    ok = file:set_cwd(filename:dirname(filename:dirname(App))),
    eunit:test(Selected,[verbose]).

select([],false,Suites) -> Suites;
select([Name],false,Suites) -> select([],Name,Suites);
select([],Name,Suites) ->
    case [M || M <- Suites, atom_to_list(M) =:= Name] of
        [Only] -> [Only];
        [] -> error({unknown_catalog_suite,Name})
    end;
select(_,_,_) -> error(expected_one_catalog_suite).
