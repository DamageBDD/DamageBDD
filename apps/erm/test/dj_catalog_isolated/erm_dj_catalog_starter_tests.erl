-module(erm_dj_catalog_starter_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.escript").
-else.
-define(C,erm_dj_catalog).
-define(F,erm_dj_catalog_fixture).
-define(ROOT,<<"QmPZ4o2JpbEeEkvX2g9KZ9Pu6eauXS9EYjpeaTcCPZzxGg">>).
-define(MEDIA,<<"bafybeiaylul25v35pfduc4f243hu4373x5glzx75rzkehxe5gwjb2qedwi">>).

starter_loses_to_current_crawl_test() ->
    with_store(fun(Opts) ->
        ?F:toggle(hold_starter,true),
        start(Opts#{autostart=>true}),
        await(fun() -> ?F:count(starter_load)>0 andalso ?C:has_track(?F:id(3)) end),
        assert_live_release(),
        ?assertMatch(#{starter:=#{state:=loading,releases:=1,total_releases:=2}},?C:status()),
        ?F:toggle(hold_starter,false),
        await(fun() -> ?C:has_track(?F:id(4)) end),
        assert_live_release(),
        ?assertMatch(#{candidates:=4,cached_tracks:=0,charged_bytes:=0,
                       starter:=#{state:=ready,root:=?ROOT,releases:=2,tracks:=2,recordings:=1}},?C:status()),
        ?assertEqual(0,?F:count({starter_audio,?F:id(4)})),
        ?assertEqual(0,?F:count({fetch,?F:id(4)}))
    end).

missing_then_available_starter_recovers_test() ->
    with_store(fun(Opts) ->
        ?F:toggle(starter_offline,true),
        start(Opts#{autostart=>true,retry_ms=>200}),
        await(fun() -> ?F:count(starter_load)>0 andalso ?C:has_track(?F:id(3)) end),
        ?assertNot(?C:has_track(?F:id(4))),
        await(fun() -> maps:get(state,maps:get(starter,?C:status()))=:=retrying end),
        ?assertMatch(#{starter:=#{error:=starter_offline}},?C:status()),
        ?F:toggle(starter_offline,false),
        await(fun() -> ?C:has_track(?F:id(4)) end),
        ?assert(?F:count(starter_load)>=2),
        ?assertEqual(0,?F:count({starter_audio,?F:id(4)}))
    end).

bundled_audio_read_on_selection_and_reused_test() ->
    with_store(fun(Opts) ->
        start(Opts),
        Id=?F:id(4),
        await(fun() -> ?C:has_track(Id) end),
        ?assertEqual(0,?F:count({starter_audio,Id})),
        ?F:toggle(fetch_offline,true),
        {ok,T}=?C:prepare(Id,80),
        ?assertEqual(ok,?C:authorize(T)),
        ?assertMatch(#{last_fetch:=#{source:=starter_ipfs,id:=Id}},?C:status()),
        ?assertEqual({ok,?F:audio()},file:read_file(maps:get(local_path,T))),
        ?assertEqual(1,?F:count({starter_audio,Id})),
        stop(),
        ?F:toggle(starter_offline,true),
        start(Opts),
        ?assert(?C:has_track(Id)),
        ?assertEqual({ok,T},?C:prepare(Id,80)),
        ?assertMatch(#{last_fetch:=#{source:=cache,id:=Id}},?C:status()),
        ?assertEqual(1,?F:count({starter_audio,Id})),
        ?assertEqual(0,?F:count({fetch,Id})),
        ?assertEqual(1,?F:count({put,Id}))
    end).

disabled_starter_leaves_live_index_usable_test() ->
    with_store(fun(Opts) ->
        start(Opts#{starter_root=>false,autostart=>true}),
        await(fun() -> ?C:has_track(?F:id(3)) end),
        ?assertMatch(#{starter:=#{state:=disabled}},?C:status()),
        ?assertEqual(0,?F:count(starter_load)),
        ?assertNot(?C:has_track(?F:id(4)))
    end).

cold_match_waits_for_starter_with_paused_crawler_test() ->
    with_store(fun(Opts) ->
        ?F:toggle(hold_starter,true),
        start(Opts),
        DJOpts=maps:with([data_dir],Opts),
        {ok,DJ}=erm_dj:start_link(DJOpts#{ranking_backend=>erm}),
        try
            Parent=self(),
            spawn_link(fun() ->
                Progress=fun(scanning)->Parent!searching; (_)->ok end,
                Result=erm_dj_match:recommend(#{},[],8,Progress),
                Parent!{recommendations,Result}
            end),
            receive searching->ok after 1500->error(match_never_started) end,
            receive {recommendations,Premature}->error({empty_before_starter,Premature}) after 80->ok end,
            ?F:toggle(hold_starter,false),
            receive
                {recommendations,{ok,Rows}} ->
                    ?assert(lists:any(fun(T)->maps:get(id,T)=:=?F:id(4) end,Rows))
            after 2000 -> error(missing_recommendations) end,
            ?assertEqual(0,?F:count({starter_audio,?F:id(4)}))
        after gen_server:stop(DJ) end
    end).

changing_root_removes_only_seed_rows_test() ->
    with_store(fun(Opts) ->
        start(Opts),
        await(fun() -> ?C:has_track(?F:id(4)) end),
        ok=?C:index(),
        await(fun() -> ?C:has_track(?F:id(3)) end),
        assert_live_release(),
        stop(),
        Alternate= <<"QmWHHJFyPT9yQhPsgVdUAuV8WfrwCYnhgE3uxeLutuahSw">>,
        start(Opts#{starter_root=>Alternate}),
        await(fun() -> ?C:has_track(?F:id(5)) end),
        ?assertNot(?C:has_track(?F:id(4))),
        assert_live_release(),
        stop(),
        start(Opts#{starter_root=>false}),
        ?assertNot(?C:has_track(?F:id(5))),
        assert_live_release(),
        Loads=?F:count(starter_load),
        stop(),
        start(Opts#{starter_root=>Alternate}),
        await(fun() -> ?C:has_track(?F:id(5)) end),
        ?assert(?F:count(starter_load)>Loads),
        ?assertNot(?C:has_track(?F:id(4))),
        assert_live_release()
    end).

missing_starter_media_falls_back_to_archive_test() ->
    with_store(fun(Opts) ->
        start(Opts), Id=?F:id(4),
        await(fun() -> ?C:has_track(Id) end),
        ?F:toggle(damaged_starter_audio,true),
        ?assertMatch({ok,#{id:=Id}},?C:prepare(Id,30)),
        ?assertEqual(1,?F:count({starter_audio,Id})),
        ?assertEqual(1,?F:count({fetch,Id})),
        ?assertEqual(1,?F:count({put,Id}))
    end).

assert_live_release() ->
    {ok,Release}=?C:release(?F:id(101)),
    ?assertEqual(<<"Album 1">>,maps:get(title,Release)).

%% Point ERM_TEST_STARTER_API at a disposable Kubo with the original starter
%% CAR imported. Crawling is paused and calls to the archive provider fail.
real_pinned_root_test_() ->
    case os:getenv("ERM_TEST_STARTER_API") of
        false -> [];
        Api -> {timeout,120,fun() -> real_pinned_root(Api) end}
    end.

real_pinned_root(Api) ->
    with_store(fun(Opts) ->
        ?F:toggle(fetch_offline,true),
        ?assert(recursive_pin(Api)),
        Car=filename:join(maps:get(data_dir,Opts),"snapshot.car"),
        Real=maps:without([starter_module,starter_root],Opts#{ipfs_api=>Api,ipfs_module=>erm_dj_ipfs,
                                                            starter_car_path=>Car}),
        Bytes=19486720,Charge=erm_dj_ipfs:charge(Bytes),
        start(Real#{quota_bytes=>Charge}),
        await(fun() -> maps:get(candidates,?C:status())=:=205 end,60000),
        ?assertMatch(#{releases:=27,indexed_tracks:=205,charged_bytes:=0,cached_tracks:=0,
                       pages_done:=0,starter:=#{state:=ready,pin:=recursive,root:=?ROOT,
                           releases:=27,total_releases:=27,tracks:=205,recordings:=1}},?C:status()),
        {ok,Rows}=?C:candidates(),
        [Id]=[I || #{id:=I,artist:=<<"Code Therapy">>,title:=<<"Existence">>} <- Rows],
        play_pinned_source_request(Id,maps:get(data_dir,Opts)),
        {ok,T}=?C:prepare(Id,100),
        ?assertEqual(ok,?C:authorize(T)),
        ?assertEqual(?MEDIA,maps:get(ipfs_cid,T)),
        {ok,Bin}=file:read_file(maps:get(local_path,T)),
        ?assertEqual(Bytes,byte_size(Bin)),
        ?assertEqual(<<"7294cb16071ec1bff307a540c952260516eebdf52da48f4993e34b9adce3948d">>,
                     binary:encode_hex(crypto:hash(sha256,Bin),lowercase)),
        ?assertMatch(#{charged_bytes:=Charge,cached_tracks:=1},?C:status()),
        ?assertEqual({ok,T},?C:prepare(Id,100)),
        await(fun() -> maps:get(state,maps:get(car_export,?C:status()))=:=ready end,20000),
        ?assertMatch(#{car_export:=#{status:=created,bytes:=N,path:=Car,root:=?ROOT}} when N>=Bytes,
                     ?C:status()),
        stop(),
        start(Real#{quota_bytes=>1}),
        await(fun() -> maps:get(cached_tracks,?C:status())=:=0 end,10000),
        ?assert(?C:has_track(Id)),
        ?assertNot(filelib:is_regular(maps:get(local_path,T))),
        ?assertMatch({error,_},?C:prepare(Id,100)),
        ?assertEqual(0,?F:count({fetch,Id})),
        ?assert(recursive_pin(Api)),
        await(fun() -> maps:get(state,maps:get(car_export,?C:status()))=:=ready end,20000),
        ?assertMatch(#{car_export:=#{state:=ready,status:=existing,root:=?ROOT,path:=Car}},?C:status())
    end).

%% Prefer the bundled starter recording through the public ranking policy.
%% The remaining snapshot entries have metadata only on this offline daemon.
play_pinned_source_request(Id,Dir) ->
    _=ets:new(dj_playback_fixture,[named_table,public]),
    {ok,DJ}=erm_dj:start_link(#{data_dir=>Dir}),
    try
        ok=erm_dj:set_policy(#{seed_ids=>[Id]}),
        {ok,Session}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,queue_depth=>1}),
        try
            ok=erm_dj_session:request(<<"play ektoplasm tracks">>),
            await(fun()->
                case erm_dj_session:status() of
                    #{phase:=playing}->true;
                    #{phase:=error,last_error:=Why}->error({play_failed,Why});
                    _->false
                end
            end,30000),
            #{backend:=Ranker}=erm_dj_engine:status(#{}),
            #{context:=#{source:=ektoplazm},current:=#{id:=Id,source:=ektoplazm_catalog,
                reasons:=#{backend:=Ranker},title:=<<"Existence">>,path:=Path,ipfs_cid:=?MEDIA}}=
                    erm_dj_session:status(),
            [{entry,1,Loaded,<<"mp3">>}]=ets:lookup(dj_playback_fixture,entry),
            ?assertEqual(Path,unicode:characters_to_binary(Loaded)),
            ?assertMatch(#{last_fetch:=#{id:=Id,source:=starter_ipfs}},?C:status())
        after gen_server:stop(Session) end
    after gen_server:stop(DJ),ets:delete(dj_playback_fixture) end.

recursive_pin(Api) ->
    {ok,_}=application:ensure_all_started(inets),
    URL=Api++"/api/v0/pin/ls?type=recursive&arg="++binary_to_list(?ROOT),
    {ok,{{_,200,_},_,Json}}=httpc:request(post,{URL,[],"",<<>>},
                                           [{timeout,5000}],[{body_format,binary}]),
    #{<<"Keys">>:=Keys}=jsx:decode(Json,[return_maps]),
    maps:get(<<"Type">>,maps:get(?ROOT,Keys))=:=<<"recursive">>.

with_store(Fun) ->
    Dir=filename:join(os:getenv("TMPDIR","/tmp"),"ecdj-seed-"++
                      binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok=file:make_dir(Dir),
    _=?F:start(),
    Opts=#{data_dir=>Dir,provider_module=>?F,ipfs_module=>?F,media_module=>?F,
           starter_module=>?F,starter_root=>?ROOT,min_free_bytes=>0,autostart=>false,
           retry_ms=>25,page_interval_ms=>2},
    try Fun(Opts) after stop(),ets:delete(?F),file:del_dir_r(Dir) end.

start(Opts) ->
    {ok,Pid}=?C:start_link(Opts),unlink(Pid).
stop() ->
    case whereis(?C) of undefined -> ok; Pid -> gen_server:stop(Pid) end.

await(Fun) -> await(Fun,3000).
await(Fun,Ms) -> until(Fun,erlang:monotonic_time(millisecond)+Ms).
until(Fun,Deadline) ->
    case Fun() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error({timed_out,?C:status()});
                false -> timer:sleep(10),until(Fun,Deadline)
            end
    end.
-endif.
