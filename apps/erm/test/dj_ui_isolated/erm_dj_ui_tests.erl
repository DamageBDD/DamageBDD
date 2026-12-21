-module(erm_dj_ui_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.escript").
-else.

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

visualization_controls_test_()->{timeout,10,fun visualization_controls/0}.
visualization_controls()->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(dj_ui_owner,self()),
    application:unset_env(erm,erm_mpv_layout),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
             || N<-[gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        await(fun()->gtkgs:read(dj_scene_name,text)=:="Orbit" end),
        ?assertEqual("Previous visualization",gtkgs:read(dj_scene_prev,accessible_label)),
        ?assertEqual("Next visualization",gtkgs:read(dj_scene_next,accessible_label)),
        lists:foreach(fun({Button,Mode,Name})->
            ?assert(gtkgs:read(Button,min_width)>=44),
            send(Player,Button),
            await(fun()->gtkgs:read(dj_scene_name,text)=:=Name end),
            ?assertEqual(Mode,gtkgs:read(dj_now,orbit_scene))
        end,[{dj_scene_prev,2,"Prism"},{dj_scene_next,0,"Orbit"},{dj_scene_next,1,"Aurora"}]),
        ok=erm_mpv:close(),send(Player,dj_scene_prev),ok=erm_mpv:show(),
        ?assertEqual("Aurora",gtkgs:read(dj_scene_name,text)),
        ok=erm_mpv:set_layout(compact),
        await(fun()->gtkgs:read(playlist_list,items)=/= {error,not_found} end),
        ok=erm_mpv:set_layout(listening),
        await(fun()->gtkgs:read(dj_scene_name,text)=:="Aurora" end),
        ?assertEqual(1,gtkgs:read(dj_now,orbit_scene)),
        receive {mpv_command,F,_}->error({scene_changed_playback,F});
                {dj_action,F,_,_}->error({scene_submitted_request,F})
        after 20->ok end
    after
        gen_server:stop(Player),stop_workers(Workers),ets:delete(dj_ui_widgets),
        persistent_term:erase(dj_ui_owner)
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
        ?assertEqual("Voice settings",gtkgs:read(dj_voice_settings,accessible_label)),
        send(Player,dj_voice_settings),
        receive opened_voice_settings -> ok after 1000 -> error(settings_not_opened) end,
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
        VoiceRef=make_ref(),
        persistent_term:put(dj_ui_status,#{phase=>listening,enabled=>true,mic_ref=>VoiceRef,mic_level=>0.0,
            message=><<"Listening now">>,current=>#{title=><<"Moonlight">>,
                artist=><<"Alice">>,genre=><<"Jazz">>,bpm=>90,
                source_url=><<"https://example.org/release">>,
                license=>#{id=><<"CC BY 4.0">>,url=><<"https://creativecommons.org/licenses/by/4.0/">>}}}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(dj_mic_button,accessible_label)=:="Cancel music request" end),
        ?assertEqual("Moonlight",gtkgs:read(now_playing,text)),
        ?assertEqual("Alice",gtkgs:read(dj_artist,text)),
        ?assertEqual(90,gtkgs:read(dj_now,orbit_bpm)),
        ?assertEqual("Jazz · 90 BPM · CC BY 4.0",gtkgs:read(dj_track_detail,text)),
        ?assertNotEqual(nomatch,binary:match(gtkgs:read(dj_artist,tooltip),
            <<"https://example.org/release">>)),
        Player!{dj_mic_level,VoiceRef,1.0},
        await(fun()->has_class(dj_mic_button,<<"dj-level-high">>) end),
        Player!{dj_mic_level,make_ref(),0.0},
        _=erm_mpv:status(),
        ?assert(has_class(dj_mic_button,<<"dj-level-high">>)),
        send(Player,dj_auto_button),expect_action(enable,[false]),
        %% Switching view cannot restart, load, seek or pause MPV.
        ok=erm_mpv:set_layout(compact),
        await(fun()->gtkgs:read(playlist_list,items)=/= {error,not_found} end),
        ok=erm_mpv:set_layout(listening),
        await(fun()->gtkgs:read(dj_request_entry,text)=:=[] end),
        receive {mpv_command,F2,_}->error({view_changed_playback,F2}) after 20->ok end,
        Player!{mpv,status,#{pause=>false,idle_active=>false,path=><<"/song.flac">>,
            time_pos=>61,duration=>120,volume=>37}},
        await(fun()->gtkgs:read(play_button,accessible_label)=:="Pause" end),
        ?assertEqual("1:01",lists:flatten(gtkgs:read(elapsed_label,text))),
        ?assertEqual(37,gtkgs:read(volume_scale,value))
    after
        gen_server:stop(Player),
        stop_workers(Workers),
        ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,[dj_ui_owner,dj_ui_status,dj_ui_block])
    end.
icon_controls_and_history_test_() -> {timeout,10,fun icon_controls_and_history/0}.
icon_controls_and_history() ->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(dj_ui_owner,self()),
    persistent_term:put(dj_ui_block,false),
    persistent_term:put(dj_ui_status,#{phase=>idle,enabled=>false,can_previous=>false}),
    application:unset_env(erm,erm_mpv_layout),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
             || N <- [gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        await(fun()->gtkgs:read(play_button,accessible_label)=:="Play" end),
        lists:foreach(fun({Button,Icon,Label})->assert_icon(Button,Icon,Label) end,
            [{dj_voice_settings,"preferences-system-symbolic","Voice settings"},
             {dj_auto_button,"media-playlist-repeat-symbolic","Enable automatic DJ"},
             {dj_scene_prev,"pan-start-symbolic","Previous visualization"},
             {dj_scene_next,"pan-end-symbolic","Next visualization"},
             {dj_mic_button,"audio-input-microphone-symbolic","Talk"},
             {previous_button,"media-skip-backward-symbolic","Previous track"},
             {play_button,"media-playback-start-symbolic","Play"},
             {next_button,"media-skip-forward-symbolic","Next track"},
             {dj_request_button,"go-next-symbolic","Send music request"}]),
        ?assertEqual(false,gtkgs:read(previous_button,enable)),
        ?assert(gtkgs:read(previous_button,min_width)<gtkgs:read(next_button,min_width)),
        ?assert(gtkgs:read(previous_button,min_height)<gtkgs:read(play_button,min_height)),
        Playing=#{pause=>false,idle_active=>false,path=><<"/music/current.flac">>},
        Player!{mpv,status,Playing},
        await(fun()->gtkgs:read(play_button,accessible_label)=:="Pause" end),
        assert_icon(play_button,"media-playback-pause-symbolic","Pause"),
        Player!{mpv,status,Playing#{pause=>true}},
        await(fun()->gtkgs:read(play_button,accessible_label)=:="Play" end),
        assert_icon(play_button,"media-playback-start-symbolic","Play"),
        lists:foreach(fun(Phase)->
            persistent_term:put(dj_ui_status,#{phase=>Phase,enabled=>true,can_previous=>true}),
            Player!refresh_playlist,
            await(fun()->gtkgs:read(dj_mic_button,accessible_label)=:="Cancel music request" end),
            assert_icon(dj_mic_button,"process-stop-symbolic","Cancel music request")
        end,[listening,transcribing]),
        await(fun()->gtkgs:read(previous_button,enable)=:=true end),
        assert_icon(dj_auto_button,"media-playlist-repeat-symbolic","Disable automatic DJ"),
        send(Player,previous_button),expect_action(previous,[]),
        persistent_term:put(dj_ui_status,#{phase=>idle,enabled=>false,can_previous=>false}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(previous_button,enable)=:=false end),
        assert_icon(dj_mic_button,"audio-input-microphone-symbolic","Talk"),
        assert_icon(dj_auto_button,"media-playlist-repeat-symbolic","Enable automatic DJ"),
        receive {mpv_command,F,_}->error({history_bypassed_dj_session,F}) after 20->ok end
    after
        gen_server:stop(Player),stop_workers(Workers),ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,[dj_ui_owner,dj_ui_block,dj_ui_status])
    end.

assert_icon(Button, Icon, Label) ->
    ?assertEqual(Icon,gtkgs:read(Button,icon_name)),
    ?assertEqual(Label,gtkgs:read(Button,accessible_label)),
    ?assert(lists:member(gtkgs:read(Button,label),[undefined,[],<<>>])),
    ?assert(string:find(gtkgs:read(Button,tooltip),Label)=/=nomatch),
    ?assert(length(gtkgs:read(Button,accessible_description))>0).

next_during_submission_test_() -> {timeout,10,fun next_during_submission/0}.
next_during_submission() ->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(dj_ui_owner,self()),
    persistent_term:put(dj_ui_block,true),
    persistent_term:put(dj_ui_status,#{phase=>idle,message=><<"Submission finished">>}),
    application:unset_env(erm,erm_mpv_layout),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
             || N <- [gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        await(fun()->gtkgs:read(dj_request_entry,text)=:=[] end),
        ok=gtkgs:config(dj_request_entry,[{text,<<"jazz">>}]),
        send(Player,dj_request_button),
        Request=expect_action(request,[<<"jazz">>]),
        send(Player,next_button),send(Player,next_button),
        _=erm_mpv:status(),
        Request!release,
        Next=expect_action(next,[]),
        %% Previous also waits asynchronously and repeated taps coalesce.
        send(Player,previous_button),send(Player,previous_button),
        _=erm_mpv:status(),
        Next!release,
        Previous=expect_action(previous,[]),
        %% A newer request replaces queued navigation while Previous is submitting.
        send(Player,next_button),send(Player,dj_request_button),
        _=erm_mpv:status(),
        Previous!release,
        Latest=receive {dj_action,F,Args,P}->?assertEqual({request,[<<"jazz">>]},{F,Args}),P
               after 1000->error(latest_request_lost) end,
        %% Closing drops queued work even if the view reopens before the RPC returns.
        send(Player,next_button),ok=erm_mpv:close(),
        send(Player,next_button),ok=erm_mpv:show(),
        Latest!release,
        await(fun()->gtkgs:read(status_label,text)=:= <<"Submission finished">> end),
        receive {dj_action,Extra,_,_}->error({unexpected_deferred_action,Extra})
        after 30->ok end
    after
        gen_server:stop(Player),stop_workers(Workers),ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,[dj_ui_owner,dj_ui_block,dj_ui_status])
    end.

onsets_follow_the_active_visible_mpv_stream_test_() ->
    {timeout,10,fun onsets_follow_the_active_visible_mpv_stream/0}.
onsets_follow_the_active_visible_mpv_stream() ->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(beat_test_owner,self()),
    persistent_term:put(dj_ui_owner,self()),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
             || N <- [gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        await(fun()->gtkgs:read(dj_now,orbit_field)=:=true end),
        Now=erlang:monotonic_time(millisecond),
        Base=#{path=><<"/music/beat.flac">>,idle_active=>false,pause=>false,time_pos=>1.0},
        Anchor=#{position_ms=>1000,speed=>1.0,stream_index=>1,sampled_ms=>Now},
        Status=Base#{visual_clock=>Anchor},
        persistent_term:put(dj_ui_mpv_status,Status),Player!{mpv,status,Status},
        {Clock,Media}=receive {anchored,Pid,Player,File,1000,1.0,Now}->{Pid,File}
                      after 1000->error(missing_beat_clock) end,
        ?assertEqual({"/music/beat.flac",1},Media),
        Player!{dj_beat,Clock,Media,1000,0.8},
        await(fun()->gtkgs:read(dj_now,orbit_pulse)=:=0.8 end),
        Player!{dj_beat,Clock,{"/music/beat.flac",0},1000,0.2},
        Player!{dj_beat,Clock,Media,200,0.3},
        _=erm_mpv:status(),?assertEqual(0.8,gtkgs:read(dj_now,orbit_pulse)),
        Paused=Base#{pause=>true},persistent_term:put(dj_ui_mpv_status,Paused),
        Player!{mpv,status,Paused},
        receive {clock_stopped,Clock}->ok after 1000->error(clock_running_while_paused) end,
        Player!{dj_beat,Clock,Media,1000,1.0},_=erm_mpv:status(),
        ?assertEqual(0,gtkgs:read(dj_now,orbit_pulse)),
        Resumed=Status#{visual_clock=>Anchor#{sampled_ms=>erlang:monotonic_time(millisecond)}},
        persistent_term:put(dj_ui_mpv_status,Resumed),Player!{mpv,status,Resumed},
        New=receive {anchored,Pid2,Player,Media,_,_,_} when Pid2=/=Clock->Pid2
            after 1000->error(clock_did_not_resume) end,
        ok=erm_mpv:close(),
        receive {clock_stopped,New}->ok after 1000->error(clock_running_while_hidden) end,
        Player!{mpv,status,Resumed},_=erm_mpv:status(),
        receive {anchored,_,_,_,_,_,_}->error(hidden_anchor) after 10->ok end
    after
        gen_server:stop(Player),stop_workers(Workers),ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,[beat_test_owner,dj_ui_owner,dj_ui_mpv_status])
    end.

playing_art_and_metadata_test_() -> {timeout,10,fun playing_art_and_metadata/0}.
playing_art_and_metadata() ->
    ets:new(dj_ui_widgets,[named_table,public,set]),
    persistent_term:put(dj_ui_owner,self()),
    persistent_term:put(dj_ui_art_owner,self()),
    application:unset_env(erm,erm_mpv_layout),
    Workers=[begin P=spawn(fun wait/0),true=register(N,P),P end
             || N <- [gtkgs,gtknode4,erm_mpv_proc]],
    {ok,Player}=erm_mpv:start_link(),
    try
        await(fun()->gtkgs:read(dj_request_entry,text)=:=[] end),
        First = <<"/music/first.flac">>,
        Next = <<"/music/next.flac">>,
        Playing = #{pause=>false,idle_active=>false,path=>First},
        Send = fun(S)->persistent_term:put(dj_ui_mpv_status,S), Player!{mpv,status,S} end,
        Send(Playing),
        Slow=expect_cover(First),
        %% The transport and metadata advance even while a cover is pending.
        Media=#{title=><<"Second Track">>,artist=><<"Second Artist">>,album=><<"Second Album">>,
                year=><<"2018">>,codec=><<"flac">>,sample_rate=>48000,channels=><<"stereo">>},
        Current=Playing#{path=>Next,listening_media=>Media},
        Send(Current),
        Reader=expect_cover(Next),
        persistent_term:put(dj_ui_status,#{phase=>playing,message=><<"Session update">>,
            current=>#{title=><<"Previous Track">>,album=><<"Previous Album">>,path=>First}}),
        Player!refresh_playlist,
        await(fun()->widget_text(status_label,text)=:= <<"Session update">> end),
        Reader!{cover_reply,{ok,<<"second.jpg">>}},
        await(fun()->gtkgs:read(dj_cover,show)=:=true end),
        ?assertEqual(<<"/fixture/second.jpg">>,widget_text(dj_cover,file)),
        ?assertEqual(<<"Second Track">>,widget_text(now_playing,text)),
        ?assertEqual(<<"Second Artist">>,widget_text(dj_artist,text)),
        ?assertNotEqual(nomatch,binary:match(widget_text(dj_album,text),<<"Second Album">>)),
        Format=string:lowercase(widget_text(dj_format,text)),
        [?assertNotEqual(nomatch,binary:match(Format,Part)) || Part<-[<<"flac">>,<<"48">>,<<"stereo">>]],
        ?assert(has_class(play_button,<<"dj-playing">>)),
        ?assertEqual(fill,gtkgs:read(player_root,align)),
        ?assertEqual(fill,gtkgs:read(player_root,valign)),
        ?assertEqual(true,gtkgs:read(dj_now,orbit_field)),
        ?assertEqual(true,gtkgs:read(dj_now,playing)),
        ?assertEqual(120,gtkgs:read(dj_now,orbit_bpm)),
        lists:foreach(fun({Width,Hero,Controls}) ->
            ok=gtkgs:config(mpv_window,[{allocated_width,Width}]),
            Player!refresh_playlist,
            await(fun()->gtkgs:read(dj_controls,orient)=:=Controls andalso
                         gtkgs:read(dj_now,orient)=:=Hero end),
            ?assertNotEqual(false,gtkgs:read(dj_clearance,show)),
            ?assertEqual(Hero=:=vertical,gtkgs:read(dj_scene_viewport,show)),
            ?assertEqual(Hero=:=vertical,gtkgs:read(dj_sleeve_row,homogeneous))
        end,[{1280,horizontal,horizontal},{800,horizontal,vertical},{320,vertical,vertical}]),
        Slow!{cover_reply,{ok,<<"stale.jpg">>}},
        Send(Current#{pause=>true}),
        await(fun()->gtkgs:read(play_button,accessible_label)=:="Play" end),
        ?assertNot(has_class(play_button,<<"dj-playing">>)),
        ?assertEqual(false,gtkgs:read(dj_now,playing)),
        ?assertEqual(<<"/fixture/second.jpg">>,widget_text(dj_cover,file)),
        receive {cover_requested,Next,_}->error(duplicate_cover_extraction) after 25->ok end,
        Third = <<"/music/no-art.flac">>,
        Send(Playing#{path=>Third}),
        Missing=expect_cover(Third),
        ?assertEqual(false,gtkgs:read(dj_cover,show)),
        ?assertEqual(true,gtkgs:read(dj_orbit,show)),
        ?assertEqual(<<>>,widget_text(dj_cover,file)),
        Missing!{cover_reply,none},
        Send(#{idle_active=>true,pause=>true}),
        await(fun()->gtkgs:read(play_button,accessible_label)=:="Play" end),
        ?assertEqual(nomatch,binary:match(widget_text(dj_album,text),<<"Second Album">>)),
        ?assertEqual(false,gtkgs:read(dj_format,show))
    after
        gen_server:stop(Player),stop_workers(Workers),ets:delete(dj_ui_widgets),
        lists:foreach(fun persistent_term:erase/1,[dj_ui_owner,dj_ui_art_owner,dj_ui_mpv_status,dj_ui_status])
    end.

expect_cover(Path) ->
    receive {cover_requested,Path,Pid} -> Pid after 1500 -> error({cover_not_requested,Path}) end.

widget_text(Name,Key) ->
    unicode:characters_to_binary(gtkgs:read(Name,Key)).

has_class(Name,Class) ->
    case gtkgs:read(Name,classes) of
        undefined->false;
        Classes->lists:member(Class,string:lexemes(unicode:characters_to_binary(Classes)," "))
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
        Playing=#{phase=>playing,message=><<"Playing">>,queue=>[#{title=><<"Existence">>}]},
        persistent_term:put(dj_ui_status,Playing),
        persistent_term:put(dj_ui_catalog,#{state=>disabled}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(dj_catalog_status,text)=:= <<"Ektoplazm catalog disabled in DJ settings.">> end),
        await(fun()->gtkgs:read(status_label,text)=:= <<"Playing\nUp next · Existence"/utf8>> end),
        ?assertEqual("Playing",gtkgs:read(playback_detail,text)),
        lists:foreach(fun({Prefetch, Expected}) ->
            persistent_term:put(dj_ui_status,Playing#{prefetch=>Prefetch}),
            Player!refresh_playlist,
            await(fun()->gtkgs:read(status_label,text)=:=Expected end)
        end, [{#{limit=>3,ready=>0,state=>preparing}, <<"Playing\nUp next · Existence · Preparing audio"/utf8>>},
              {#{limit=>3,ready=>2,state=>ready}, <<"Playing\nUp next · Existence · 2/3 ready"/utf8>>},
              {#{limit=>0,ready=>0,state=>idle}, <<"Playing\nUp next · Existence"/utf8>>}]),
        persistent_term:put(dj_ui_status,Playing#{phase=>paused,message=><<"Paused">>,
            prefetch=>#{limit=>3,ready=>1,state=>ready}}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(status_label,text)=:= <<"Paused\nUp next · Existence · 1/3 ready"/utf8>> end),
        persistent_term:put(dj_ui_status,Playing#{queue=>[],prefetch=>#{limit=>3,ready=>0,state=>unavailable}}),
        Player!refresh_playlist,
        await(fun()->gtkgs:read(status_label,text)=:= <<"Playing · Prefetch unavailable"/utf8>> end),
        persistent_term:put(dj_ui_status,Playing),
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
-endif.
