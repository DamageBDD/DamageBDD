-module(erm_music_index_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.
-include("erm_playlist.hrl").

first_recommendation_and_warm_queries_test() -> with_library(fun(D, Music) ->
    _ = audio(Music, "one.flac"), _ = audio(Music, "two.flac"),
    start_all(),
    {ok, First} = erm_dj_match:recommend(#{artist => <<"Index artist">>,
        tags => [<<"house">>], tempo => #{min => 123, max => 124}}, [], 10),
    ?assertEqual(2, length(First)),
    ?assert(lists:all(fun(T) -> maps:get(bpm,T) =:= 123.5 end, First)),
    Calls = probe_count(D), ?assert(Calls >= 2),
    G = generation(),
    Playlist = whereis(playlist),
    erlang:trace(Playlist, true, ['receive']),
    try
        lists:foreach(fun(_) ->
            {ok, Warm} = erm_dj_match:recommend(#{tags => [<<"house">>]}, [], 2),
            ?assertEqual(2, length(Warm))
        end, lists:seq(1,3)),
        ?assertEqual(G, generation()),
        ?assertEqual(Calls, probe_count(D)),
        Delivery = erlang:trace_delivered(Playlist),
        receive {trace_delivered, Playlist, Delivery} -> ok after 1000 -> error(trace_timeout) end,
        Messages = trace_messages([]),
        Expensive = [Call || {trace,_, 'receive', {'$gen_call',_,Call}} <- Messages,
            Call =:= all orelse Call =:= music_snapshot orelse Call =:= ensure_scanned],
        ?assertEqual([], Expensive)
    after erlang:trace(Playlist,false,['receive']) end
end).

changed_tags_and_deleted_files_refresh_test() -> with_library(fun(D, Music) ->
    Path = audio(Music, "changing.flac"), start_all(),
    {ok, [_]} = erm_music_index:select(#{tags => [<<"house">>]}),
    G = generation(),
    ok = file:write_file(filename:join(D,"tags"),
        <<"TAG:title=Changed\nTAG:artist=New artist\nTAG:genre=Ambient\nTAG:bpm=88.25\n">>),
    ok = file:write_file(Path, <<"changed and longer fixture">>),
    {ok,1} = playlist:rescan_all(),
    {ok,[Changed]} = erm_music_index:select(#{artist => <<"New artist">>,
        tags => [<<"ambient">>], tempo => #{min => 88, max => 89}}),
    ?assertEqual(88.25, maps:get(bpm,Changed)),
    ?assert(generation() > G),
    ?assertEqual({ok,[]},erm_music_index:select(#{tags => [<<"house">>]})),
    ok = file:delete(Path), {ok,1} = playlist:rescan_all(),
    %% The queue intentionally preserves offline entries. Discovery eligibility
    %% must nevertheless remove their missing audio from its ready index.
    ?assertEqual(1,length(playlist:all())),
    ?assertEqual({ok,[]},erm_music_index:select(#{})),
    ?assertEqual(0,maps:get(tracks,erm_music_index:status()))
end).

queue_movement_does_not_rebuild_and_clear_removes_test() -> with_library(fun(_D, Music) ->
    _ = [audio(Music,N) || N <- ["a.flac","b.flac","c.flac"]], start_all(),
    {ok,Tracks} = erm_music_index:select(#{}), ?assertEqual(3,length(Tracks)),
    G = generation(), Revision = playlist:music_revision(),
    ok = playlist:shuffle(), {ok,_} = playlist:next(),
    {ok,_} = playlist:prev(), ok = playlist:toggle_like_current(),
    ?assertEqual(Revision,playlist:music_revision()),
    {ok,Again} = erm_music_index:select(#{}), ?assertEqual(3,length(Again)),
    ?assertEqual(G,generation()),
    ok = playlist:clear(),
    ?assertEqual({ok,[]},erm_music_index:select(#{})),
    ?assert(generation() > G)
end).

same_metadata_scan_keeps_generation_test() -> with_library(fun(D,Music) ->
    _ = audio(Music,"stable.flac"), start_all(),
    {ok,[_]} = erm_music_index:select(#{}),
    G = generation(), Count = probe_count(D),
    {ok,1} = playlist:rescan_all(),
    {ok,[_]} = erm_music_index:select(#{}),
    ?assertEqual(G,generation()),
    ?assertEqual(Count,probe_count(D))
end).

explicit_refresh_discovers_new_files_test() -> with_library(fun(_D,Music) ->
    _ = audio(Music,"initial.flac"), start_all(),
    {ok,[_]} = erm_music_index:select(#{}),
    G = generation(), _ = audio(Music,"new.flac"),
    ?assertEqual({ok,2},erm_music_index:refresh()),
    {ok,Tracks} = erm_music_index:select(#{}),
    ?assertEqual(2,length(Tracks)), ?assert(generation() > G)
end).

available_query_retains_current_postings_during_refresh_test() -> with_library(fun(D,Music) ->
    _=audio(Music,"original.flac"),start_all(),
    {ok,Known}=erm_music_index:select(#{}),
    _=audio(Music,"new.flac"),
    Gate=filename:join(D,"continue"), Started=filename:join(D,"refresh-started"),
    ok=file:write_file(filename:join([D,"bin","ffprobe"]),[
        "#!/bin/sh\ntouch '",Started,"'\nwhile [ ! -f '",Gate,"' ]; do sleep 0.02; done\ncat '",D,"/tags'\n"]),
    Parent=self(),Ref=make_ref(),spawn(fun()->Parent!{Ref,erm_music_index:refresh()} end),
    try
        wait_for_file(Started,100),
        ?assertEqual({local_pending,Known},erm_music_index:select(#{},available))
    after ok=file:write_file(Gate,<<>>) end,
    receive {Ref,{ok,2}}->ok after 3000->error(refresh_timeout) end,
    {ok,All}=erm_music_index:select(#{},available),
    ?assertEqual(2,length(All))
end).

wait_for_file(_Path,0) -> error(probe_start_timeout);
wait_for_file(Path,N) ->
    case filelib:is_file(Path) of true->ok; false->timer:sleep(10),wait_for_file(Path,N-1) end.

configured_roots_change_discovers_new_root_test() -> with_library(fun(D,Music) ->
    _ = audio(Music,"initial.flac"), start_all(),
    {ok,[_]} = erm_music_index:select(#{}),
    G = generation(),
    Second = filename:join(D,"second-library"), ok = file:make_dir(Second),
    Added = audio(Second,"new-root.flac"),
    application:set_env(erm,media_dirs,[Second]),
    {ok,Tracks} = erm_music_index:select(#{}),
    ?assert(lists:any(fun(T) -> maps:get(path,T) =:= unicode:characters_to_binary(Added) end,Tracks)),
    %% Playlist source history deliberately preserves previously scanned roots.
    ?assertEqual(2,length(Tracks)), ?assert(generation() > G)
end).

failed_snapshot_write_is_retried_without_metadata_change_test() -> with_library(fun(D,Music) ->
    _ = audio(Music,"persist-after-repair.flac"),
    Parent = filename:join(D,"blocked"),ok = file:write_file(Parent,<<"not a directory">>),
    Path = filename:join(Parent,"music.index"),
    application:set_env(erm,music_index,#{path => Path}),start_all(),
    ?assertMatch({ok,[_]},erm_music_index:select(#{})),
    G = generation(),
    ?assertNotEqual(undefined,maps:get(last_error,erm_music_index:status())),
    ok = file:delete(Parent),ok = file:make_dir(Parent),
    ?assertEqual({ok,1},erm_music_index:refresh()),
    ?assertMatch({ok,_},erm_music_index_data:load(Path)),
    ?assertEqual(G,generation()),
    ?assertEqual(undefined,maps:get(last_error,erm_music_index:status()))
end).

snapshot_restart_and_corruption_recovery_test() -> with_library(fun(D,Music) ->
    _ = audio(Music,"persisted.flac"), start_all(),
    {ok,Expected} = erm_music_index:select(#{}),
    Path = filename:join(D,"music.index"),
    ?assertMatch({ok,_},erm_music_index_data:load(Path)),
    Count = probe_count(D),
    ok = gen_server:stop(erm_music_index),
    {ok,_} = erm_music_index:start_link(),
    ?assertEqual({ok,Expected},erm_music_index:select(#{})),
    LoadedStatus = erm_music_index:status(),
    ?assertEqual(true,maps:get(loaded,LoadedStatus)),
    ?assertEqual(0,maps:get(postings_builds,LoadedStatus)),
    ?assert(maps:get(postings_reuses,LoadedStatus) >= 1),
    ?assertEqual(Count,probe_count(D)),
    ok = gen_server:stop(erm_music_index),
    ok = file:write_file(Path,<<"invalid prebuilt index">>),
    {ok,_} = erm_music_index:start_link(),
    ?assertEqual({ok,Expected},erm_music_index:select(#{})),
    ?assertMatch({ok,_},erm_music_index_data:load(Path))
end).

licence_policy_change_invalidates_index_test() -> with_library(fun(D,Music) ->
    Local = audio(Music,"owned.flac"),
    CacheDir = filename:join([D,"ecdj","audio"]),
    ok = filelib:ensure_dir(filename:join(CacheDir,"placeholder")),
    Cached = audio(CacheDir,"cached.flac"),
    Alias = filename:join(Music,"alias.flac"), ok = file:make_symlink(Cached,Alias),
    Source = <<"https://ektoplazm.com/free-music/index-fixture">>,
    T = #{id => <<"cached-index-fixture">>, title => <<"CC track">>,
        artist => <<"CC artist">>, tags => [<<"ambient">>],
        local_path => Cached, sha256 => <<"fixture">>, source_url => Source,
        license => #{url => <<"https://creativecommons.org/licenses/by-nc/4.0/">>},
        license_evidence => #{page_url => Source,
            html_sha256 => binary:encode_hex(crypto:hash(sha256,<<"evidence">>))}},
    ok = write_catalogue(filename:join(D,"ecdj"),[T]),
    start_all(),
    {ok,Initial} = erm_music_index:select(#{}),
    ?assertEqual(2,length(Initial)),
    ?assertEqual(1,length([R || R <- Initial,maps:get(source,R) =:= playlist])),
    G = generation(),
    {ok,Opts} = application:get_env(erm,dj),
    application:set_env(erm,dj,Opts#{commercial => true}),
    {ok,[Only]} = erm_music_index:select(#{}),
    ?assertEqual(unicode:characters_to_binary(Local),maps:get(path,Only)),
    ?assert(generation() > G)
end).

active_cache_root_cannot_be_bypassed_by_config_change_test() -> with_library(fun(D,Music) ->
    Local = audio(Music,"owned.flac"),
    Cache = filename:join([D,"ecdj","audio"]),
    ok = filelib:ensure_dir(filename:join(Cache,"placeholder")),
    Orphan = audio(Cache,"orphan.flac"),start_all(),
    {ok,1} = playlist:add_files([Orphan]),
    {ok,[First]} = erm_music_index:select(#{}),
    ?assertEqual(unicode:characters_to_binary(Local),maps:get(path,First)),
    {ok,Opts} = application:get_env(erm,dj),
    application:set_env(erm,dj,Opts#{data_dir => filename:join(D,"new-ecdj")}),
    {ok,[StillLocal]} = erm_music_index:select(#{}),
    ?assertEqual(unicode:characters_to_binary(Local),maps:get(path,StillLocal)),
    ?assertEqual(playlist,maps:get(source,StillLocal))
end).

invalid_utf8_row_does_not_block_other_music_test() -> with_library(fun(_D,Music) ->
    Good = audio(Music,"good.flac"), Bad = audio(Music,"bad.flac"), start_all(),
    {ok,Initial} = erm_music_index:select(#{}), ?assertEqual(2,length(Initial)),
    [BadRow] = [T || {_,T = #track{path=P}} <- playlist:all(),P =:= Bad],
    true = ets:insert(playlist,BadRow#track{artist = <<255>>}),
    %% Republish the catalogue through its ordinary membership API. The
    %% invalid row remains in the queue and must be isolated by the builder.
    {ok,1} = playlist:add_files([Good]),
    {ok,[Only]} = erm_music_index:select(#{}),
    ?assertEqual(unicode:characters_to_binary(Good),maps:get(path,Only))
end).

native_export_dependency_absent_is_recoverable_test() -> with_library(fun(D,Music) ->
    _ = audio(Music,"local.flac"), start_all(),
    {ok,[_]} = erm_music_index:select(#{}),
    Before = whereis(erm_music_index),
    ?assertEqual({error,ecai_music_index_unavailable},
        erm_music_index:export_ecai(filename:join(D,"native-export"))),
    ?assertEqual(Before,whereis(erm_music_index)),
    ?assertMatch({ok,[_]},erm_music_index:select(#{}))
end).

read_only_status_does_not_start_workers_test() -> with_library(fun(_D,_Music) ->
    _ = erm_music_index:status(),
    ?assertEqual(undefined,whereis(erm_music_index)),
    ?assertEqual(undefined,whereis(playlist)),
    ?assertEqual(undefined,whereis(erm_dj))
end).

generation() -> maps:get(generation,erm_music_index:status()).
start_all() ->
    {ok,_} = playlist:start_link(),
    {ok,_} = erm_dj:start_link(),
    {ok,_} = erm_music_index:start_link(), ok.
audio(D,N) -> P = filename:join(D,N),ok = file:write_file(P,<<"audio fixture">>),P.
probe_count(D) ->
    case file:read_file(filename:join(D,"probes")) of
        {ok,B} -> length(binary:split(B,<<"\n">>,[global]))-1;
        {error,enoent} -> 0
    end.
trace_messages(Acc) -> receive
    T = {trace,_,_,_} -> trace_messages([T|Acc])
    after 0 -> lists:reverse(Acc)
end.
write_catalogue(D,Tracks) ->
    ok = filelib:ensure_dir(filename:join(D,"placeholder")),
    Data = #{releases => #{},tracks => maps:from_list([{maps:get(id,T),T} || T <- Tracks]),
        feedback => #{},recent => [],policy => undefined},
    file:write_file(filename:join(D,"catalogue.term"),term_to_binary({ecdj_state,1,Data})).
with_library(F) ->
    D = filename:join("/tmp","erm-music-index-"++integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(D), Music = filename:join(D,"music"),ok = file:make_dir(Music),
    Bin = filename:join(D,"bin"),ok = file:make_dir(Bin),
    Probe = filename:join(Bin,"ffprobe"),
    ok = file:write_file(Probe,["#!/bin/sh\nprintf 'probe\\n' >> '",D,"/probes'\ncat '",D,"/tags'\n"]),
    ok = file:change_mode(Probe,8#700),
    ok = file:write_file(filename:join(D,"tags"),
        <<"TAG:title=Indexed title\nTAG:artist=Index artist\nTAG:album=Index album\nTAG:genre=Deep House\nTAG:bpm=123.5\n">>),
    OldPath = os:getenv("PATH"),
    Env = [{K,application:get_env(erm,K)} || K <-
        [dj,music_index,media_dirs,playlist_state_file,playlist_scan_interval_ms]],
    true = os:putenv("PATH",Bin++":"++os:getenv("PATH","")),
    application:set_env(erm,dj,#{data_dir => filename:join(D,"ecdj"),commercial => false}),
    application:set_env(erm,music_index,#{path => filename:join(D,"music.index")}),
    application:set_env(erm,playlist_state_file,filename:join(D,"playlist.term")),
    application:set_env(erm,playlist_scan_interval_ms,false),
    application:set_env(erm,media_dirs,[Music]),
    try F(D,Music)
    after
        lists:foreach(fun stop/1,[erm_music_index,erm_dj,playlist]),
        lists:foreach(fun({K,undefined}) -> application:unset_env(erm,K);
            ({K,{ok,V}}) -> application:set_env(erm,K,V) end,Env),
        case OldPath of false -> os:unsetenv("PATH"); _ -> os:putenv("PATH",OldPath) end,
        file:del_dir_r(D)
    end.
stop(Name) -> case whereis(Name) of undefined -> ok; _ -> gen_server:stop(Name) end.
-endif.
