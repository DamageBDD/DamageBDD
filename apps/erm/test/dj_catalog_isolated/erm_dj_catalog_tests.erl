-module(erm_dj_catalog_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.escript").
-else.

-export([init/1]).
-define(CATALOG, erm_dj_catalog).
-define(F, erm_dj_catalog_fixture).

metadata_first_and_restart_test() ->
    with_catalog(2, fun(Opts) ->
        indexed(),
        {ok, Rows} = ?CATALOG:candidates(),
        ?assertEqual(lists:sort([?F:id(I) || I <- [1,2,3]]),
                     lists:sort([maps:get(id,R) || R <- Rows])),
        ?assertEqual([<<"ambient">>,<<"downtempo">>,<<"goa">>],
                     lists:sort(lists:append([maps:get(tags,R) || R <- Rows]))),
        assert_no_audio(),
        await(fun() -> maps:get(pending_metadata,?CATALOG:status()) =:= 0 end),
        ?assertMatch(#{releases := 3, indexed_tracks := 3, charged_bytes := 0,
                       catalog_cid := <<"QmFixtureCatalog">>}, ?CATALOG:status()),
        stop_catalog(kill),
        ?F:toggle(source_offline,true),
        start_catalog(Opts#{autostart => false}),
        ?assertEqual({ok,lists:sort(Rows)}, sorted_candidates()),
        assert_no_audio()
    end).

%% A private empty supervisor, available only inside the isolated test VM.
init([]) -> {ok,{#{strategy=>one_for_one},[]}}.

cold_cache_start_test_() ->
    [{atom_to_list(Trigger),fun()->cold_cache_start(Trigger) end}
     || Trigger<-[normal_start,index,prepare]].

cold_cache_start(Trigger) ->
    with_catalog(2,fun(Opts) ->
        indexed(), Id=?F:id(1), Pending=?F:id(2), Root=maps:get(data_dir,Opts),
        {ok,T}=?CATALOG:prepare(Id,50),
        stop_catalog(normal),
        %% Leave work on every queue that would contact a provider at startup.
        DBFile=filename:join([Root,"ektoplazm-index","catalog.dets"]),
        {ok,DB}=dets:open_file(?MODULE,[{file,DBFile}]),
        [Page]=?F:catalog_seeds(), Release=?F:id(101),
        [{{release,Release},R,_}]=dets:lookup(DB,{release,Release}),
        ok=dets:insert(DB,[{journal,[Pending]},{cursor,[Page],0,0},{{release,Release},R,dirty}]),
        ok=dets:close(DB),
        Pages=?F:count({page,Page}), Published=?F:count({metadata,Release}),
        {ok,Sup}=supervisor:start_link({local,erm_sup},?MODULE,[]),
        Config=Opts#{starter_root=>default,starter_module=>?F,catalog=>#{enabled=>on_demand}},
        try
            Absent=filename:join(Root,"absent"),
            application:set_env(erm,dj,Config#{data_dir=>Absent}),
            ?assertEqual({error,no_cache},?CATALOG:start_cached()),
            ?assertNot(filelib:is_dir(Absent)),
            application:set_env(erm,dj,Config#{catalog=>#{enabled=>false}}),
            ?assertEqual({error,catalog_disabled},?CATALOG:start_cached()),
            ?assertEqual(undefined,whereis(?CATALOG)),
            application:set_env(erm,dj,Config),
            {ok,_}=erm_dj:start_cached(),
            Catalog=whereis(?CATALOG),
            ?assertMatch({?CATALOG,Catalog,worker,_},lists:keyfind(?CATALOG,1,supervisor:which_children(Sup))),
            ?assertEqual([Id],cached_candidates()),
            ok=?CATALOG:set_queue(session,[Id]),
            ?assertEqual({ok,T},?CATALOG:prepare_cached(Id,80)),
            ?assertMatch(#{jobs:=[],crawl_state:=cache_only,cleanup_pending:=1,
                           pending_metadata:=1,starter:=#{state:=pending}},?CATALOG:status()),
            ?assertEqual({Pages,Published,0,0,1},
                         {?F:count({page,Page}),?F:count({metadata,Release}),?F:count(starter_load),
                          ?F:count({drop,Pending}),?F:count({fetch,Id})}),
            case Trigger of
                normal_start -> {ok,_}=erm_dj:start();
                index -> ok=?CATALOG:index();
                prepare -> {ok,T}=?CATALOG:prepare(Id,80)
            end,
            await(fun()->?F:count(starter_load)=:=1 andalso ?F:count({page,Page})>Pages andalso
                          ?F:count({metadata,Release})>Published andalso ?F:count({drop,Pending})=:=1 end),
            ?assertEqual(Catalog,whereis(?CATALOG)),
            ?assertEqual(1,?F:count({fetch,Id}))
        after
            gen_server:stop(Sup), application:unset_env(erm,dj)
        end
    end).

cache_hint_tracks_revision_and_restart_test() ->
    with_catalog(2, fun(Opts) ->
        indexed(), Id=?F:id(1),
        ?assertEqual([],cached_candidates()),
        {ok,_}=?CATALOG:prepare(Id,70),
        ?assertEqual([Id],cached_candidates()),
        {ok,Rows}=?CATALOG:candidates(),
        lists:foreach(fun(Row) ->
            ?assertEqual(#{},maps:with([path,local_path,cache_root,media],Row))
        end,Rows),
        stop_catalog(normal),
        start_catalog(Opts#{autostart=>false}),
        ?assertEqual([Id],cached_candidates()),
        ?F:toggle(fetch_offline,true),
        ?assertMatch({ok,#{id:=Id}},?CATALOG:prepare(Id,70)),
        ?assertEqual(1,?F:count({fetch,Id})),
        ?assertMatch(#{last_fetch:=#{id:=Id,source:=cache}},?CATALOG:status()),
        %% A protected, superseded entry still occupies disk but must no
        %% longer be advertised as ready for a new request.
        ok=?CATALOG:set_queue([Id]),
        ?F:toggle({updated_track,1},true),
        ok=?CATALOG:refresh(),
        await(fun()->cached_candidates()=:=[] end),
        ?assertEqual([Id],?CATALOG:cached_ids()),
        ?assertEqual({error,metadata_changed},?CATALOG:prepare_cached(Id,70)),
        ?assertEqual(1,?F:count({fetch,Id}))
    end).

cache_only_never_downloads_on_miss_or_corruption_test() ->
    with_catalog(2, fun(_) ->
        indexed(), Id=?F:id(1),
        ?assertEqual({error,not_cached},?CATALOG:prepare_cached(Id,70)),
        ?assertEqual(0,?F:count({fetch,Id})),
        {ok,T}=?CATALOG:prepare(Id,70),
        ?assertEqual({ok,T},?CATALOG:prepare_cached(Id,80)),
        ok=file:write_file(maps:get(local_path,T),<<"corrupt">>),
        ?assertEqual({error,cached_file_changed},?CATALOG:prepare_cached(Id,90)),
        ?assertEqual(1,?F:count({fetch,Id})),
        ?assertEqual(0,?F:count({drop,Id})),
        ?assertMatch(#{active_streams:=0},?CATALOG:status()),
        {ok,Repaired}=?CATALOG:prepare(Id,90),
        ?assertEqual(ok,erm_dj_media:verify_track(Repaired)),
        ?assertEqual(2,?F:count({fetch,Id}))
    end).

cache_hit_rechecks_license_after_verification_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1), Parent=self(),
        {ok,_}=?CATALOG:prepare(Id,50),
        ?F:toggle(hold_verify,true),
        spawn(fun()->Parent!{cache_check,?CATALOG:prepare_cached(Id,50)} end),
        await(fun()->maps:get(active_streams,?CATALOG:status())=:=1 end),
        ?F:toggle(withdraw_license,true),
        ok=?CATALOG:refresh(),
        await(fun()->not ?CATALOG:has_track(Id) end),
        ?F:toggle(hold_verify,false),
        receive {cache_check,Result}->?assertEqual({error,not_cached},Result)
        after 1000->error(cache_check_timeout) end,
        ?assertEqual(1,?F:count({fetch,Id})),
        await(fun()->?CATALOG:cached_ids()=:=[] end)
    end).

verified_hit_bypasses_unrelated_download_test() ->
    with_catalog(2, fun(_) ->
        indexed(), Cached=?F:id(1), Cold=?F:id(2),
        {ok,T}=?CATALOG:prepare(Cached,50),
        ?F:toggle(hold_fetch,true),
        Caller=spawn(fun()->?CATALOG:prepare(Cold,50) end),
        try
            await(fun()->?F:count({fetch,Cold})=:=1 end),
            ?assertEqual({ok,T},?CATALOG:prepare(Cached,50)),
            ?assertEqual({ok,T},?CATALOG:prepare_cached(Cached,50)),
            ?assertEqual(1,?F:count({fetch,Cached})),
            ?assertMatch(#{active_streams:=0,fetch_queue:=0},?CATALOG:status())
        after
            exit(Caller,kill), ?F:toggle(hold_fetch,false)
        end
    end).

cached_candidates() ->
    {ok,Rows}=?CATALOG:candidates(),
    [Id || #{id:=Id,cached:=true}<-Rows].

unrelated_cleanup_failure_preserves_verified_hits_test() ->
    with_catalog(2, fun(_) ->
        indexed(), Cached=?F:id(1), Failed=?F:id(2), Cold=?F:id(3),
        {ok,T}=?CATALOG:prepare(Cached,50),
        ?F:toggle(ipfs_offline,true), ?F:toggle(drop_offline,true),
        ?assertEqual({error,ipfs_offline},?CATALOG:prepare(Failed,50)),
        await(fun()->maps:is_key(clean,maps:get(last_error,?CATALOG:status())) end),
        ?F:toggle(fetch_offline,true),
        ?assertEqual([Cached],cached_candidates()),
        ?assertEqual({ok,T},?CATALOG:prepare(Cached,50)),
        ?assertEqual(1,?F:count({fetch,Cached})),
        ?assertEqual({error,{cleanup_pending,ipfs_offline}},?CATALOG:prepare(Cold,50)),
        ?assertEqual(0,?F:count({fetch,Cold})),
        ?assertMatch(#{cleanup_pending:=1},?CATALOG:status()),
        %% A broken local file must neither play nor overwrite the journal.
        ok=file:write_file(maps:get(local_path,T),<<"corrupt">>),
        ?assertMatch({error,_},?CATALOG:prepare(Cached,50)),
        ?assertEqual(1,?F:count({fetch,Cached})),
        ?assertMatch(#{cleanup_pending:=1},?CATALOG:status()),
        ?F:toggle(drop_offline,false),
        await(fun()->maps:get(cleanup_pending,?CATALOG:status())=:=0 end)
    end).

duplicate_preparations_share_one_download_test() ->
    with_catalog(2, fun(Opts) ->
        indexed(),
        Id = ?F:id(2),
        ?F:toggle(slow_fetch,true),
        Caller = self(),
        Request = fun() -> Caller ! {prepared,?CATALOG:prepare(Id,90)} end,
        spawn(Request),
        await(fun() -> ?F:count({fetch,Id}) =:= 1 end),
        spawn(Request),
        {ok,Track} = receive {prepared,First} -> First after 3000 -> error(no_first_reply) end,
        ?assertMatch({ok,#{ipfs_cid := <<"QmFixtureAudio">>}},
                     receive {prepared,Second} -> Second after 3000 -> error(no_second_reply) end),
        ?assertEqual(ok, erm_dj_media:verify_track(Track)),
        ?assertEqual(1,?F:count({fetch,Id})),
        ?assertEqual(1,?F:count({put,Id})),
        stop_catalog(kill),
        ?F:toggle(fetch_offline,true),
        start_catalog(Opts#{autostart => false}),
        ?assertMatch({ok,#{id := Id}},?CATALOG:prepare(Id,90)),
        ?assertEqual(1,?F:count({fetch,Id}))
    end).

abandoned_lookahead_releases_fetch_slot_test() ->
    with_catalog(2, fun(_) ->
        indexed(),
        First=?F:id(1), Second=?F:id(2), Wanted=?F:id(3),
        ?F:toggle(hold_fetch,true),
        Active=spawn(fun() -> ?CATALOG:prepare(First,20) end),
        await(fun() -> ?F:count({fetch,First}) =:= 1 end),
        Queued=spawn(fun() -> ?CATALOG:prepare(Second,15) end),
        await(fun() -> maps:get(fetch_queue,?CATALOG:status()) =:= 1 end),
        exit(Queued,kill),
        await(fun() -> maps:get(fetch_queue,?CATALOG:status()) =:= 0 end),
        exit(Active,kill),
        await(fun() -> not lists:member(download,maps:get(jobs,?CATALOG:status())) end),
        ?F:toggle(hold_fetch,false),
        ?assertMatch({ok,#{id:=Wanted}},?CATALOG:prepare(Wanted,90)),
        ?assertEqual(0,?F:count({put,First})),
        ?assertEqual(0,?F:count({fetch,Second})),
        ?assertEqual([Wanted],?CATALOG:cached_ids())
    end).

abandoned_lookahead_preserves_shared_fetch_and_commit_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1),
        ?F:toggle(hold_fetch,true), ?F:toggle(hold_put,true),
        Ahead=spawn(fun() -> ?CATALOG:prepare(Id,20) end),
        await(fun() -> ?F:count({fetch,Id}) =:= 1 end),
        Foreground=spawn(fun() -> ?CATALOG:prepare(Id,90) end),
        await(fun() ->
            {monitors,Monitors}=process_info(whereis(?CATALOG),monitors),
            lists:member({process,Foreground},Monitors)
        end),
        exit(Ahead,kill), ?F:toggle(hold_fetch,false),
        await(fun() -> ?F:count({put,Id}) =:= 1 end),
        exit(Foreground,kill), ?F:toggle(hold_put,false),
        await(fun() -> ?CATALOG:cached_ids() =:= [Id] end),
        ?assertMatch(#{cleanup_pending:=0},?CATALOG:status()),
        ?assertMatch({ok,#{id:=Id}},?CATALOG:prepare(Id,90)),
        ?assertEqual(1,?F:count({fetch,Id})),
        ?assertEqual(1,?F:count({put,Id}))
    end).

http_progress_is_scoped_to_the_active_download_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1), Parent=self(),
        ?F:toggle(hold_http,true), ?F:toggle(hold_put,true),
        spawn(fun()->Parent!{prepared,?CATALOG:prepare(Id,90)} end),
        Progress=#{kind=>archive,bytes=>1024,total_bytes=>4096},
        await(fun()->maps:get(active_fetch,?CATALOG:status())=:=Progress end),
        whereis(?CATALOG)!{audio_progress,self(),preview,{77,undefined}},
        ?assertEqual(Progress,maps:get(active_fetch,?CATALOG:status())),
        ?F:toggle(hold_http,false),
        await(fun()->?F:count({put,Id})=:=1 end),
        ?assertEqual(undefined,maps:get(active_fetch,?CATALOG:status())),
        ?F:toggle(hold_put,false),
        receive {prepared,{ok,_}} -> ok after 3000 -> error(no_reply) end,
        ?assertEqual(undefined,maps:get(active_fetch,?CATALOG:status()))
    end).

incoming_selection_repairs_corrupt_cache_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1), Other=?F:id(2),
        {ok,Old}=?CATALOG:prepare(Id,50),
        ok=file:write_file(maps:get(local_path,Old),<<"damaged cached audio">>),
        ok=?CATALOG:set_queue(session,[],[Id]),
        {ok,Ready}=?CATALOG:prepare(Id,50),
        ?assertEqual(ok,erm_dj_media:verify_track(Ready)),
        ?assertEqual(2,?F:count({fetch,Id})),
        ?assertEqual(1,?F:count({drop,Id})),
        %% Keep the repaired copy reserved until the session adopts it.
        ?assertEqual({error,quota_exceeded},?CATALOG:prepare(Other,90)),
        ?assertEqual(ok,erm_dj_media:verify_track(Ready)),
        ok=?CATALOG:set_queue(session,[Id],[]),
        ?assertEqual({error,quota_exceeded},?CATALOG:prepare(Other,90)),
        ok=?CATALOG:set_queue(session,[]),
        ?assertMatch({ok,#{id:=Other}},?CATALOG:prepare(Other,90))
    end).

incoming_selection_repairs_stale_catalog_revision_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1),
        {ok,Old}=?CATALOG:prepare(Id,50),
        ok=?CATALOG:set_queue(session,[],[Id]),
        await(fun()->maps:get(crawl_state,?CATALOG:status())=:=complete end),
        ?F:toggle({updated_track,1},true),
        ok=?CATALOG:refresh(),
        await(fun()->
            {ok,Rows}=?CATALOG:candidates(),
            lists:any(fun(T)->maps:get(id,T)=:=Id andalso
                             maps:get(title,T)=:= <<"Track 1 updated">> end,Rows)
        end),
        ?assertEqual({error,metadata_changed},?CATALOG:authorize(Old)),
        {ok,Ready}=?CATALOG:prepare(Id,50),
        ?assertMatch(#{id:=Id,title:= <<"Track 1 updated">>},Ready),
        ?assertEqual(ok,erm_dj_media:verify_track(Ready)),
        ?assertEqual(2,?F:count({fetch,Id})),
        ?assertEqual(1,?F:count({drop,Id}))
    end).

incoming_selection_preserves_active_playback_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1),
        {ok,Old}=?CATALOG:prepare(Id,50),
        ok=?CATALOG:set_queue(manual,[Id]),
        ok=?CATALOG:set_queue(session,[],[Id]),
        Broken = <<"damaged active audio">>,
        ok=file:write_file(maps:get(local_path,Old),Broken),
        ?assertEqual({error,protected_cache_changed},?CATALOG:prepare(Id,50)),
        ?assertEqual({ok,Broken},file:read_file(maps:get(local_path,Old))),
        ?assertEqual(1,?F:count({fetch,Id})),
        ?assertEqual(0,?F:count({drop,Id})),
        ok=?CATALOG:set_queue(manual,[]),
        {ok,Ready}=?CATALOG:prepare(Id,50),
        ?assertEqual(ok,erm_dj_media:verify_track(Ready))
    end).

incoming_selection_preserves_stream_lease_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1),
        {ok,Old}=?CATALOG:prepare(Id,50),
        {ok,Lease}=?CATALOG:acquire_stream(Old),
        ok=?CATALOG:set_queue(session,[],[Id]),
        ok=file:write_file(maps:get(local_path,Old),<<"damaged streamed audio">>),
        ?assertEqual({error,protected_cache_changed},?CATALOG:prepare(Id,50)),
        ?assertEqual(1,?F:count({fetch,Id})),
        ?assertEqual(0,?F:count({drop,Id})),
        ok=?CATALOG:release_stream(Lease),
        {ok,Ready}=?CATALOG:prepare(Id,50),
        ?assertEqual(ok,erm_dj_media:verify_track(Ready))
    end).

cache_repair_rechecks_playback_protection_before_commit_test() ->
    with_catalog(1, fun(_) ->
        indexed(), Id=?F:id(1), Parent=self(),
        {ok,Old}=?CATALOG:prepare(Id,50),
        Broken = <<"damaged pending audio">>,
        ok=file:write_file(maps:get(local_path,Old),Broken),
        ok=?CATALOG:set_queue(session,[],[Id]),
        ?F:toggle(hold_fetch,true),
        spawn(fun()->Parent!{repair,?CATALOG:prepare(Id,50)} end),
        await(fun()->?F:count({fetch,Id})=:=2 end),
        ok=?CATALOG:set_queue(manual,[Id]),
        ?F:toggle(hold_fetch,false),
        receive {repair,Result}->?assertEqual({error,protected_cache_changed},Result)
        after 3000->error(repair_timeout) end,
        ?assertEqual(0,?F:count({drop,Id})),
        ?assertEqual({ok,Broken},file:read_file(maps:get(local_path,Old)))
    end).

preparation_reservations_expire_on_catalog_restart_test() ->
    with_catalog(1, fun(Opts) ->
        indexed(), Id=?F:id(1), Other=?F:id(2),
        ok=?CATALOG:set_queue(session,[],[Id]),
        {ok,_}=?CATALOG:prepare(Id,50),
        stop_catalog(normal),
        start_catalog(Opts#{autostart=>false}),
        ?assertMatch({ok,#{id:=Other}},?CATALOG:prepare(Other,90)),
        ?assertEqual([Other],?CATALOG:cached_ids())
    end).

rank_and_queue_protect_ready_audio_test() ->
    with_catalog(2, fun(_Opts) ->
        indexed(),
        Low = ?F:id(1), Medium = ?F:id(2), High = ?F:id(3),
        {ok,LowTrack} = ?CATALOG:prepare(Low,1),
        {ok,MiddleTrack} = ?CATALOG:prepare(Medium,50),
        ?CATALOG:scores(#{Low => 1, Medium => 50, High => 90}),
        ?CATALOG:set_queue([Low,Medium]),
        ?assertMatch({error,_},?CATALOG:prepare(High,90)),
        ?assertEqual(0,?F:count({fetch,High})),
        ?assert(filelib:is_regular(maps:get(local_path,LowTrack))),
        ?assert(filelib:is_regular(maps:get(local_path,MiddleTrack))),
        ?CATALOG:set_queue([Medium]),
        ?assertMatch({ok,#{id := High}},?CATALOG:prepare(High,90)),
        ?assertNot(filelib:is_regular(maps:get(local_path,LowTrack))),
        ?assert(filelib:is_regular(maps:get(local_path,MiddleTrack))),
        ?assert(?F:count({drop,Low}) >= 1),
        ?assertEqual(0,?F:count({drop,Medium})),
        %% Audio eviction keeps its metadata eligible for future recommendations.
        ?assert(?CATALOG:has_track(Low)),
        ?assertEqual(3,length(element(2,?CATALOG:candidates()))),
        #{charged_bytes := Used,quota_bytes := Quota,cached_tracks := 2} = ?CATALOG:status(),
        ?assert(Used =< Quota)
    end).

ipfs_and_source_failures_are_retryable_test() ->
    with_catalog(1, fun(_Opts) ->
        indexed(), Id = ?F:id(1),
        ?F:toggle(fetch_offline,true),
        ?assertMatch({error,_},?CATALOG:prepare(Id,30)),
        ?assertEqual(0,?F:count({put,Id})),
        ?F:toggle(fetch_offline,false),
        ?F:toggle(ipfs_offline,true),
        ?assertMatch({error,_},?CATALOG:prepare(Id,30)),
        ?assertMatch(#{cached_tracks := 0},?CATALOG:status()),
        ?F:toggle(ipfs_offline,false),
        ?assertMatch({ok,#{ipfs_cid := <<"QmFixtureAudio">>}},?CATALOG:prepare(Id,30)),
        ?assertMatch(#{cached_tracks := 1},?CATALOG:status())
    end).

reduced_quota_reconciles_after_restart_test() ->
    with_catalog(2, fun(Opts) ->
        indexed(), Low = ?F:id(1), High = ?F:id(2),
        {ok,First} = ?CATALOG:prepare(Low,5),
        {ok,Second} = ?CATALOG:prepare(High,80),
        ?CATALOG:scores(#{Low => 5,High => 80}),
        stop_catalog(normal),
        start_catalog(Opts#{autostart => false,quota_bytes => single_charge()}),
        await(fun() -> maps:get(cached_tracks,?CATALOG:status()) =:= 1 end),
        ?assertNot(filelib:is_regular(maps:get(local_path,First))),
        ?assert(filelib:is_regular(maps:get(local_path,Second))),
        ?assert(?CATALOG:has_track(Low))
    end).

bounded_queue_rejects_unadmitted_fetches_test() ->
    with_catalog(2,fun(_Opts) ->
        indexed(), ?F:toggle(large_catalog,true),
        ok = ?CATALOG:refresh(),
        await(fun() -> maps:get(candidates,?CATALOG:status()) =:= 20 end),
        ?F:toggle(hold_fetch,true),
        Caller = self(),
        Submit = fun(N) ->
            spawn(fun() -> Caller ! {request,N,?CATALOG:prepare(?F:id(N),N)} end)
        end,
        Submit(1),
        await(fun() -> ?F:count({fetch,?F:id(1)}) =:= 1 end),
        lists:foreach(Submit,lists:seq(2,17)),
        await(fun() -> maps:get(fetch_queue,?CATALOG:status()) =:= 16 end),
        ?assertEqual({error,fetch_queue_full},?CATALOG:prepare(?F:id(18),18)),
        ?assertEqual(0,?F:count({fetch,?F:id(18)})),
        %% End outstanding requests without downloading the waiting tracks.
        stop_catalog(kill),
        lists:foreach(fun(N) ->
            receive {request,N,{error,_}} -> ok after 1000 -> error({outstanding_request,N}) end
        end,lists:seq(1,17))
    end).

crash_after_file_written_releases_reserved_space_test() ->
    with_catalog(1,fun(Opts) ->
        indexed(), Id = ?F:id(1),
        ?F:toggle(hold_put,true),
        Caller = self(),
        spawn(fun() -> Caller ! {interrupted,?CATALOG:prepare(Id,30)} end),
        await(fun() -> ?F:count({put,Id}) =:= 1 end),
        ?assertMatch(#{cleanup_pending := 1,cached_tracks := 0}, ?CATALOG:status()),
        stop_catalog(kill),
        receive {interrupted,{error,_}} -> ok after 1000 -> error(pending_caller) end,
        ?F:toggle(hold_put,false),
        start_catalog(Opts#{autostart => false}),
        await(fun() -> maps:get(cleanup_pending,?CATALOG:status()) =:= 0 end),
        ?assert(?F:count({drop,Id}) >= 1),
        ?assertEqual([],filelib:wildcard(filename:join([maps:get(data_dir,Opts),"audio",
                    "ektoplazm","ecdj-tracks-v1",binary_to_list(Id),"audio.mp3"]))),
        ?assertMatch({ok,#{id := Id}},?CATALOG:prepare(Id,30))
    end).

offline_metadata_retries_without_fetching_audio_test() ->
    with_catalog(1,fun(Opts) ->
        indexed(),
        %% Start with a fresh database while the publisher is offline.
        stop_catalog(normal),
        ?F:toggle(metadata_offline,true),
        start_catalog(Opts#{data_dir=>filename:join(maps:get(data_dir,Opts),"offline")}),
        indexed(),
        await(fun() ->
            maps:is_key(publish,maps:get(last_error,?CATALOG:status()))
        end),
        ?assertMatch(#{indexed_tracks := 3,pending_metadata := 3},?CATALOG:status()),
        ?F:toggle(metadata_offline,false),
        await(fun() -> maps:get(pending_metadata,?CATALOG:status()) =:= 0 end),
        assert_no_audio()
    end).

refresh_revokes_playback_and_defers_protected_cleanup_test() ->
    with_catalog(2,fun(_) ->
        indexed(), Id = ?F:id(1),
        ok = ?CATALOG:set_queue([Id]),
        {ok,T} = ?CATALOG:prepare(Id,50),
        ?assertEqual(ok,?CATALOG:authorize(T)),
        await(fun() -> maps:get(crawl_state,?CATALOG:status()) =:= complete end),
        ?F:toggle(withdraw_license,true),
        ok = ?CATALOG:refresh(),
        await(fun() -> not ?CATALOG:has_track(Id) end),
        ?assertEqual({error,metadata_changed},?CATALOG:authorize(T)),
        ?assert(filelib:is_regular(maps:get(local_path,T))),
        ok = ?CATALOG:set_queue([]),
        await(fun() -> maps:get(cached_tracks,?CATALOG:status()) =:= 0 end),
        ?assertNot(filelib:is_regular(maps:get(local_path,T)))
    end).

sorted_candidates() ->
    {ok, Rows} = ?CATALOG:candidates(),
    {ok, lists:sort(Rows)}.

assert_no_audio() ->
    lists:foreach(fun(N) ->
        Id = ?F:id(N),
        ?assertEqual(0,?F:count({fetch,Id})),
        ?assertEqual(0,?F:count({put,Id}))
    end,[1,2,3]).

with_catalog(Slots,Test) ->
    Root = filename:join(os:getenv("TMPDIR","/tmp"),
                         "erm-dj-catalog-test-" ++ integer_to_list(erlang:unique_integer([positive])) ++
                         "-" ++ os:getpid()),
    ok = file:make_dir(Root),
    _ = ?F:start(),
    %% Keep the disk probe active on the verifier's 256 MiB tmpfs.
    Opts = #{data_dir => Root, starter_root => false, min_free_bytes => 1 bsl 20,
             quota_bytes => Slots * single_charge(), page_interval_ms => 2, retry_ms => 25,
             audio_variant => full, provider_module => ?F, media_module => ?F, ipfs_module => ?F},
    try
        start_catalog(Opts),
        Test(Opts)
    after
        stop_catalog(normal),
        ets:delete(?F),
        file:del_dir_r(Root)
    end.

single_charge() -> erm_dj_ipfs:charge(byte_size(?F:audio())).

start_catalog(Opts) ->
    {ok,Pid} = ?CATALOG:start_link(Opts),
    unlink(Pid).

stop_catalog(How) ->
    case whereis(?CATALOG) of
        undefined -> ok;
        Pid ->
            Ref = monitor(process,Pid),
            case How of kill -> exit(Pid,kill); normal -> gen_server:stop(Pid) end,
            receive {'DOWN',Ref,process,Pid,_} -> ok after 1000 -> error(catalog_did_not_stop) end
    end.

indexed() ->
    await(fun() ->
        case ?CATALOG:candidates() of {ok,Rows} -> length(Rows) =:= 3; _ -> false end
    end).

await(Fun) -> await(Fun,erlang:monotonic_time(millisecond)+3500).
await(Fun,Deadline) ->
    case Fun() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error({timed_out,?CATALOG:status()});
                false -> timer:sleep(10), await(Fun,Deadline)
            end
    end.
-endif.
