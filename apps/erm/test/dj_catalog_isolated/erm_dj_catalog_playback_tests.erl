-module(erm_dj_catalog_playback_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.escript").
-else.
-export([probe/2]).
-define(F,erm_dj_catalog_fixture).

catalog_to_autonomous_playback_test() ->
    with_catalog(fun(_) ->
        Goa=?F:id(2),
        ok=erm_dj:set_policy(#{preferred_tags=>[<<"goa">>]}),
        {ok,[#{id:=Goa,source:=ektoplazm_catalog}]}=erm_dj:recommend(#{},1),
        ?assertEqual(0,?F:count({fetch,Goa})),
        {ok,_}=erm_dj_session:start_link(#{observe_player=>false}),
        ok=erm_dj_session:enable(true),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        #{current:=#{id:=Goa,path:=Path,ipfs_cid:=<<"QmFixtureAudio">>},queue:=[Next|_]}=erm_dj_session:status(),
        [{entry,1,Loaded,<<"mp3">>}]=ets:lookup(dj_playback_fixture,entry),
        ?assertEqual(Path,unicode:characters_to_binary(Loaded)),
        ?assertEqual({ok,?F:audio()},file:read_file(Loaded)),
        ?assertEqual([],playlist:all()),
        ?assertEqual(1,?F:count({fetch,Goa})),?assertEqual(1,?F:count({put,Goa})),
        NextId=maps:get(id,Next),
        until(fun()->ets:member(dj_playback_fixture,staged) end),
        ?assertEqual(1,?F:count({put,NextId})),
        ok=erm_mpv_proc:finish_current(),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{id:=NextId}}->true;_->false end end),
        ?assertEqual(1,?F:count({fetch,NextId})),
        ?assertEqual(2,ets:lookup_element(dj_playback_fixture,count,2)),
        ok=erm_dj:rate(Goa,2)
    end).

corrupt_next_track_is_repaired_without_interrupting_current_test_() ->
    [{lists:concat(["repair cached next with prefetch_limit ",Limit]),
      fun()->repair_cached_next(Limit) end} || Limit<-[0,1]].

repair_cached_next(Limit) ->
    with_catalog(fun(_) ->
        {ok,[#{id:=First},#{id:=Second}|_]}=
            erm_dj_match:recommend(#{source=>ektoplazm},[],3),
        {ok,_}=erm_dj_catalog:prepare(First,90),
        {ok,Old}=erm_dj_catalog:prepare(Second,80),
        ok=file:write_file(maps:get(local_path,Old),<<"damaged next-track audio">>),
        ?F:toggle(hold_fetch,true),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>Limit}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        ?assertMatch(#{current:=#{id:=First}},erm_dj_session:status()),
        case Limit of
            0 -> ok;
            _ -> until(fun()->?F:count({fetch,Second})=:=2 end)
        end,
        ok=erm_dj_session:next(),
        until(fun()->?F:count({fetch,Second})=:=2 end),
        %% Next promotes the existing preparation; repeated clicks neither
        %% abandon it nor stop the old recording while repair is in flight.
        ok=erm_dj_session:next(),
        ?assertMatch(#{current:=#{id:=First}},erm_dj_session:status()),
        ?assertEqual(1,ets:lookup_element(dj_playback_fixture,count,2)),
        ?F:toggle(hold_fetch,false),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{id:=Second}}->true; _->false end end),
        ?assertEqual(2,?F:count({fetch,Second})),
        ?assertEqual(2,ets:lookup_element(dj_playback_fixture,count,2)),
        ?assertEqual(ok,erm_dj_media:verify_track(Old))
    end).

staged_prefetch_promotes_reservation_to_playback_protection_test() ->
    with_catalog(fun(_) ->
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>1}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until(fun()->case erm_dj_session:status() of
            #{prefetch:=#{ready:=1,staged:=#{id:=_}}}->true; _->false end end),
        #{prefetch:=#{staged:=#{id:=Next}}}=erm_dj_session:status(),
        {ok,T}=erm_dj_catalog:cached_track(Next),
        %% Another caller must not replace bytes already handed to MPV, even
        %% when this is the last/full prefetch slot and no later fetch starts.
        Broken = <<"damaged staged audio">>,
        ok=file:write_file(maps:get(local_path,T),Broken),
        ?assertEqual({error,protected_cache_changed},erm_dj_catalog:prepare(Next,90)),
        ?assertEqual({ok,Broken},file:read_file(maps:get(local_path,T))),
        ?assertEqual(1,?F:count({fetch,Next})),
        ?assertEqual(0,?F:count({drop,Next}))
    end).

previous_releases_discarded_successor_with_a_two_track_quota_test() ->
    Quota=2*erm_dj_ipfs:charge(byte_size(?F:audio())),
    with_catalog(#{quota_bytes=>Quota},fun(_) ->
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>1}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,prefetch:=#{staged:=#{id:=_}}}->true; _->false end end),
        #{current:=#{id:=First},queue:=[#{id:=Second},#{id:=Third}|_]}=erm_dj_session:status(),
        ok=erm_dj_session:next(),
        until(fun()->case erm_dj_session:status() of
            #{current:=#{id:=Second},prefetch:=#{staged:=#{id:=Third}}}->true; _->false end end),
        ?assertEqual(lists:sort([Second,Third]),lists:sort(erm_dj_catalog:cached_ids())),
        ok=erm_dj_session:previous(),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{id:=First}}->true; _->false end end),
        ?assertEqual(2,?F:count({fetch,First})),
        ?assertEqual(lists:sort([First,Second]),lists:sort(erm_dj_catalog:cached_ids())),
        ?assertMatch(#{charged_bytes:=Quota,quota_bytes:=Quota},erm_dj_catalog:status())
    end).

resident_wins_a_broad_request_without_fetching_test() ->
    with_catalog(fun(_) ->
        {ok,[_,_,#{id:=Resident}]}=erm_dj_match:recommend(#{source=>ektoplazm},[],3),
        {ok,_}=erm_dj_catalog:prepare(Resident,0),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>0}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        ?assertMatch(#{current:=#{id:=Resident}},erm_dj_session:status()),
        ?assertEqual(1,lists:sum([?F:count({fetch,?F:id(I)}) || I<-[1,2,3]]))
    end).

cached_only_rotates_without_fetch_or_repair_test() ->
    with_catalog(fun(_) ->
        [A,B,C]=[?F:id(I) || I<-[1,2,3]],
        {ok,_}=erm_dj_catalog:prepare(A,0),
        {ok,_}=erm_dj_catalog:prepare(B,0),
        ?F:toggle(fetch_offline,true),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks cached only">>),
        lists:foreach(fun(_) ->
            until(fun()->case erm_dj_session:status() of
                #{phase:=playing,context:=#{cached_only:=true},prefetch:=#{staged:=#{}}}->true;
                _->false end end),
            #{current:=#{id:=Old}}=erm_dj_session:status(),
            ok=erm_mpv_proc:finish_current(),
            until(fun()->case erm_dj_session:status() of
                #{current:=#{id:=New}}->New=/=Old; _->false end end)
        end,lists:seq(1,4)),
        ?assertEqual([1,1,0],[?F:count({fetch,Id}) || Id<-[A,B,C]])
    end).

cache_only_miss_keeps_previous_and_next_local_test() ->
    with_catalog(#{quota_bytes=>erm_dj_ipfs:charge(byte_size(?F:audio()))},fun(_) ->
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>0}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        #{current:=#{id:=First},queue:=[#{id:=Second}|_]}=erm_dj_session:status(),
        whereis(erm_dj_session)!{dj_mpv_event,#{<<"event">>=><<"end-file">>,
                                 <<"playlist_entry_id">>=>1,<<"reason">>=><<"eof">>}},
        until(fun()->case erm_dj_session:status() of
            #{current:=#{id:=Second},phase:=playing}->true; _->false end end),
        ?assertEqual([Second],erm_dj_catalog:cached_ids()),
        ok=erm_dj_session:request(<<"play forest from ektoplazm cached only">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=error end),
        ?assertMatch(#{enabled:=true,context:=#{cached_only:=true}},erm_dj_session:status()),
        ok=erm_dj_session:request(<<"previous">>),
        until(fun()->not maps:get(busy,erm_dj_session:status()) end),
        ?assertMatch(#{last_error:={catalog_fetch,not_cached},current:=#{id:=Second}},erm_dj_session:status()),
        ok=erm_dj_session:next(),
        until(fun()->not maps:get(busy,erm_dj_session:status()) end),
        ?assertEqual(1,?F:count({fetch,First})),
        ?assertEqual(2,lists:sum([?F:count({fetch,?F:id(I)}) || I<-[1,2,3]]))
    end).

zero_prefetch_keeps_future_tracks_metadata_only_test() ->
    with_catalog(fun(_) ->
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>0}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        #{current:=#{id:=First},queue:=[#{id:=Second},#{id:=Third}],
          prefetch:=#{limit:=0,ready:=0,staged:=undefined}}=erm_dj_session:status(),
        ?assertEqual([First],erm_dj_catalog:cached_ids()),
        ?assertEqual(0,?F:count({fetch,Second})),
        ?assertEqual(0,?F:count({fetch,Third})),
        ?assertNot(ets:member(dj_playback_fixture,staged)),
        ok=erm_dj_session:next(),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{id:=Second}}->true; _->false end end),
        ?assertEqual(1,?F:count({fetch,Second})),
        ?assertEqual(0,?F:count({fetch,Third}))
    end).

foreground_selection_has_priority_over_speculative_cache_test_() ->
    [{lists:concat(["foreground can evict future cached audio, prefetch_limit ",Limit]),
      fun()->foreground_evicts_unprepared_track(Limit) end} || Limit<-[0,2]].

foreground_evicts_unprepared_track(Limit) ->
    with_catalog(#{quota_bytes=>erm_dj_ipfs:charge(byte_size(?F:audio()))},fun(_) ->
        %% Explicit genre outranks a resident outside that genre.
        First=?F:id(1),Third=?F:id(3),
        {ok,_}=erm_dj_catalog:prepare(Third,0),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>Limit}),
        ok=erm_dj_session:request(<<"play ambient from ektoplazm">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        ?assertMatch(#{current:=#{id:=First}},erm_dj_session:status()),
        ?assertEqual([First],erm_dj_catalog:cached_ids()),
        ?assertEqual(1,?F:count({drop,Third}))
    end).

two_track_lookahead_refills_within_quota_test() ->
    Quota=3*erm_dj_ipfs:charge(byte_size(?F:audio())),
    with_catalog(#{quota_bytes=>Quota},fun(_) ->
        ?F:toggle(large_catalog,true), ok=erm_dj_catalog:refresh(),
        until(fun()->maps:get(candidates,erm_dj_catalog:status())=:=20 end),
        ok=erm_dj:set_policy(#{excluded_tags=>[<<"goa">>,<<"morning">>]}),
        {ok,Rows}=erm_dj_match:recommend(#{source=>ektoplazm},[],8),
        [First,Second,Third,Fourth|_]=[Id || #{id:=Id}<-Rows],
        %% A previously cached release excluded by policy stays evictable.
        Fifth=?F:id(6),
        ?assertNot(lists:any(fun(T)->maps:get(id,T)=:=Fifth end,Rows)),
        {ok,_}=erm_dj_catalog:prepare(Fifth,0),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,
                                           queue_depth=>6,prefetch_limit=>2}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until(fun()->lists:sort(erm_dj_catalog:cached_ids())=:=lists:sort([First,Second,Third]) end),
        ?assertEqual(0,?F:count({fetch,Fourth})),
        ?assertEqual(0,?F:count({fetch,?F:id(2)})),
        ?assertMatch(#{phase:=playing,current:=#{id:=First},queue:=[#{id:=Second},#{id:=Third}|_]},
                     erm_dj_session:status()),
        until(fun()->ets:member(dj_playback_fixture,staged) end),
        ok=erm_dj_session:next(),
        until(fun()->lists:sort(erm_dj_catalog:cached_ids())=:=lists:sort([Second,Third,Fourth]) end),
        ?assertEqual(1,?F:count({fetch,Second})), ?assertEqual(1,?F:count({fetch,Third})),
        ?assertEqual(1,?F:count({fetch,Fourth})), ?assertEqual(1,?F:count({fetch,Fifth})),
        ?assertEqual(0,?F:count({drop,Second})), ?assertEqual(0,?F:count({drop,Third})),
        ?assertMatch(#{phase:=playing,current:=#{id:=Second}},erm_dj_session:status()),
        ?assertMatch(#{charged_bytes:=Quota,quota_bytes:=Quota},erm_dj_catalog:status())
    end).

unmatched_request_preserves_auto_and_typed_next_test() ->
    with_catalog(fun(_) ->
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        until_observed({initial_mix,playing},fun erm_dj_session:status/0,
            fun(S)->maps:get(phase,S)=:=playing end),
        #{current:=#{id:=First},queue:=[#{id:=Second}|_]=Queue,context:=Mix}=erm_dj_session:status(),
        ok=erm_dj_session:request(<<"play morning from ektoplazm">>),
        until_observed({unmatched_request,error},fun erm_dj_session:status/0,
            fun(S)->maps:get(phase,S)=:=error end),
        #{current:=#{id:=First},last_error:={no_matching_tracks,#{request:=#{tags:=[<<"morning">>]}}}}=
            erm_dj_session:status(),
        ?assertEqual(1,ets:lookup_element(dj_playback_fixture,count,2)),
        %% A rejected request leaves an active mix on Auto. Drive a real
        %% transition in the fixture rather than asking the listener to skip.
        ?assertEqual(Queue,maps:get(queue,erm_dj_session:status())),
        ?assertMatch(#{enabled:=true},erm_dj_session:status()),
        until(fun()->case erm_dj_session:status() of
            #{prefetch:=#{staged:=#{id:=Second}}}->true; _->false end end),
        ok=erm_mpv_proc:finish_current(),
        until_observed({auto_advance,Second,Mix},fun erm_dj_session:status/0,
            fun(S)->case S of
                #{phase:=playing,current:=#{id:=Second},context:=Mix}->true;
                _->false
            end end),
        %% Typed Next consumes the same queue as the transport.
        [_,#{id:=Third}|_]=Queue,
        ok=erm_dj_session:request(<<"next">>),
        until_observed({typed_next,Third},fun erm_dj_session:status/0,
            fun(S)->case S of
                #{phase:=playing,current:=#{id:=Third}}->true;
                _->false
            end end)
    end).

typed_next_during_retiring_append_test_() ->
    [{lists:flatten(io_lib:format("typed Next resumes after retiring append: ~p",[Result])),
      fun()->next_during_retiring_append(Result) end}
     || Result<-[ok,{error,cancelled}]].

next_during_retiring_append(Result) ->
    with_catalog(fun(_) ->
        Ref=make_ref(),
        true=ets:insert(dj_playback_fixture,{stage_gate,self(),Ref}),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false,prefetch_limit=>1}),
        ok=erm_dj_session:request(<<"play ektoplazm tracks">>),
        Worker=receive {stage_waiting,Ref,Pid}->Pid
               after 3000->error(append_not_started) end,
        try
            #{phase:=playing,current:=#{id:=First},queue:=[#{id:=Second},#{id:=Third}|_],
              context:=Mix}=erm_dj_session:status(),
            ok=erm_dj_session:request(<<"next">>),
            %% The typed intent has retired the append and is waiting for its
            %% exact result. Do not release it until that demand is registered.
            until_observed({waiting_for_retiring_append,Second},fun erm_dj_session:status/0,
                fun(S)->case S of
                    #{phase:=thinking,stage:=loading_player,busy:=true,
                      last_request:=<<"next">>,current:=#{id:=First},preparing:=undefined}->true;
                    _->false
                end end),
            ?assertEqual(1,ets:lookup_element(dj_playback_fixture,count,2)),
            Worker!{release_stage,Ref,Result},
            until_observed({resumed_after_retiring_append,Second},fun erm_dj_session:status/0,
                fun(S)->case S of
                    #{phase:=playing,busy:=false,current:=#{id:=Second},context:=Mix,
                      queue:=[#{id:=Third}|_]}->true;
                    _->false
                end end),
            ?assertEqual(2,ets:lookup_element(dj_playback_fixture,count,2)),
            ?assertEqual(1,?F:count({fetch,Second}))
        after
            Worker!{release_stage,Ref,{error,cancelled}}
        end
    end).

first_failed_request_waits_for_explicit_next_before_playing_from_source_test() ->
    with_catalog(fun(_) ->
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false}),
        ok=erm_dj_session:request(<<"play morning from ektoplazm">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=error end),
        ?assertEqual(undefined,maps:get(current,erm_dj_session:status())),
        ?assertEqual([],ets:lookup(dj_playback_fixture,count)),
        ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),
            <<"Next to browse Ektoplazm">>)),
        ok=erm_dj_session:next(),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{source:=ektoplazm_catalog},context:=#{source:=ektoplazm}=C}
                when map_size(C)=:=1 -> true;
            _ -> false end end)
    end).

progressive_chill_queues_tracks_matching_both_styles_test() ->
    with_catalog(fun(_) ->
        ?F:toggle(large_catalog,true),
        ok=erm_dj_catalog:refresh(),
        until(fun()->maps:get(candidates,erm_dj_catalog:status())=:=20 end),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false}),
        ok=erm_dj_session:request(<<"progressive chill from ektoplazm">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        #{context:=#{tags:=Tags},current:=#{id:=First},queue:=[#{id:=Next}]}=erm_dj_session:status(),
        ?assertEqual([<<"downtempo">>,<<"progressive">>],lists:sort(Tags)),
        ?assertEqual(lists:sort([?F:id(10),?F:id(11)]),lists:sort([First,Next])),
        ok=erm_dj_session:next(),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{id:=Next}}->true; _->false end end),
        %% Refilling this two-recording mix rotates to the other eligible track.
        %% A rejected request must preserve that selection for Next.
        until(fun()->case maps:get(queue,erm_dj_session:status()) of
            [#{id:=First}]->true; _->false end end),
        ok=erm_dj_session:request(<<"play forest from ektoplazm">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=error end),
        ok=erm_dj_session:next(),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{id:=First},context:=#{tags:=Tags}} -> true;
            _ -> false end end)
    end).

misspelled_progressive_request_plays_from_catalog_test() ->
    with_catalog(fun(_) ->
        ?F:toggle(large_catalog,true),
        ok=erm_dj_catalog:refresh(),
        until(fun()->maps:get(candidates,erm_dj_catalog:status())=:=20 end),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false}),
        Text = <<"play progessive from ektoplasm">>,
        ok=erm_dj_session:request(Text),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        #{planner:=local,last_request:=Text,context:=#{source:=ektoplazm,tags:=[<<"progressive">>]},
          current:=Current,queue:=Queue}=erm_dj_session:status(),
        ?assertMatch([_|_],Queue),
        lists:foreach(fun(T) ->
            ?assertEqual(ektoplazm_catalog,maps:get(source,T)),
            ?assert(lists:member(<<"progressive">>,maps:get(tags,T)))
        end,[Current|Queue])
    end).

progressive_morning_request_queues_only_both_styles_test() ->
    with_catalog(fun(_) ->
        ?F:toggle(large_catalog,true),
        ok=erm_dj_catalog:refresh(),
        until(fun()->maps:get(candidates,erm_dj_catalog:status())=:=20 end),
        Matching=lists:sort([?F:id(6),?F:id(7)]),
        SingleStyle=[?F:id(8),?F:id(9)],
        ok=erm_dj:set_policy(#{seed_ids=>SingleStyle}),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false}),
        ok=erm_dj_session:request(<<"play progressive morning from ektoplasm">>),
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        #{context:=#{source:=ektoplazm,tags:=Tags},current:=#{id:=Current},
          queue:=[#{id:=Next}]}=erm_dj_session:status(),
        ?assertEqual([<<"morning">>,<<"progressive">>],lists:sort(Tags)),
        ?assertEqual(Matching,lists:sort([Current,Next])),
        ok=erm_dj_session:next(),
        until(fun()->case erm_dj_session:status() of
            #{phase:=playing,current:=#{id:=Next},context:=#{source:=ektoplazm,tags:=Tags}} -> true;
            _ -> false
        end end),
        lists:foreach(fun(Id)->?assertEqual(0,?F:count({fetch,Id})) end,SingleStyle)
    end).

%% Run on the real playlist scan worker. Hold just the requested track
%% until the listener has started remote playback. No host tool or timer
%% determines when a local match becomes available.
probe(Args,65536) ->
    Path=lists:last(Args),
    case ets:take(dj_playback_fixture,{probe,Path}) of
        [] -> {ok,<<>>};
        [{_,Owner,Tag}] ->
            Mon=monitor(process,Owner),
            Owner!{Tag,probing,self()},
            try
                receive
                    {Tag,release} -> {ok,<<"TAG:artist=Local only\nTAG:title=Local only\n">>};
                    {'DOWN',Mon,process,Owner,_} -> {error,cancelled}
                after 4000 -> {error,timeout}
                end
            after demonitor(Mon,[flush]) end
    end.

cold_next_uses_catalog_while_local_scan_runs_test() ->
    with_catalog(fun(Root) ->
        Music=filename:join(Root,"music"), ok=file:make_dir(Music),
        Track=filename:join(Music,"local.flac"),
        ok=file:write_file(Track, <<"fixture">>),
        application:set_env(erm,media_dirs,[Music]),
        Owner=self(), Tag=make_ref(),
        true=ets:insert(dj_playback_fixture,{{probe,Track},Owner,Tag}),
        spawn(fun()->Owner!{Tag,erm_music_index:refresh()} end),
        Probe=receive
            {Tag,probing,Pid}->Pid;
            {Tag,Unexpected}->error({scan_did_not_probe,Unexpected})
        after 3000->error(probe_start_timeout) end,
        try
            spawn(fun()->Owner!{Tag,local,erm_dj_match:recommend(#{artist=><<"Local only">>},[],1)} end),
            {ok, _}=erm_dj_session:start_link(#{observe_player=>false}),
            ok=erm_dj_session:next(),
            until(fun()->case erm_dj_session:status() of
                #{phase:=playing,current:=#{source:=ektoplazm_catalog}} -> true;
                _ -> false
            end end),
            ?assertEqual(scanning,maps:get(phase,playlist:scan_status())),
            receive {Tag,local,R}->error({premature_local_result,R}) after 0->ok end
        after
            Probe!{Tag,release}
        end,
        receive {Tag,{ok,_}}->ok after 3000->error(local_index_timeout) end,
        receive {Tag,local,{ok,[#{source:=playlist}]}}->ok after 3000->error(missing_local_result) end,
        {ok,Mixed}=erm_dj_match:recommend(#{},[],8),
        ?assertEqual([ektoplazm_catalog,playlist],lists:usort([maps:get(source,T)||T<-Mixed]))
    end).

local_index_and_remote_catalog_recommendations_test() ->
    with_catalog(fun(Root) ->
        LocalPath=filename:join(Root,"owned.wav"),
        %% One sample of PCM keeps this fixture independent of metadata tools.
        PCM= <<"RIFF",38:32/little,"WAVEfmt ",16:32/little,1:16/little,
              1:16/little,8000:32/little,16000:32/little,2:16/little,16:16/little,
              "data",2:32/little,0:16>>,
        ok=file:write_file(LocalPath,PCM),
        {ok,1}=playlist:add_files([LocalPath]),
        {ok,[#{source:=playlist,id:=LocalId,path:=Path}]}=erm_music_index:select(#{}),
        ?assertEqual(unicode:characters_to_binary(LocalPath),Path),
        Generation=maps:get(generation,erm_music_index:status()),
        Goa=?F:id(2),
        {ok,All}=erm_dj_match:recommend(#{},[],8),
        ?assertEqual(lists:sort([LocalId,?F:id(1),Goa,?F:id(3)]),
                     lists:sort([maps:get(id,T)||T<-All])),
        ?assertMatch({ok,[#{source:=ektoplazm_catalog,id:=Goa}]},
                     erm_dj_match:recommend(#{tags=>[<<"goa">>]},[],8)),
        ?assertEqual(Generation,maps:get(generation,erm_music_index:status())),
        ?assertEqual(0,?F:count({fetch,Goa})),
        %% A source request must beat a conflicting preference for a local file.
        ok=erm_dj:set_policy(#{seed_ids=>[LocalId]}),
        ?assertMatch({ok,[#{id:=LocalId}]},erm_dj_match:recommend(#{},[],1)),
        {ok,_}=erm_dj_session:start_link(#{llm_enabled=>false,observe_player=>false}),
        ?F:toggle(hold_fetch,true),
        ok=erm_dj_session:request(<<"play ektoplasm tracks">>),
        try
            until(fun()->
                case erm_dj_session:status() of
                    #{stage:=fetching,busy:=true,preparing:=#{title:=Title,source:=ektoplazm_catalog}}
                        when byte_size(Title)>0 -> true;
                    _ -> false
                end
            end)
        after ?F:toggle(hold_fetch,false) end,
        until(fun()->maps:get(phase,erm_dj_session:status())=:=playing end),
        #{context:=#{source:=ektoplazm},current:=#{source:=ektoplazm_catalog},queue:=Queue}=
            erm_dj_session:status(),
        ?assertMatch([_|_],Queue),
        ?assert(lists:all(fun(T)->maps:get(source,T)=:=ektoplazm_catalog end,Queue))
    end).

stream_lease_protects_audio_without_replacing_desktop_queue_test() ->
    Quota=2*erm_dj_ipfs:charge(byte_size(?F:audio())),
    with_catalog(#{quota_bytes=>Quota},fun(_) ->
        Desktop=?F:id(1), Phone=?F:id(2), Incoming=?F:id(3),
        {ok,_}=erm_dj_catalog:prepare(Desktop,0),
        ok=erm_dj_catalog:set_queue(session,[Desktop]),
        {ok,Media}=erm_dj_catalog:prepare(Phone,0),
        ?assertEqual({ok,Media},erm_dj_catalog:cached_track(Phone)),
        {ok,Lease}=erm_dj_catalog:acquire_stream(Media),
        try
            ?assertMatch(#{active_streams:=1},erm_dj_catalog:status()),
            %% Both slots are reserved: the higher incoming score cannot
            %% evict either the desktop selection or the streaming recording.
            ?assertEqual({error,quota_exceeded},erm_dj_catalog:prepare(Incoming,100)),
            ?assertEqual(0,?F:count({fetch,Incoming})),
            ?assertEqual(0,?F:count({drop,Desktop})),
            ?assertEqual(0,?F:count({drop,Phone})),
            ?assertEqual([],playlist:all()),
            ?assertEqual([],ets:lookup(dj_playback_fixture,count))
        after ok=erm_dj_catalog:release_stream(Lease) end,
        ?assertMatch(#{active_streams:=0},erm_dj_catalog:status()),
        {ok,_}=erm_dj_catalog:prepare(Incoming,100),
        ?assertEqual(lists:sort([Desktop,Incoming]),lists:sort(erm_dj_catalog:cached_ids())),
        ?assertEqual(0,?F:count({drop,Desktop})),
        ?assertEqual(1,?F:count({drop,Phone})),
        %% Releasing an already released capability is harmless.
        ?assertEqual(ok,erm_dj_catalog:release_stream(Lease))
    end).

stream_lease_is_reclaimed_when_owner_dies_test() ->
    Quota=erm_dj_ipfs:charge(byte_size(?F:audio())),
    with_catalog(#{quota_bytes=>Quota},fun(_) ->
        First=?F:id(1), Next=?F:id(2), Parent=self(),
        {ok,Media}=erm_dj_catalog:prepare(First,0),
        {Owner,Monitor}=spawn_monitor(fun() ->
            {ok,Lease}=erm_dj_catalog:acquire_stream(Media),
            Parent!{stream_lease,self(),Lease},
            receive stop -> ok end
        end),
        Lease=receive {stream_lease,Owner,Value}->Value
              after 1000->error(missing_stream_lease) end,
        try
            ?assertEqual({error,not_lease_owner},erm_dj_catalog:release_stream(Lease)),
            ?assertEqual({error,quota_exceeded},erm_dj_catalog:prepare(Next,100)),
            exit(Owner,kill),
            receive {'DOWN',Monitor,process,Owner,killed}->ok
            after 1000->error(stream_owner_did_not_exit) end,
            until(fun()->maps:get(active_streams,erm_dj_catalog:status())=:=0 end),
            {ok,_}=erm_dj_catalog:prepare(Next,100),
            ?assertEqual([Next],erm_dj_catalog:cached_ids()),
            ?assertEqual(1,?F:count({drop,First}))
        after
            exit(Owner,kill),erlang:demonitor(Monitor,[flush])
        end
    end).

concurrent_stream_leases_have_independent_lifetimes_test() ->
    Quota=erm_dj_ipfs:charge(byte_size(?F:audio())),
    with_catalog(#{quota_bytes=>Quota},fun(_) ->
        First=?F:id(1), Next=?F:id(2),
        {ok,Media}=erm_dj_catalog:prepare(First,0),
        {ok,LeaseA}=erm_dj_catalog:acquire_stream(Media),
        {ok,LeaseB}=erm_dj_catalog:acquire_stream(Media),
        ?assertNotEqual(LeaseA,LeaseB),
        try
            ?assertMatch(#{active_streams:=2},erm_dj_catalog:status()),
            ok=erm_dj_catalog:release_stream(LeaseA),
            ?assertMatch(#{active_streams:=1},erm_dj_catalog:status()),
            ?assertEqual({error,quota_exceeded},erm_dj_catalog:prepare(Next,100)),
            ?assertEqual(0,?F:count({drop,First})),
            ok=erm_dj_catalog:release_stream(LeaseB),
            {ok,_}=erm_dj_catalog:prepare(Next,100),
            ?assertEqual([Next],erm_dj_catalog:cached_ids())
        after
            erm_dj_catalog:release_stream(LeaseA),
            erm_dj_catalog:release_stream(LeaseB)
        end
    end).

withdrawn_catalogue_audio_cannot_gain_new_stream_leases_test() ->
    with_catalog(fun(_) ->
        First=?F:id(1),
        {ok,Media}=erm_dj_catalog:prepare(First,0),
        ?assertEqual({error,stream_unavailable},
                     erm_dj_catalog:acquire_stream(Media#{sha256=><<"wrong-hash">>})),
        ?assertEqual({error,stream_unavailable},
                     erm_dj_catalog:acquire_stream(Media#{ipfs_cid=><<"wrong-cid">>})),
        {ok,Lease}=erm_dj_catalog:acquire_stream(Media),
        try
            ?F:toggle(withdraw_license,true),
            until(fun()->maps:get(crawl_state,erm_dj_catalog:status())=:=complete end),
            ok=erm_dj_catalog:refresh(),
            until(fun()->not erm_dj_catalog:has_track(First) end),
            ?assertMatch({error,_},erm_dj_catalog:cached_track(First)),
            ?assertEqual({error,stream_unavailable},erm_dj_catalog:acquire_stream(Media)),
            %% The existing reader remains protected until it releases the
            %% file. A new request can no longer authorize this old revision.
            ?assertEqual([First],erm_dj_catalog:cached_ids()),
            ?assertEqual(0,?F:count({drop,First}))
        after ok=erm_dj_catalog:release_stream(Lease) end,
        until(fun()->erm_dj_catalog:cached_ids()=:=[] end),
        ?assertEqual(1,?F:count({drop,First}))
    end).

subsonic_media_resolves_verified_catalogue_bytes_without_playing_test() ->
    with_catalog(fun(_) ->
        Id=?F:id(2),
        {ok,Tracks}=erm_dj_catalog:candidates(),
        [Track]=[T || #{id:=I}=T<-Tracks,I=:=Id],
        {ok,Path,<<"audio/mpeg">>,Cleanup}=erm_subsonic_media:resolve(Track),
        try
            ?assertEqual({ok,?F:audio()},file:read_file(Path)),
            ?assertMatch(#{active_streams:=1},erm_dj_catalog:status()),
            ?assertEqual(1,?F:count({fetch,Id})),
            ?assertEqual(1,?F:count({put,Id})),
            ?assertEqual([],playlist:all()),
            ?assertEqual([],ets:lookup(dj_playback_fixture,count)),
            ?assertEqual([],ets:lookup(dj_playback_fixture,entry))
        after ok=Cleanup() end,
        ?assertMatch(#{active_streams:=0},erm_dj_catalog:status()),
        %% The real adapter reuses verified cached bytes on the next request.
        {ok,Path,<<"audio/mpeg">>,Cleanup2}=erm_subsonic_media:resolve(Track),
        try ?assertEqual(1,?F:count({fetch,Id}))
        after ok=Cleanup2() end
    end).

subsonic_media_owner_exit_releases_production_lease_test() ->
    with_catalog(fun(_) ->
        Id=?F:id(2),Parent=self(),
        {ok,Tracks}=erm_dj_catalog:candidates(),
        [Track]=[T || #{id:=I}=T<-Tracks,I=:=Id],
        {Owner,Monitor}=spawn_monitor(fun() ->
            {ok,Path,<<"audio/mpeg">>,_Cleanup}=erm_subsonic_media:resolve(Track),
            Parent!{media_ready,self(),Path},
            receive stop -> ok end
        end),
        try
            receive {media_ready,Owner,Path}->?assertEqual({ok,?F:audio()},file:read_file(Path))
            after 2000->error(media_resolver_timeout) end,
            ?assertMatch(#{active_streams:=1},erm_dj_catalog:status()),
            exit(Owner,kill),
            receive {'DOWN',Monitor,process,Owner,killed}->ok
            after 1000->error(media_owner_did_not_exit) end,
            until(fun()->maps:get(active_streams,erm_dj_catalog:status())=:=0 end),
            ?assertEqual([],ets:lookup(dj_playback_fixture,count))
        after exit(Owner,kill),erlang:demonitor(Monitor,[flush]) end
    end).

subsonic_media_owner_exit_cancels_pending_catalogue_fetch_test() ->
    with_catalog(fun(_) ->
        Id=?F:id(2),
        {ok,Tracks}=erm_dj_catalog:candidates(),
        [Track]=[T || #{id:=I}=T<-Tracks,I=:=Id],
        ?F:toggle(hold_fetch,true),
        {Owner,Monitor}=spawn_monitor(fun()->erm_subsonic_media:resolve(Track) end),
        try
            until(fun()->?F:count({fetch,Id})=:=1 end),
            exit(Owner,kill),
            receive {'DOWN',Monitor,process,Owner,killed}->ok
            after 1000->error(media_owner_did_not_exit) end,
            until(fun()->
                Status=erm_dj_catalog:status(),
                maps:get(active_fetch,Status)=:=undefined andalso
                not lists:member(download,maps:get(jobs,Status))
            end),
            ?assertMatch(#{active_streams:=0},erm_dj_catalog:status()),
            ?assertEqual(0,?F:count({put,Id})),
            ?assertEqual([],erm_dj_catalog:cached_ids())
        after
            ?F:toggle(hold_fetch,false),exit(Owner,kill),erlang:demonitor(Monitor,[flush])
        end
    end).

subsonic_uncached_cover_requests_never_fetch_audio_test() ->
    with_catalog(fun(_) ->
        Id=?F:id(3),
        {ok,Tracks}=erm_dj_catalog:candidates(),
        [Track]=[T || #{id:=I}=T<-Tracks,I=:=Id],
        ?assertEqual(none,erm_subsonic_media:cover(Track)),
        ?assertEqual(0,?F:count({fetch,Id})),
        ?assertEqual(0,?F:count({put,Id})),
        ?assertEqual([],erm_dj_catalog:cached_ids()),
        ?assertMatch(#{active_streams:=0},erm_dj_catalog:status()),
        ?assertEqual([],ets:lookup(dj_playback_fixture,count))
    end).

subsonic_local_resolver_revalidates_identity_and_cache_aliases_test() ->
    with_catalog(fun(Root) ->
        Music=filename:join(Root,"owned"),
        ok=file:make_dir(Music),
        Path=filename:join(Music,"audio.mp3"),
        ok=file:write_file(Path,?F:audio()),
        {ok,1}=playlist:add_files([Path]),
        {ok,[Track=#{source:=playlist,path:=PublicPath}]}=erm_music_index:select(#{}),
        Before=playlist:current(),
        ?assertEqual({ok,PublicPath,<<"audio/mpeg">>},erm_subsonic_media:resolve(Track)),
        ?assertEqual(Before,playlist:current()),
        ?assertEqual({error,track_changed},
                     erm_subsonic_media:resolve(Track#{path=><<"/unindexed/file.mp3">>})),
        ?assertEqual({error,track_changed},
                     erm_subsonic_media:resolve(Track#{playlist_id=>not_an_indexed_id})),
        {ok,Managed}=erm_dj_catalog:prepare(?F:id(1),0),
        %% The lexical playlist path stays unchanged, but one ancestor now
        %% points at a managed recording. It must not bypass its licence/CID
        %% verification by posing as the old local file.
        ok=file:rename(Music,Music++"-original"),
        ok=file:make_symlink(filename:dirname(maps:get(local_path,Managed)),Music),
        ?assertEqual({error,track_changed},erm_subsonic_media:resolve(Track)),
        ?assertMatch(#{active_streams:=0},erm_dj_catalog:status()),
        ?assertEqual([],ets:lookup(dj_playback_fixture,count))
    end).

with_catalog(Fun) -> with_catalog(#{},Fun).

with_catalog(CatalogOpts,Fun) ->
    Root=filename:join(os:getenv("TMPDIR","/tmp"),
        "ecdj-playback-"++os:getpid()++"-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Root),
    Env=[{K,application:get_env(erm,K)} || K<-[dj,music_index,media_dirs,playlist_state_file,playlist_scan_interval_ms]],
    _=?F:start(),_=ets:new(dj_playback_fixture,[named_table,public]),
    try
        Opts=#{data_dir=>Root,ranking_backend=>erm},
        application:set_env(erm,dj,Opts),
        application:set_env(erm,music_index,#{path=>filename:join(Root,"music.index")}),
        application:set_env(erm,media_dirs,[]),
        application:set_env(erm,playlist_state_file,filename:join(Root,"playlist.term")),
        application:set_env(erm,playlist_scan_interval_ms,false),
        {ok,_}=playlist:start_link(),
        {ok,_}=erm_dj:start_link(Opts),
        {ok,_}=erm_music_index:start_link(),
        {ok,_}=erm_dj_catalog:start_link(maps:merge(Opts#{provider_module=>?F,media_module=>?F,
            ipfs_module=>?F,starter_root=>false,min_free_bytes=>1 bsl 20,
            page_interval_ms=>2},CatalogOpts)),
        until_observed({catalog_ready,expected_track_count,3},
            fun()->length(erm_dj:catalog_tracks()) end,fun(N)->N=:=3 end),
        Fun(Root)
    after
        lists:foreach(fun(M)->case whereis(M) of undefined->ok; P->gen_server:stop(P) end end,
                      [erm_dj_session,erm_dj_catalog,erm_music_index,erm_dj,playlist]),
        lists:foreach(fun({K,undefined})->application:unset_env(erm,K);
                         ({K,{ok,V}})->application:set_env(erm,K,V) end,Env),
        ets:delete(?F),ets:delete(dj_playback_fixture),file:del_dir_r(Root)
    end.

until(F) -> until(F,erlang:monotonic_time(millisecond)+3000).
until(F,Deadline) ->
    case F() of true->ok; false->
        case erlang:monotonic_time(millisecond)<Deadline of
            true->timer:sleep(10),until(F,Deadline);false->error(wait_timed_out)
        end
    end.

%% Capture the exact observation used by the predicate. Do not query
%% another process after the deadline, or extend/mask the original timeout.
until_observed(Stage,Observe,Ready) ->
    until_observed(Stage,Observe,Ready,erlang:monotonic_time(millisecond)+3000).
until_observed(Stage,Observe,Ready,Deadline) ->
    Observed=Observe(),
    case Ready(Observed) of
        true->ok;
        false->
            case erlang:monotonic_time(millisecond)<Deadline of
                true->timer:sleep(10),until_observed(Stage,Observe,Ready,Deadline);
                false->error({wait_timed_out,Stage,Observed})
            end
    end.
-endif.
