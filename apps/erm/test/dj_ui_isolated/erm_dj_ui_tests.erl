-module(erm_dj_ui_tests).
-include_lib("eunit/include/eunit.hrl").

status_without_starting_services_test()->
    Names=[erm_mpv,erm_mpv_proc,gtkgs,gtknode4],
    ?assert(lists:all(fun(N)->whereis(N)=:=undefined end,Names)),
    Status=erm_mpv:status(),
    ?assertEqual(not_started,maps:get(server,Status)),
    ?assertEqual(not_started,maps:get(ui,Status)),
    ?assert(lists:all(fun(N)->whereis(N)=:=undefined end,Names)).

close_during_startup_and_rebuild_test_()->{timeout,10,fun close_during_startup_and_rebuild/0}.
close_during_startup_and_rebuild()->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(dj_ui_owner,self()),
    persistent_term:put(dj_ui_ready,false),
    persistent_term:put(dj_ui_capture_create,true),
    persistent_term:put(dj_ui_block,false),
    application:unset_env(erm,erm_mpv_layout),
    application:unset_env(erm,erm_mpv_theme),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
        || N<-[gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        ok=erm_mpv:close(),
        Status=erm_mpv:status(),
        ?assertEqual(waiting,maps:get(ui,Status)),
        ?assertEqual(false,maps:get(show_requested,Status)),
        ?assertMatch({error,not_found},gtkgs:read(mpv_window,show)),
        persistent_term:put(dj_ui_ready,true),Player!build_ui,
        expect_created(false),
        await(fun()->gtkgs:read(mpv_window,show)=:=false end),
        ?assertEqual(hidden,maps:get(ui,erm_mpv:status())),
        %% Layout rebuilds must retain a close request at creation time too.
        ok=erm_mpv:set_layout(compact),expect_created(false),
        ok=erm_mpv:set_layout(listening),expect_created(false),
        ?assertEqual(false,gtkgs:read(mpv_window,show)),
        ok=erm_mpv:show(),
        ?assertEqual(true,gtkgs:read(mpv_window,show)),
        ?assertEqual(ready,maps:get(ui,erm_mpv:status())),
        receive {mpv_command,F,_}->error({diagnostic_changed_playback,F});
                {dj_action,F,_,_}->error({diagnostic_started_dj,F})
        after 20->ok end
    after
        gen_server:stop(Player),
        stop_workers(Workers),ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,
            [dj_ui_owner,dj_ui_ready,dj_ui_capture_create,dj_ui_block,dj_ui_status])
    end.

listening_session_test_()->{timeout,10,fun listening_session/0}.
listening_session()->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(dj_ui_owner,self()),
    persistent_term:put(dj_ui_block,false),
    application:unset_env(erm,erm_mpv_layout),
    application:unset_env(erm,erm_mpv_theme),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
        || N<-[gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        await(fun()->gtkgs:read(dj_request_entry,text)=:=[] end),
        ?assertEqual({error,not_found},gtkgs:read(playlist_list,items)),
        ?assertEqual(320,gtkgs:read(mpv_window,min_width)),
        %% Opening/reconnecting never submits a playback action.
        receive {mpv_command,F,_}->error({unexpected_startup_command,F});
                {dj_action,F,_,_}->error({unexpected_startup_action,F})
        after 30->ok end,
        send(Player,play_button),expect_action(toggle,[]),
        send(Player,next_button),expect_action(next,[]),
        receive legacy_next->error(legacy_next_used) after 10->ok end,
        send(Player,dj_mic_button),expect_action(listen,[]),
        %% Backend work cannot block native close/show controls.
        persistent_term:put(dj_ui_block,true),
        ok=gtkgs:config(dj_request_entry,[{text,<<"  Jazz by Alice at 90 BPM  ">>}]),
        send(Player,dj_request_button),
        Job=expect_action(request,[<<"Jazz by Alice at 90 BPM">>]),
        {Micros,ok}=timer:tc(fun erm_mpv:close/0),
        ?assert(Micros<300000),
        ?assertEqual(false,gtkgs:read(mpv_window,show)),
        Job!release,persistent_term:put(dj_ui_block,false),
        ok=erm_mpv:show(),
        persistent_term:put(dj_ui_status,#{phase=>listening,enabled=>true,
            message=><<"Listening now">>,current=>#{title=><<"Moonlight">>,
                artist=><<"Alice">>,genre=><<"Jazz">>,bpm=>90,
                source_url=><<"https://example.org/release">>,
                license=>#{id=><<"CC BY 4.0">>,url=><<"https://creativecommons.org/licenses/by/4.0/">>}}}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(dj_mic_button,label)=:="Cancel" end),
        ?assertEqual("Moonlight",gtkgs:read(now_playing,text)),
        ?assertEqual("Alice",gtkgs:read(dj_artist,text)),
        ?assertEqual("Jazz · 90 BPM · CC BY 4.0",gtkgs:read(dj_track_detail,text)),
        ?assertNotEqual(nomatch,binary:match(gtkgs:read(dj_artist,tooltip),
            <<"https://example.org/release">>)),
        send(Player,dj_auto_button),expect_action(enable,[false]),
        %% Switching view cannot restart, load, seek or pause MPV.
        ok=erm_mpv:set_layout(compact),
        await(fun()->gtkgs:read(playlist_list,items)=/= {error,not_found} end),
        ok=erm_mpv:set_layout(listening),
        await(fun()->gtkgs:read(dj_request_entry,text)=:=[] end),
        receive {mpv_command,F2,_}->error({view_changed_playback,F2}) after 20->ok end,
        Player!{mpv,status,#{pause=>false,idle_active=>false,path=><<"/song.flac">>,
            time_pos=>61,duration=>120,volume=>37}},
        await(fun()->gtkgs:read(play_button,label)=:="Pause" end),
        ?assertEqual("1:01",lists:flatten(gtkgs:read(elapsed_label,text))),
        ?assertEqual(37,gtkgs:read(volume_scale,value))
    after
        gen_server:stop(Player),
        stop_workers(Workers),
        ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,[dj_ui_owner,dj_ui_status,dj_ui_block])
    end.
catalog_progress_test_() -> {timeout,10,fun catalog_progress/0}.
catalog_progress() ->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(dj_ui_owner,self()),
    persistent_term:put(dj_ui_catalog,{wait,self()}),
    application:unset_env(erm,erm_mpv_layout),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
             || N <- [gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        Poll=receive {catalog_read,P} -> P after 1500 -> error(no_catalog_poll) end,
        %% Delayed Kubo/catalog work cannot block the session or GTK controls.
        ok=gtkgs:config(dj_request_entry,[{text,<<"play ektoplasm tracks">>}]),
        send(Player,dj_request_button), expect_action(request,[<<"play ektoplasm tracks">>]),
        persistent_term:put(dj_ui_status,#{phase=>thinking,stage=>fetching,busy=>true,
            preparing=>#{title=><<"Existence">>,artist=><<"Code Therapy">>},message=><<"Fetching Existence">>}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(status_label,text)=:= <<"Fetching Existence">> end),
        await(fun()->gtkgs:read(now_playing,text)=:="Existence" end),
        ?assertEqual("Fetching audio",gtkgs:read(playback_detail,text)),
        ?assertEqual("Code Therapy",gtkgs:read(dj_artist,text)),
        Snapshot=#{state=>running,indexed_tracks=>205,pages_done=>4,crawl_state=>indexing,
                   starter=>#{state=>loading,releases=>12,total_releases=>27},
                   jobs=>[download],fetch_queue=>2,charged_bytes=>1048576,quota_bytes=>10485760},
        persistent_term:put(dj_ui_catalog,Snapshot),
        Poll!{catalog_reply,Snapshot},
        await(fun()->gtkgs:read(dj_catalog_status,show)=:=true end),
        Text=gtkgs:read(dj_catalog_status,text),
        [?assertNotEqual(nomatch,binary:match(Text,Part)) ||
            Part <- [<<"205 tracks">>,<<"4 pages scanned">>,<<"12 of 27 releases">>,
                     <<"Fetching audio">>,<<"2 queued">>,<<"Cache 1.0 / 10 MiB">>]],
        Known = Snapshot#{active_fetch=>#{kind=>archive,bytes=>5242880,total_bytes=>41943040}},
        persistent_term:put(dj_ui_catalog,Known),
        Player!refresh_playlist,
        await(fun()->binary:match(gtkgs:read(dj_catalog_status,text),
                                   <<"Album download 5.0 / 40.0 MiB">>)=/=nomatch end),
        Chunked = Snapshot#{active_fetch=>#{kind=>preview,bytes=>1572864,total_bytes=>undefined}},
        persistent_term:put(dj_ui_catalog,Chunked),
        Player!refresh_playlist,
        await(fun()->binary:match(gtkgs:read(dj_catalog_status,text),
                                   <<"Preview download 1.5 MiB received">>)=/=nomatch end),
        persistent_term:put(dj_ui_status,#{phase=>playing,message=><<"Playing">>,
                                           queue=>[#{title=><<"Existence">>}]}),
        persistent_term:put(dj_ui_catalog,#{state=>disabled}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(dj_catalog_status,text)=:= <<"Ektoplazm catalog disabled in DJ settings.">> end),
        await(fun()->gtkgs:read(status_label,text)=:= <<"Playing\nUp next · Existence"/utf8>> end),
        ?assertEqual("Playing",gtkgs:read(playback_detail,text)),
        persistent_term:put(dj_ui_action_reply,{error,erm_not_started}),
        send(Player,dj_request_button), expect_action(request,[<<"play ektoplasm tracks">>]),
        Error = <<"Start the ERM user service to use the DJ.">>,
        await(fun()->gtkgs:read(status_label,text)=:=Error end),
        Player!refresh_playlist,
        _=erm_mpv:status(),
        receive after 30->ok end,
        ?assertEqual(Error,gtkgs:read(status_label,text)),
        persistent_term:put(dj_ui_action_reply,ok),
        send(Player,dj_request_button), expect_action(request,[<<"play ektoplasm tracks">>]),
        await(fun()->gtkgs:read(status_label,text)=:= <<"Playing\nUp next · Existence"/utf8>> end)
    after
        gen_server:stop(Player),stop_workers(Workers),ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,
            [dj_ui_owner,dj_ui_catalog,dj_ui_status,dj_ui_action_reply])
    end.

wait()->receive
    stop->ok;
    {'$gen_call',From,status}->gen_server:reply(From,#{ready=>true}),wait()
end.
stop_workers(Workers)->lists:foreach(fun(P)->
    Ref=monitor(process,P),exit(P,kill),
    receive {'DOWN',Ref,process,P,_}->ok after 1000->error(worker_did_not_stop) end
end,Workers).
expect_created(Show)->receive {tree_created,Actual}->?assertEqual(Show,Actual)
    after 1500->error(no_tree_created) end.
send(P,Name)->P!{gtkgs,Name,click,undefined,[]}.
expect_action(F,A)->receive {dj_action,F,A,P}->P after 1500->error({no_action,F,A}) end.
await(F)->await(F,100).
await(_,0)->error(timeout);
await(F,N)->case F() of true->ok;_->timer:sleep(10),await(F,N-1) end.
