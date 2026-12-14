-module(erm_dj_session_tests).
-include_lib("eunit/include/eunit.hrl").

session_test_()->
    {foreach,fun setup/0,fun cleanup/1,[
        fun idle_start/0,fun requested_music/0,fun owned_eof_advances/0,
        fun repeated_next_finishes_the_same_selection/0,fun indexed_queue_prefetch_and_eof/0,fun failed_download_uses_next_slot/0,fun canceled_fetch_never_plays/0,
        fun foreign_eof_ignored/0,fun external_stop_stays_stopped/0,
        fun external_pause_cancels_matching/0,fun stale_plan_ignored/0,
        fun disabled_cancels_matching/0,fun no_match_preserves_playback/0,
        fun playback_error_no_loop/0,fun explicit_voice/0,fun voice_failure_keeps_the_mix/0,fun voice_cancel/0,fun microphone_levels/0,
        fun manual_toggle/0,fun stop_cancels_plan/0,fun invalid_request/0,
        fun keep_open_eof_advances/0,fun skip_during_keep_open_pause/0,fun skip_from_paused/0,
        fun external_pause_during_selection_completion/0,fun pause_probe_timeout/0,fun superseded_pause_probe/0,fun manual_pause_holds_eof/0,fun false_eof_ignored/0,fun selection_resumes_paused_player/0,
        fun missing_metadata_explained/0,fun unmatched_ektoplazm_filters/0,fun unavailable_probe_explained/0,fun stale_scan_progress_ignored/0,
        fun model_progress_and_failure/0,fun catalog_stage_and_fetch_title/0,fun source_and_quota_errors/0,
        fun cache_mismatch_not_reported_as_scan_failure/0,fun failed_probe_explained/0,fun unavailable_empty_library_explained/0
    ]}.
setup()->
    erm_dj_session_fixture:reset(),
    M=erm_dj_session_fixture,
    {ok,P}=erm_dj_session:start_link(#{intent_module=>M,match_module=>M,player_module=>M,
        voice_module=>M,observe_player=>false}),P.
cleanup(P)->gen_server:stop(P),ets:delete(erm_dj_session_fixture).
idle_start()->
    S=erm_dj_session:status(),?assertEqual(idle,maps:get(phase,S)),
    ?assertEqual(false,maps:get(active,S)),?assertEqual(0,count(plays)),
    ?assertEqual(0,count(captures)),?assertEqual(0,count(starts)).
requested_music()->
    play(),S=erm_dj_session:status(),?assertEqual(true,maps:get(active,S)),
    ?assertMatch(#{tags:=[<<"ambient">>]},maps:get(context,S)),
    ?assertMatch(#{title:=<<"a">>},maps:get(current,S)).
owned_eof_advances()->
    play(),ended(count(entry),<<"eof">>),wait(fun()->count(plays)=:=2 end),
    wait_idle(),?assertMatch(#{title:=<<"b">>},maps:get(current,erm_dj_session:status())).
repeated_next_finishes_the_same_selection()->
    catalog_rows(),
    erm_dj_session_fixture:set(delay,200),
    erm_dj_session_fixture:set({delay,<<"one">>},200),
    ok=erm_dj_session:next(),
    #{job:=#{kind:=match,ref:=Matching}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:next(),
    ?assertMatch(#{job:=#{ref:=Matching}},sys:get_state(erm_dj_session)),
    wait(fun()->count({prepare,<<"one">>})=:=1 end),
    #{job:=#{kind:=prepare,ref:=Preparing}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:next(),ok=erm_dj_session:next(),
    ?assertMatch(#{job:=#{ref:=Preparing}},sys:get_state(erm_dj_session)),
    wait_idle(),
    ?assertEqual(1,count(plays)),
    ?assertMatch(#{current:=#{id:=<<"one">>},queue:=[#{id:=<<"two">>}|_]},erm_dj_session:status()),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertEqual(2,count(plays)),
    ?assertMatch(#{current:=#{id:=<<"two">>}},erm_dj_session:status()).

indexed_queue_prefetch_and_eof()->
    catalog_rows(),ok=erm_dj_session:next(),wait_idle(),
    wait(fun()->count({prepare,<<"two">>})=:=1 end),
    S=erm_dj_session:status(),?assertMatch(#{current:=#{id:=<<"one">>}},S),
    ?assertEqual([<<"two">>,<<"three">>],[maps:get(id,T)||T<-maps:get(queue,S)]),
    ?assertEqual(undefined,count({prepare,<<"three">>})),
    ?assertEqual(undefined,count({prepare,<<"four">>})),
    ended(count(entry),<<"eof">>),wait(fun()->count(plays)=:=2 end),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"two">>}},erm_dj_session:status()).
failed_download_uses_next_slot()->
    catalog_rows(),erm_dj_session_fixture:set({fail,<<"one">>},true),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"two">>}},erm_dj_session:status()),
    ?assertEqual(1,count(plays)).
canceled_fetch_never_plays()->
    catalog_rows(),erm_dj_session_fixture:set({delay,<<"one">>},250),
    ok=erm_dj_session:next(),wait(fun()->count({prepare,<<"one">>})=:=1 end),
    ok=erm_dj_session:enable(false),timer:sleep(280),
    ?assertEqual(0,count(plays)),?assertEqual([],maps:get(queue,erm_dj_session:status())).
catalog_rows()->
    Rows=[#{id=>Id,source=>ektoplazm_catalog,tags=>[<<"ambient">>],title=>Id,
            artist=><<"Artist">>,score=>17}||Id<-[<<"one">>,<<"two">>,<<"three">>,<<"four">>]],
    erm_dj_session_fixture:set(missing,{rows,Rows}).
foreign_eof_ignored()->
    play(),ended(999,<<"eof">>),sync(),?assertEqual(1,count(plays)).
external_stop_stays_stopped()->
    play(),Id=count(entry),ended(Id,<<"stop">>),sync(),
    ?assertEqual(false,maps:get(active,erm_dj_session:status())),
    ended(Id,<<"eof">>),sync(),?assertEqual(1,count(plays)).
external_pause_cancels_matching()->
    play(),erm_dj_session_fixture:set(delay,300),ok=erm_dj_session:next(),
    event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"pause">>,<<"data">>=>true}),
    sync(),timer:sleep(330),?assertEqual(1,count(plays)),
    ?assertEqual(paused,maps:get(phase,erm_dj_session:status())).
stale_plan_ignored()->
    ok=erm_dj_session:request(<<"slow request">>),
    #{job:=#{ref:=Ref}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:request(<<"jazz">>),wait_idle(),
    whereis(erm_dj_session)!{dj_result,Ref,{ok,#{action=>select,context=>#{tags=>[<<"bad">>]}}}},
    whereis(erm_dj_session)!{intent_phase,Ref,ollama},
    sync(),?assertEqual(1,count(plays)),
    ?assertMatch(#{context:=#{tags:=[<<"jazz">>]},stage:=playing,planner:=local},erm_dj_session:status()).
disabled_cancels_matching()->
    play(),erm_dj_session_fixture:set(delay,300),ok=erm_dj_session:next(),
    ok=erm_dj_session:enable(false),timer:sleep(330),
    ?assertEqual(1,count(plays)),?assertEqual(false,maps:get(active,erm_dj_session:status())).
no_match_preserves_playback()->
    play(),erm_dj_session_fixture:set(missing,true),ok=erm_dj_session:request(<<"unknown">>),
    wait_idle(),?assertEqual(1,count(plays)),
    ?assertEqual(no_matching_music,maps:get(last_error,erm_dj_session:status())).
missing_metadata_explained()->
    D=#{audio_tracks=>2,bpm_tagged=>0,request=>#{tempo=>120},
        before_tempo=>2,bpm_tagged_before_tempo=>0,scan=>#{ffprobe_available=>true}},
    R={no_matching_tracks,D},erm_dj_session_fixture:set(missing,{error,R}),
    ok=erm_dj_session:next(),wait_idle(),S=erm_dj_session:status(),
    ?assertEqual(R,maps:get(last_error,S)),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"no BPM tags">>)),
    ?assertEqual(0,count(starts)),?assertEqual(0,count(plays)).
unmatched_ektoplazm_filters()->
    Message=fun(Filters)->
        R={no_matching_tracks,#{request=>Filters#{source=>ektoplazm}}},
        erm_dj_session_fixture:set(missing,{error,R}),
        ok=erm_dj_session:next(),wait_idle(),
        #{message:=Text,last_error:=R}=erm_dj_session:status(),
        Text
    end,
    ?assertEqual(<<"No playable Ektoplazm tracks match progessive.">>,
                 Message(#{tags=>[<<"progessive">>]})),
    ?assertEqual(<<"No playable Ektoplazm tracks match morning and progressive by Code Therapy at 120 to 130 BPM.">>,
                 Message(#{tags=>[<<"morning">>,<<"progressive">>],artist=><<"Code Therapy">>,
                           tempo=>#{min=>120,max=>130}})),
    ?assertEqual(<<"No playable Ektoplazm tracks match psy dub around 125 BPM.">>,
                 Message(#{tags=>[<<"psy",16#2028/utf8,"dub">>],tempo=>125})),
    Long=binary:copy(<<"é"/utf8>>,64),
    Short=Message(#{tags=>[Long,Long,Long]}),
    ?assert(string:length(Short)<160),
    ?assertEqual(<<"…"/utf8>>,string:slice(Short,string:length(Short)-1)).
unavailable_probe_explained()->
    D=#{audio_tracks=>2,local_audio_tracks=>2,scan=>#{ffprobe_available=>false}},
    erm_dj_session_fixture:set(missing,{error,{no_matching_tracks,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"ffprobe is unavailable">>)).
cache_mismatch_not_reported_as_scan_failure()->
    D=#{audio_tracks=>2,local_audio_tracks=>0,genre_tagged=>2,bpm_tagged=>2,
        scan=>#{ffprobe_available=>false,probe_failures=>1,
            last_error=>{no_media_dirs_available,["/offline"]}}},
    erm_dj_session_fixture:set(missing,{error,{no_matching_tracks,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"2 audio tracks available">>)).
failed_probe_explained()->
    D=#{audio_tracks=>2,local_audio_tracks=>2,request=>#{tempo=>120},
        before_tempo=>2,bpm_tagged_before_tempo=>0,
        scan=>#{ffprobe_available=>true,probe_failures=>2,last_error=>ffprobe_timeout}},
    erm_dj_session_fixture:set(missing,{error,{no_matching_tracks,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"Tags could not be read">>)).
unavailable_empty_library_explained()->
    D=#{audio_tracks=>0,scan=>#{last_error=>{no_media_dirs_available,["/offline"]}}},
    erm_dj_session_fixture:set(missing,{error,{empty_library,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"Music folders are unavailable">>)).
stale_scan_progress_ignored()->
    erm_dj_session_fixture:set(delay,300),ok=erm_dj_session:next(),
    #{job:=#{ref:=Ref}}=sys:get_state(erm_dj_session),
    wait(fun()->maps:get(message,erm_dj_session:status())=:=<<"Checking your music library…"/utf8>> end),
    ok=erm_dj_session:enable(false),Before=erm_dj_session:status(),
    whereis(erm_dj_session)!{match_phase,Ref,matching},sync(),
    ?assertEqual(Before,erm_dj_session:status()),?assertEqual(0,count(plays)).
model_progress_and_failure()->
    ok=erm_dj_session:request(<<"model request">>),
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=ecai end),
    ?assertMatch(#{phase:=thinking,planner:=ecai},erm_dj_session:status()),
    Pid=count(model_worker),Pid!try_ollama,
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=ollama end),
    Reason={intent_unavailable,{ollama,model_unavailable}},
    Pid!{model_plan,{error,Reason}},wait_idle(),
    S=erm_dj_session:status(),
    ?assertMatch(#{stage:=error,planner:=ollama,last_error:=Reason},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"Ollama could not load">>)),
    ?assertEqual(0,count(plays)).
catalog_stage_and_fetch_title()->
    catalog_rows(),erm_dj_session_fixture:set(delay,150),
    erm_dj_session_fixture:set({delay,<<"one">>},150),
    ok=erm_dj_session:request(<<"model request">>),
    wait(fun()->is_pid(count(model_worker)) end),
    count(model_worker)!{model_plan,{ok,#{action=>select,context=>#{source=>ektoplazm}}}},
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=catalog end),
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=fetching end),
    S=erm_dj_session:status(),
    ?assertMatch(#{preparing:=#{title:=<<"one">>},planner:=ecai},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"one">>)),
    wait_idle(),?assertMatch(#{stage:=playing,preparing:=undefined},erm_dj_session:status()).
source_and_quota_errors()->
    R={empty_library,#{request=>#{source=>ektoplazm}}},
    erm_dj_session_fixture:set(missing,{error,R}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"Ektoplazm">>)),
    catalog_rows(),
    lists:foreach(fun(Id)->erm_dj_session_fixture:set({fail,Id},true) end,[<<"one">>,<<"two">>,<<"three">>]),
    ok=erm_dj_session:next(),wait_idle(),
    S=erm_dj_session:status(),?assertMatch(#{last_error:={catalog_fetch,quota_exhausted}},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"quota">>)).
playback_error_no_loop()->
    play(),ended(count(entry),<<"error">>),sync(),
    ?assertEqual(false,maps:get(active,erm_dj_session:status())),?assertEqual(1,count(plays)).
explicit_voice()->
    ?assertEqual(0,count(captures)),ok=erm_dj_session:listen(),wait_idle(),
    ?assertEqual(1,count(captures)),?assertEqual(1,count(plays)).
voice_failure_keeps_the_mix()->
    catalog_rows(),ok=erm_dj_session:next(),wait_idle(),
    Reason={whisper_model_not_found,"/missing/model.bin"},
    erm_dj_session_fixture:set(voice_failure,Reason),
    ok=erm_dj_session:listen(),wait_idle(),
    S=erm_dj_session:status(),
    ?assertMatch(#{last_error:=Reason,enabled:=true,current:=#{id:=<<"one">>},queue:=[#{id:=<<"two">>}|_]},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"Voice settings">>)),
    ended(count(entry),<<"eof">>),wait(fun()->count(plays)=:=2 end),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"two">>}},erm_dj_session:status()).
voice_cancel()->
    erm_dj_session_fixture:set(voice_delay,1000),ok=erm_dj_session:listen(),
    wait(fun()->count(captures)=:=1 end),ok=erm_dj_session:cancel_listen(),
    timer:sleep(20),?assertEqual(0,count(plays)),?assertEqual(false,maps:get(busy,erm_dj_session:status())).
microphone_levels()->
    true=register(erm_mpv,self()),
    try
        erm_dj_session_fixture:set(meter_observer,self()),
        erm_dj_session_fixture:set(voice_delay,4000),
        ok=erm_dj_session:listen(),
        {Phase,Meter}=receive {voice_callbacks,P,M}->{P,M} after 1000->error(no_capture) end,
        #{mic_ref:=Ref,mic_level:=+0.0}=erm_dj_session:status(),
        Meter(0.7),
        receive {dj_mic_level,Ref,0.7}->ok after 1000->error(no_level) end,
        ?assertMatch(#{mic_level:=0.7},erm_dj_session:status()),
        Phase(transcribing),
        receive {dj_mic_level,Ref,+0.0}->ok after 1000->error(no_clear) end,
        Meter(1.0),
        ?assertMatch(#{mic_ref:=undefined,mic_level:=+0.0},erm_dj_session:status()),
        ok=erm_dj_session:cancel_listen(),
        ok=erm_dj_session:listen(),
        NextMeter=receive {voice_callbacks,_,M2}->M2 after 1000->error(no_capture) end,
        #{mic_ref:=NextRef}=erm_dj_session:status(),?assertNotEqual(Ref,NextRef),
        Meter(1.0),
        ?assertMatch(#{mic_level:=+0.0},erm_dj_session:status()),
        NextMeter(0.8),
        receive {dj_mic_level,NextRef,0.8}->ok after 1000->error(no_level) end,
        ok=erm_dj_session:request(<<"ambient">>),
        receive {dj_mic_level,NextRef,+0.0}->ok after 1000->error(no_clear) end,
        ?assertMatch(#{mic_ref:=undefined,mic_level:=+0.0},erm_dj_session:status()),
        wait_idle()
    after unregister(erm_mpv) end.
manual_toggle()->
    ok=erm_dj_session:toggle(),wait_idle(),?assertEqual(1,count(plays)),
    ok=erm_dj_session:toggle(),wait_idle(),?assertEqual(true,count(pause)),
    ?assertEqual(paused,maps:get(phase,erm_dj_session:status())),
    ok=erm_dj_session:toggle(),wait_idle(),?assertEqual(false,count(pause)).
stop_cancels_plan()->
    play(),ok=erm_dj_session:request(<<"slow request">>),
    ok=erm_dj_session:request(<<"stop">>),wait_idle(),timer:sleep(520),
    ?assertEqual(1,count(plays)),?assertEqual(false,maps:get(active,erm_dj_session:status())).
invalid_request()->
    ?assertEqual({error,empty_request},erm_dj_session:request(<<" ">>)),
    ?assertEqual({error,request_too_long},erm_dj_session:request(binary:copy(<<"a">>,2001))),
    ?assertEqual(0,count(plays)).
keep_open_eof_advances()->
    play(),erm_dj_session_fixture:set(eof,true),
    event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"pause">>,<<"data">>=>true}),
    eof_event(),wait(fun()->count(plays)=:=2 end),wait_idle().
skip_during_keep_open_pause()->
    catalog_rows(),ok=erm_dj_session:next(),wait_idle(),
    erm_dj_session_fixture:set({delay,<<"two">>},120),
    ok=erm_dj_session:next(),
    erm_dj_session_fixture:set(eof,true),
    pause_event(true),eof_event(),wait_idle(),
    ?assertEqual(2,count(plays)),
    ?assertMatch(#{current:=#{id:=<<"two">>},phase:=playing},erm_dj_session:status()).

skip_from_paused()->
    play(),pause_event(true),sync(),
    erm_dj_session_fixture:set(delay,100),ok=erm_dj_session:next(),
    pause_event(true),wait_idle(),
    ?assertEqual(2,count(plays)),
    ?assertEqual(playing,maps:get(phase,erm_dj_session:status())).

external_pause_during_selection_completion()->
    play(),erm_dj_session_fixture:set(delay,50),
    erm_dj_session_fixture:set(eof_read_delay,150),
    ok=erm_dj_session:next(),pause_event(true),wait_idle(),
    ?assertEqual(1,count(plays)),
    ?assertEqual(paused,maps:get(phase,erm_dj_session:status())).

pause_probe_timeout()->
    play(),erm_dj_session_fixture:set(delay,40),
    erm_dj_session_fixture:set(eof,true),erm_dj_session_fixture:set(eof_read_delay,5000),
    ok=erm_dj_session:next(),pause_event(true),
    wait(fun()->maps:get(phase,erm_dj_session:status())=:=paused end,250),
    ?assertEqual(1,count(plays)),?assertEqual(false,maps:get(busy,erm_dj_session:status())).

superseded_pause_probe()->
    play(),erm_dj_session_fixture:set(delay,40),
    erm_dj_session_fixture:set(eof_read_delay,1000),
    ok=erm_dj_session:next(),pause_event(true),
    wait(fun()->case sys:get_state(erm_dj_session) of
        #{job:=#{held_result:=_}}->true; _->false end end),
    #{job:=#{pause_probe:={Token,Pid,_}}}=sys:get_state(erm_dj_session),
    pause_event(false),wait_idle(),
    whereis(erm_dj_session)!{pause_probe,Token,pause},sync(),
    ?assertNot(is_process_alive(Pid)),?assertEqual(2,count(plays)),
    ?assertEqual(playing,maps:get(phase,erm_dj_session:status())).

pause_event(Paused)->event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"pause">>,<<"data">>=>Paused}).
manual_pause_holds_eof()->
    play(),ok=erm_dj_session:request(<<"pause">>),wait_idle(),
    erm_dj_session_fixture:set(eof,true),eof_event(),sync(),
    ?assertEqual(1,count(plays)),?assertEqual(paused,maps:get(phase,erm_dj_session:status())).
selection_resumes_paused_player()->
    erm_dj_session_fixture:set(pause,true),play(),?assertEqual(false,count(pause)).
false_eof_ignored()->
    play(),eof_event(),wait_idle(),?assertEqual(1,count(plays)).
eof_event()->event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"eof-reached">>,<<"data">>=>true}).
socket_observer_test_()->
    Probe="/tmp/erm-dj-probe-"++integer_to_list(erlang:unique_integer([positive]))++".sock",
    case gen_tcp:listen(0,[{ifaddr,{local,Probe}},binary,{active,false}]) of
        {ok,L}->gen_tcp:close(L),file:delete(Probe),
            {setup,fun setup/0,fun cleanup/1,fun(_)->fun real_socket_observer/0 end};
        {error,eperm}->io:format("DJ socket observer fixture skipped: host denies Unix socket binding.~n"),[];
        {error,eacces}->io:format("DJ socket observer fixture skipped: host denies Unix socket binding.~n"),[];
        E->error({observer_socket_probe,E})
    end.
real_socket_observer()->
    Path="/tmp/erm-dj-test-"++integer_to_list(erlang:unique_integer([positive]))++".sock",
    {ok,L}=gen_tcp:listen(0,[{ifaddr,{local,Path}},binary,{active,false},{packet,line}]),
    try
        Parent=self(),
        spawn_link(fun()->{ok,Sock}=gen_tcp:accept(L,2000),
            ok=gen_tcp:controlling_process(Sock,Parent),Parent!{accepted,Sock} end),
        erm_dj_session_fixture:set(socket_path,Path),
        sys:replace_state(erm_dj_session,fun(S)->S#{opts:=(maps:get(opts,S))#{observe_player=>true}} end),
        ok=erm_dj_session:request(<<"ambient">>),
        Sock=receive {accepted,Socket}->Socket after 2000->error(no_observer) end,
        try
            {ok,L1}=gen_tcp:recv(Sock,0,2000),{ok,L2}=gen_tcp:recv(Sock,0,2000),
            ?assertMatch(#{<<"command">>:=[<<"observe_property">>,_,<<"pause">>]},jsx:decode(L1,[return_maps])),
            ?assertMatch(#{<<"command">>:=[<<"observe_property">>,_,<<"eof-reached">>]},jsx:decode(L2,[return_maps])),
            wait_idle(),?assertEqual(1,count(plays)),
            erm_dj_session_fixture:set(eof,true),
            E=#{<<"event">>=><<"property-change">>,<<"name">>=><<"eof-reached">>,<<"data">>=>true},
            ok=gen_tcp:send(Sock,[jsx:encode(E),<<"\n">>]),
            wait(fun()->count(plays)=:=2 end),wait_idle()
        after gen_tcp:close(Sock) end
    after gen_tcp:close(L),file:delete(Path) end.
play()->ok=erm_dj_session:request(<<"ambient">>),wait_idle(),?assertEqual(1,count(plays)).
count(K)->erm_dj_session_fixture:get(K).
ended(Id,R)->event(#{<<"event">>=><<"end-file">>,<<"playlist_entry_id">>=>Id,<<"reason">>=>R}).
event(E)->whereis(erm_dj_session)!{dj_mpv_event,E}.
sync()->_=sys:get_state(erm_dj_session),ok.
wait_idle()->wait(fun()->maps:get(busy,erm_dj_session:status())=:=false end).
wait(F)->wait(F,100).
wait(F,0)->?assert(F());
wait(F,N)->case F() of true->ok;false->timer:sleep(10),wait(F,N-1) end.
