%% Autonomous local DJ. Model work and audio capture never run in the server.
%% Only an EOF for this session's exact MPV playlist entry advances the set.
-module(erm_dj_session).
-behaviour(gen_server).
-export([start/0,start_link/0,start_link/1,child_spec/0,status/0,request/1,
         listen/0,cancel_listen/0,toggle/0,next/0,previous/0,enable/1,permit/1,transport_if_active/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).

child_spec()->#{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>permanent,
    shutdown=>5000,type=>worker,modules=>[?MODULE]}.
start()->
    case whereis(?MODULE) of
        P when is_pid(P)->{ok,P};
        undefined->case user_session() of
            false->{error,not_a_user_session};
            true->case whereis(erm_sup) of
            undefined->{error,erm_not_started};
            _->case supervisor:start_child(erm_sup,child_spec()) of
                {error,already_present}->supervisor:restart_child(erm_sup,?MODULE);
                {error,{already_started,P}}->{ok,P}; R->R
            end
        end
        end
    end.
user_session()->
    O=application:get_env(erm,display_manager,#{}),
    M=case O of V when is_map(V)->V;V when is_list(V)->maps:from_list(V);_->#{} end,
    not lists:member(maps:get(mode,M,user),[greeter,session_host]).
start_link()->start_link(application:get_env(erm,dj_session,#{})).
start_link(O)->gen_server:start_link({local,?MODULE},?MODULE,O,[]).
status()->case whereis(?MODULE) of undefined->case application:get_env(erm,dj_session,#{}) of
        Opts when is_map(Opts)->public(initial(Opts)); _->public(initial(#{})) end;
    _->call(status) end.
request(Text)->call_started({request,Text}).
listen()->call_started(listen).
cancel_listen()->call(cancel_listen).
toggle()->call_started(toggle).
next()->call_started(next).
previous()->call_started(previous).
%% Wake commands must share the session's cancellation and queue handling.
%% Test ownership and dispatch in a single call, without starting an idle DJ.
transport_if_active(A) when A=:=play;A=:=pause;A=:=stop;A=:=next;A=:=previous;A=:=yield_to_playlist ->
    case call({transport_if_active,A}) of
        {error,dj_not_started}->idle;
        Result->Result
    end;
transport_if_active(_)->{error,invalid_transport}.
enable(B) when is_boolean(B)->call_started({enable,B});
enable(_)->{error,invalid_enabled}.
permit(Ref)->case whereis(?MODULE) of
    undefined->false;
    _->try gen_server:call(?MODULE,{permit,Ref},1000) catch _:_ ->false end
end.
call_started(M)->case start() of {ok,_}->call(M);E->E end.
call(M)->try gen_server:call(?MODULE,M,2000) catch
    exit:{noproc,_}->{error,dj_not_started};exit:{timeout,_}->{error,busy}
end.

init(O) when is_map(O)->
    process_flag(trap_exit,true),
    State=initial(O),sync_protection(State),{ok,State};
init(_)->{stop,invalid_dj_session_options}.
initial(O)->#{opts=>O,enabled=>false,phase=>idle,
    message=><<"Try a mood, artist, genre or tempo, or ask for 'more like this'.">>,context=>#{},current=>undefined,
    queue=>[],prefetch=>undefined,preparing=>undefined,leased=>undefined,
    warm=>#{},staged=>undefined,staging=>undefined,retired=>#{},stage_error=>undefined,ranked=>false,
    rejected=>[],prefetch_error=>undefined,want_next=>false,pending_start=>undefined,skip_pending=>undefined,
    recent=>[],unavailable=>[],history=>[],navigation=>undefined,recovering=>false,
    last_request=><<>>,last_error=>undefined,job=>undefined,planner=>undefined,stage=>idle,
    socket=>undefined,entry=>undefined,ended=>#{},paused=>false,manual_pause=>false,eof_pending=>false}.

handle_call(status,_,S)->{reply,public(S),S};
handle_call({permit,Ref},_,S)->
    Allowed=case S of
        #{job:=#{ref:=Ref,kind:=K}} when K=:=play;K=:=control;K=:=skip -> true;
        #{staging:=#{ref:=Ref,retiring:=true}} -> false;
        #{staging:=#{ref:=Ref}} -> true;
        _ -> false
    end,
    {reply,Allowed,S};
handle_call({before_prepare,Ref},From,S=#{job:=#{ref:=Ref,kind:=prepare}=Job}) ->
    case maps:get(staging,S) of
        #{retiring:=true,timed_out:=true}->{reply,{error,staging_cleanup_timeout},S};
        #{retiring:=true}->{noreply,S#{job=>Job#{retire_waiter=>From}}};
        _->{reply,{ok,maps:get(retired,S)},S}
    end;
handle_call({release_retired,Ref,Checked},_,S=#{job:=#{ref:=Ref,kind:=prepare}}) ->
    Released=release_retired(Checked,S),sync_protection(Released),
    {reply,ok,Released};
handle_call({request,Text},_,S)->
    case text(Text) of
        {ok,T}->{reply,ok,plan(T,cancel_job(S))};
        E->{reply,E,S}
    end;
handle_call(listen,_,S=#{job:=#{kind:=voice}})->
    {reply,ok,idle_after_cancel(cancel_job(S))};
handle_call(listen,_,S)->
    S1=cancel_job(S),O=maps:get(opts,S1),Mod=module(voice_module,erm_dj_voice,S1),
    {reply,ok,launch(voice,fun(Ref,Parent)->
        Meter=fun(Level)->Parent!{voice_level,Ref,Level} end,
        Mod:capture(O#{mic_level_fun=>Meter},fun(Phase)->Parent!{voice_phase,Ref,Phase} end)
    end,set_phase(listening,<<"Preparing the microphone…"/utf8>>,S1#{last_error=>undefined,planner=>undefined}),voice_timeout(O))};
handle_call(cancel_listen,_,S=#{job:=#{kind:=voice}})->
    {reply,ok,idle_after_cancel(cancel_job(S))};
handle_call(cancel_listen,_,S)->{reply,ok,S};
handle_call({enable,false},_,S)->
    {reply,ok,set_phase(idle,<<"Auto DJ is off. Playback continues.">>,
        clear_queue((cancel_job(S))#{enabled=>false}))};
handle_call({enable,true},_,S=#{entry:=Entry,current:=Current}) when Entry=/=undefined,is_map(Current)->
    {reply,ok,lookahead(maybe_eof(set_phase(playback_phase(S),<<"Auto DJ is on.">>,S#{enabled=>true})))};
handle_call({enable,true},_,S)->{reply,ok,choose(cancel_job(S))};
handle_call({transport_if_active,_},_,S=#{enabled:=false,job:=undefined,want_next:=false,skip_pending:=undefined})->
    {reply,idle,S};
handle_call({transport_if_active,yield_to_playlist},From,S)->
    handle_call({enable,false},From,S);
handle_call({transport_if_active,A},From,S) when A=:=next;A=:=previous ->
    handle_call(A,From,S);
handle_call({transport_if_active,A},_,S) when A=:=pause;A=:=stop;A=:=play ->
    {reply,ok,control(A,hold_queue(cancel_job(S)))};
handle_call(next,_,S)->{reply,ok,request_next(S)};
handle_call(previous,_,S=#{navigation:=#{kind:=previous}})->{reply,ok,S};
handle_call(previous,_,S=#{history:=[]})->{reply,{error,no_previous_track},S};
handle_call(previous,_,S)->{reply,ok,request_previous(S)};
handle_call(toggle,_,S=#{job:=#{kind:=K}}) when K=:=plan;K=:=match;K=:=prepare;K=:=play->
    {reply,ok,control(pause,clear_queue(cancel_job(S)))};
handle_call(toggle,_,S)->{reply,ok,control(toggle,cancel_job(S))};
handle_call(_,_,S)->{reply,{error,bad_request},S}.
handle_cast(_,S)->{noreply,S}.

%% MPV can pause at keep-open EOF during a selection. Hold its result until
%% the observer distinguishes that transition from a user's Pause.
handle_info({dj_result,Ref,Result},S=#{job:=#{ref:=Ref,pause_probe:=_,mon:=Mon}=Job})->
    erlang:demonitor(Mon,[flush]),
    {noreply,S#{job=>Job#{held_result=>Result}}};
handle_info({pause_probe,Token,Decision},S=#{job:=#{pause_probe:={Token,_,_}}})->
    {noreply,finish_pause_probe(Decision,S)};
handle_info({dj_result,Ref,Result},S=#{job:=#{ref:=Ref}})->
    {noreply,complete_job(Result,S)};
handle_info({voice_level,Ref,Level},S=#{phase:=listening,job:=#{ref:=Ref,kind:=voice,mic_ref:=Mic}=Job})
  when is_number(Level),Level>=0,Level=<1 ->
    push_mic_level(Mic,Level),
    {noreply,S#{job=>Job#{mic_level=>Level}}};
handle_info({voice_phase,Ref,listening},S=#{job:=#{ref:=Ref,kind:=voice}})->
    {noreply,set_phase(listening,<<"Listening…"/utf8>>,S)};
handle_info({voice_phase,Ref,transcribing},S=#{job:=#{ref:=Ref,kind:=voice}=Job})->
    clear_mic_level(Job),
    {noreply,set_phase(transcribing,<<"Transcribing your request…"/utf8>>,S#{job=>maps:remove(mic_level,Job)})};
handle_info({intent_phase,Ref,Backend},S=#{job:=#{ref:=Ref,kind:=plan}})
  when Backend=:=ecai; Backend=:=ollama ->
    Message=case Backend of
        ecai -> <<"Interpreting your request with ECAI…"/utf8>>;
        ollama -> <<"Interpreting your request with Ollama…"/utf8>>
    end,
    {noreply,working(Backend,Message,S#{planner=>Backend})};
handle_info({match_phase,Ref,Stage},S=#{job:=#{ref:=Ref,kind:=match}})
  when Stage=:=scanning; Stage=:=catalog; Stage=:=matching ->
    {noreply,match_stage(Stage,S)};
handle_info({player_start,Ref},S=#{job:=#{ref:=Ref,kind:=prepare}})->
    {noreply,loading_player(S)};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref,kind:=match},stage:=catalog})->
    {noreply,request_failed(catalog_indexing,S)};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref,kind:=match},stage:=scanning})->
    {noreply,request_failed(music_scan_timeout,S)};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref,kind:=plan},planner:=B}) when B=:=ecai; B=:=ollama ->
    {noreply,request_failed({intent_timeout,B},S)};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref,kind:=K}}) when K=:=match; K=:=plan ->
    {noreply,request_failed(timeout,S)};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref,kind:=voice}})->
    {noreply,voice_error(timeout,cancel_job(S))};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref,kind:=prepare,pid:=Pid},stage:=fetching})->
    exit(Pid,kill),
    {noreply,complete_job({fetch_error,timeout},S)};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref}})->
    {noreply,failed(timeout,cancel_job(S))};
handle_info({'DOWN',Mon,process,_,Reason},S=#{job:=#{mon:=Mon,kind:=voice}})->
    {noreply,voice_error({worker_down,Reason},finish_job(S))};
handle_info({'DOWN',Mon,process,_,Reason},S=#{job:=#{mon:=Mon,kind:=K}}) when K=:=plan; K=:=match ->
    {noreply,request_failed({worker_down,Reason},finish_job(S))};
handle_info({'DOWN',Mon,process,_,Reason},S=#{job:=#{mon:=Mon}})->
    {noreply,failed({worker_down,Reason},finish_job(S))};
handle_info({ahead_result,Slot,Ref,Result,Pid},S) when is_pid(Pid),(Slot=:=staging orelse Slot=:=prefetch) ->
    Next=case maps:get(Slot,S) of
        #{ref:=Ref,timer:=Timer}=Worker ->
            erlang:cancel_timer(Timer),
            ahead_result(Worker,Result,S#{Slot=>undefined});
        _ ->
            discard_stale(Slot,Result,S),S
    end,
    Pid!{received,Ref},{noreply,Next};
handle_info({ahead_timeout,staging,Ref},S=#{staging:=#{ref:=Ref,retiring:=true}=Worker})->
    %% The IPC call can still return a newly appended ID. Keep its lease and
    %% correlate that late result, but do not hold the new request forever.
    TimedOut=S#{staging=>Worker#{timed_out=>true}},
    {noreply,reply_retire_waiter({error,staging_cleanup_timeout},TimedOut)};
handle_info({ahead_timeout,Slot,Ref},S) when Slot=:=staging;Slot=:=prefetch ->
    case maps:get(Slot,S) of
        #{ref:=Ref}=Worker ->
            {noreply,ahead_result(Worker,{error,timeout},cancel_ahead(Slot,S))};
        _ -> {noreply,S}
    end;
handle_info({accounting_error,Id,Reason},S=#{entry:=Id})->
    {noreply,S#{last_error=>{play_accounting,Reason}}};
handle_info({retired_checked,Checked},S)->
    Released=release_retired(Checked,S),sync_protection(Released),
    {noreply,lookahead(Released)};
handle_info({stopped,Anchor},S=#{entry:=Anchor,pending_start:=undefined})->
    {noreply,stopped(S)};
%% A bare end-file is sufficient only for our exact entry. Give MPV the
%% first chance to transition, then use its guarded adjacent-entry command.
handle_info({stage_eof,Anchor,Id,Token},S=#{entry:=Anchor,enabled:=true,
            staged:=#{entry:=Id,watch:=Token}=Stage})->
    Next=S#{staged=>maps:remove(watch,Stage)},
    case Next of
        #{manual_pause:=false,job:=undefined,pending_start:=undefined,
          want_next:=false,skip_pending:=undefined} -> {noreply,demand(eof,Next)};
        _ -> {noreply,Next}
    end;
handle_info({opening_timeout,Id,Token},S=#{enabled:=true,manual_pause:=false,
            pending_start:={Id,opening},staged:=#{entry:=Id,opening:=Token,track:=#{id:=TrackId}},
            queue:=[#{id:=TrackId}|Rest]})->
    {noreply,recover_track(TrackId,Rest,S#{staged=>undefined,pending_start=>undefined})};
handle_info({skip_timeout,Id},S=#{skip_pending:=Id,pending_start:={Id,opening}})->
    %% The opening timer owns this transition once start-file arrived.
    {noreply,S#{skip_pending=>undefined}};
handle_info({skip_timeout,Id},S=#{skip_pending:=Id})->
    {noreply,failed(playback_not_confirmed,S)};
handle_info({kill_worker,Pid},S)->exit(Pid,kill),{noreply,S};
handle_info({tcp,Socket,Line},S=#{socket:=Socket}) when Socket=/=undefined->
    Next=try event(jsx:decode(Line,[return_maps]),S) catch _:_ ->failed(invalid_player_event,S) end,
    _=inet:setopts(Socket,[{active,once}]),{noreply,Next};
handle_info({tcp_closed,Socket},S=#{socket:=Socket})->
    {noreply,observer_lost(S)};
handle_info({tcp_error,Socket,_},S=#{socket:=Socket})->
    _=gen_tcp:close(Socket),{noreply,observer_lost(S)};
%% The observer and isolated integration fixture deliver the same event shape.
handle_info({dj_mpv_event,E},S)->{noreply,event(E,S)};
handle_info(_,S)->{noreply,S}.
terminate(_,S)->
    _=clear_queue((cancel_job(S))#{enabled=>false,leased=>undefined,retired=>#{},staging=>undefined}),
    close_observer(S),ok.
code_change(_,S,_)->
    %% Retire a pre-upgrade one-shot download; its result carried no prepared row.
    Upgraded=case maps:get(prefetch,S,undefined) of
        #{pid:=Pid}=Worker when not is_map_key(kind,Worker) -> exit(Pid,kill),S#{prefetch=>undefined};
        _ -> S
    end,
    {ok,lookahead(maps:merge(initial(maps:get(opts,S)),Upgraded))}.

plan(T,S0)->
    S=hold_queue(S0),
    O=maps:get(opts,S),Current=case maps:get(entry,S) of
        undefined->undefined;
        _->maps:get(current,S)
    end,
    BPM=case Current of #{bpm:=N} when is_number(N)->N;_->undefined end,
    Metadata=case Current of
        Track when is_map(Track)->maps:with([artist,tags],Track);
        _->#{}
    end,
    PlanOpts=O#{context=>maps:get(context,S),current_bpm=>BPM,current_track=>Metadata},
    M=module(intent_module,erm_dj_intent,S),
    launch(plan,fun(Ref,Parent) ->
        Progress=fun(Backend)->Parent!{intent_phase,Ref,Backend},ok end,
        M:plan(T,PlanOpts#{intent_progress=>Progress})
    end,working(planning,<<"Reading your request…"/utf8>>,S#{last_request=>T,planner=>local,last_error=>undefined}),
        bounded(plan_timeout_ms,O,60000,1000,60000)).
choose(S)->choose(maps:get(context,S),S).
choose(C,S0)->
    %% Tightening the source policy must also constrain the old queue if
    %% the requested music cannot be found. Re-rank it from the local index.
    S=case {C,maps:get(context,S0)} of
        {#{cached_only:=true},#{cached_only:=true}} -> hold_queue(S0);
        {#{cached_only:=true},Mix} -> clear_queue(S0#{context=>Mix#{cached_only=>true}});
        _ -> hold_queue(S0)
    end,
    Continue=case {maps:get(current,S),maps:get(queue,S)} of
        {undefined,[]} -> maps:with([source,cached_only],C);
        _ -> maps:get(context,S)
    end,
    M=module(match_module,erm_dj_match,S),Recent=maps:get(recent,S)++maps:get(unavailable,S),
    Stage=case C of #{source:=ektoplazm}->catalog; _->scanning end,
    launch(match,fun(Ref,Parent) ->
        Result=recommend(M,C,Recent,selection_limit(S),fun(P)->Parent!{match_phase,Ref,P} end),
        {selection,C,Result}
    end,
        match_stage(Stage,S#{context=>Continue,last_error=>undefined}),
        bounded(match_timeout_ms,maps:get(opts,S),120000,1000,300000)).
accept(plan,{ok,#{action:=select,context:=C}},S) when is_map(C)->choose(C,S);
accept(plan,{ok,#{action:=volume}=A},S)->
    N=maps:get(value,A,maps:get(level,A,undefined)),
    case is_integer(N) andalso N>=0 andalso N=<100 of
        true->control({volume,N},S);false->failed(invalid_volume,S)
    end;
accept(plan,{ok,#{action:=next}},S)->request_next(S);
accept(plan,{ok,#{action:=previous}},S=#{history:=[]})->request_failed(no_previous_track,S);
accept(plan,{ok,#{action:=previous}},S)->request_previous(S);
accept(plan,{ok,#{action:=A}},S) when A=:=play;A=:=pause;A=:=stop->control(A,S);
accept(plan,{error,R},S)->request_failed(R,S);
accept(plan,_,S)->request_failed(invalid_dj_intent,S);
accept(voice,{ok,T},S)->case text(T) of {ok,Text}->plan(Text,S);_->voice_error(no_speech,S) end;
accept(voice,{error,cancelled},S)->idle_after_cancel(S);
accept(voice,{error,R},S)->voice_error(R,S);
accept(voice,_,S)->voice_error(voice_failed,S);
accept(match,{selection,C,{ok,[T|Rest]}},S) when is_map(T)->
    %% Ranking is cheap; downloading is not. Keep the bounded ranked backlog
    %% even with a small/disabled prefetch window, so one unavailable release
    %% does not discard the remaining matches and strand Next at the same file.
    Queue=fresh(Rest,[maps:get(id,T)],selection_limit(S)-1),
    prepare_next(T,S#{context=>C,queue=>Queue,enabled=>true,manual_pause=>false,eof_pending=>false,recovering=>false});
accept(match,{selection,_,{ok,[]}},S)->request_failed(no_matching_music,S);
accept(match,{selection,C,{error,{no_matching_tracks,_}=R}},S=#{context:=Mix}) when C=/=Mix ->
    Rejected=request_failed(R,S),
    Hint=case {maps:get(current,S),Mix} of
        {undefined,#{source:=ektoplazm}} -> <<" Press Next to browse Ektoplazm.">>;
        {undefined,_} -> <<" Press Next to browse your library.">>;
        _ when map_get(enabled,Rejected)=:=true -> <<" Keeping your current mix.">>;
        _ -> <<" Press Next to continue your mix.">>
    end,
    Message=maps:get(message,Rejected),
    Rejected#{message=><<Message/binary,Hint/binary>>};
accept(match,{selection,_,{error,R}},S)->request_failed(R,S);
accept(match,{error,R},S)->request_failed(R,S);
accept(match,_,S)->request_failed(invalid_recommendation,S);
accept(prepare,{ok,T},S)->
    Prepared=S#{preparing=>T},sync_protection(Prepared),
    case connect_observer(Prepared) of
        {ok,S1}->play(T,S1);
        {error,R,S1}->preparation_failed({player_events,R},S1)
    end;
accept(prepare,{fetch_error,R},S=#{navigation:=#{kind:=previous}})->
    previous_failed({catalog_fetch,R},reject_preparing(S));
accept(prepare,{fetch_error,R},S=#{queue:=[Next|Rest]})->
    prepare_next(Next,(reject_preparing(S))#{queue=>Rest,last_error=>R});
accept(prepare,{fetch_error,R},S)->failed({catalog_fetch,R},reject_preparing(S));
accept(prepare,{setup_error,R},S)->preparation_failed(R,S);
accept(prepare,{{error,R},_},S)->preparation_failed(R,S);
accept(prepare,_,S)->preparation_failed(player_unavailable,S);
accept(play,{ok,T,Entry},S)->
    Id=maps:get(id,T),Recent=lists:sublist([Id|lists:delete(Id,maps:get(recent,S))],40),
    Loaded=(remember_played(T,S))#{current=>T,entry=>Entry,recent=>Recent,leased=>T,preparing=>undefined,retired=>#{},
              pending_start=>undefined,skip_pending=>undefined,want_next=>false,
              paused=>false,manual_pause=>false,last_error=>undefined,ranked=>false,rejected=>[],prefetch_error=>undefined},
    sync_protection(Loaded),
    S1=set_phase(playing,<<"Playing your mix.">>,Loaded),
    case maps:find(Entry,maps:get(ended,S1)) of
        {ok,E}->event(E,S1);
        error->lookahead(S1)
    end;
accept(play,{error,R},S)->failed(R,S);
accept(play,_,S)->failed(playback_failed,S);
accept(skip,{ok,Id},S=#{staged:=#{entry:=Id}})->
    %% IPC accepted the selection. Confirm media opened on the observer connection.
    erlang:send_after(12000,self(),{skip_timeout,Id}),S#{skip_pending=>Id};
accept(skip,{ok,_},S)->lookahead(S);
accept(skip,{error,R},S)->failed(R,S);
accept(eof_probe,_,S=#{entry:=Id,ended:=Ended}) when map_get(<<"reason">>,map_get(Id,Ended))=:= <<"eof">> ->
    %% The observer can win the race with the playlist read. There may
    %% already be no current row by the time the probe returns.
    maybe_eof(S#{eof_pending=>false});
accept(eof_probe,{ok,eof},S)->demand(eof,S#{eof_pending=>false,recovering=>false});
accept(eof_probe,{ok,changed},S=#{staged:=#{}})->S#{eof_pending=>false};
accept(eof_probe,{ok,changed},S)->failed(playback_changed,S#{entry=>undefined});
accept(eof_probe,{ok,waiting},S)->S#{eof_pending=>false};
accept(eof_probe,{error,R},S)->failed(R,S);
accept(control,{ok,Action,Status},S)->lookahead(maybe_eof(accept_control(Action,Status,S)));
accept(control,{error,R},S)->failed(R,S);
accept(control,_,S)->failed(player_unavailable,S).

%% The same visible track can receive several skips before its replacement
%% is ready. Only a manual skip owns this marker; other actions can cancel it.
request_next(S=#{job:=#{manual_skip:=true}})->S;
request_next(S=#{want_next:=manual})->S;
request_next(S=#{skip_pending:=Id}) when Id=/=undefined->S;
request_next(S)->demand(manual,cancel_job(S)).

request_previous(S0=#{history:=[Previous|Rest]}) ->
    %% A request in progress may already have removed its candidate from the
    %% queue. Preserve it behind the recording being left, but commit history
    %% only once MPV confirms that the previous recording actually started.
    Upcoming=upcoming(S0),Current=maps:get(current,S0),
    NextQueue=case Current of
        #{id:=_}->fresh([history_track(Current)|Upcoming],[],selection_limit(S0));
        _->Upcoming
    end,
    S=hold_queue(cancel_job(S0)),
    Navigation=#{kind=>previous,target=>maps:get(id,Previous),history=>Rest,
                 next_queue=>NextQueue,resume_queue=>Upcoming,enabled=>maps:get(enabled,S0)},
    %% Previous may predate the current cached-only request.
    Target=maps:merge(Previous,maps:with([cached_only],maps:get(context,S))),
    prepare_next(Target,S#{queue=>[],navigation=>Navigation,enabled=>true,
                            last_error=>undefined,manual_pause=>false,eof_pending=>false}).

upcoming(#{navigation:=#{kind:=previous,resume_queue:=Queue}})->Queue;
upcoming(S)->
    Queue=maps:get(queue,S),
    case maps:get(preparing,S) of
        #{id:=_}=Preparing->fresh([history_track(Preparing)|Queue],[],selection_limit(S));
        _->Queue
    end.

remember_played(#{id:=Id},S=#{navigation:=#{kind:=previous,target:=Id,history:=History,next_queue:=Queue}})->
    S#{history=>History,queue=>Queue,navigation=>undefined};
remember_played(#{id:=Id},S=#{current:=#{id:=OldId}=Old,history:=History}) when Id=/=OldId ->
    S#{history=>lists:sublist([history_track(Old)|History],40),navigation=>undefined};
remember_played(_,S)->S#{navigation=>undefined}.

%% A historic managed path is only a hint. Preparing it must revalidate its
%% catalog revision and cache contents before it becomes a playback lease.
history_track(#{source:=ektoplazm_catalog}=T)->maps:remove(media,T);
history_track(T)->T.

reject_preparing(S=#{preparing:=#{id:=Id}})->reject_candidate(Id,S);
reject_preparing(S)->S.

%% Retain failed choices across an exhausted batch. A later explicit Next
%% can try untried matches instead of restarting the same eight downloads.
%% Matching may still reuse these IDs when the catalog has no fresh choices.
reject_candidate(Id,S)->
    S#{unavailable=>lists:sublist([Id|lists:delete(Id,maps:get(unavailable,S))],128)}.

previous_failed(Reason,S=#{navigation:=#{resume_queue:=Queue,enabled:=Enabled}})->
    Next=S#{queue=>remaining_queue(Queue,S),navigation=>undefined,preparing=>undefined,
            enabled=>Enabled,last_error=>Reason},
    sync_protection(Next),
    maybe_eof(lookahead(set_phase(error,error_message(Reason),Next))).

preparation_failed(Reason,S=#{navigation:=#{kind:=previous}})->previous_failed(Reason,S);
preparation_failed(Reason,S)->failed(Reason,S).

remaining_queue([#{id:=Id}|Rest],#{current:=#{id:=Id}})->Rest;
remaining_queue(Queue,_)->Queue.

%% Keep a head download alive if EOF or Next arrives midway through it.
%% Its result becomes foreground playback; it never starts a second download.
demand(eof,S=#{enabled:=true,entry:=Entry,staged:=undefined}) when Entry=/=undefined ->
    %% A one-track cache can release the finished recording to make room.
    Next=S#{leased=>undefined,want_next=>eof},sync_protection(Next),fulfill(Next);
demand(Why,S=#{enabled:=true,entry:=Entry}) when Entry=/=undefined ->
    fulfill(S#{want_next=>Why});
demand(manual,S)->mark_skip(advance(S));
demand(_,S)->advance(S).

fulfill(S=#{staged:=#{entry:=Id},entry:=Anchor,want_next:=Why}) ->
    Player=module(player_module,erm_mpv_proc,S),
    Continue=maps:get(paused,S) orelse Why=:=eof,
    Next=launch(skip,fun(Ref,_) ->
        put(erm_dj_job_ref,Ref),
        case permitted_command(Player,advance_next,[Anchor,Id]) of
            ok when Continue -> case permitted_command(Player,play,[]) of
                ok->{ok,Id};{ok,_}->{ok,Id};E->E
            end;
            ok->{ok,Id};
            {error,_}=E->E
        end
    end,S#{want_next=>false,manual_pause=>false,eof_pending=>false},12000),
    mark_skip(Next);
fulfill(S=#{staging:=#{track:=Track}})->
    working(loading_player,track_message(<<"Loading the next track">>,Track),S);
fulfill(S=#{queue:=[#{id:=Id}|Rest],warm:=Warm}) when is_map_key(Id,Warm) ->
    Prepared=maps:get(Id,Warm),Why=maps:get(want_next,S),
    Foreground=S#{queue=>Rest,warm=>maps:remove(Id,Warm),staged=>undefined,stage_error=>undefined,
                  want_next=>false,preparing=>Prepared,manual_pause=>false,eof_pending=>false},
    sync_protection(Foreground),
    advanced(Why,accept(prepare,{ok,Prepared},Foreground));
fulfill(S=#{prefetch:=#{kind:=ranking}})->
    working(matching,<<"Finding the next track…"/utf8>>,S);
fulfill(S=#{queue:=[#{id:=Id}|_],prefetch:=#{track:=#{id:=Id}=Track}})->
    working(fetching,track_message(<<"Preparing the next track">>,Track),S);
fulfill(S)->
    Why=maps:get(want_next,S),
    Anchor=case Why of manual->maps:get(entry,S);eof->undefined end,
    advanced(Why,advance(hold_queue(S#{entry=>Anchor}))).

advanced(manual,S)->mark_skip(S);
advanced(_,S)->S.

mark_skip(S=#{job:=Job}) when is_map(Job)->S#{job=>Job#{manual_skip=>true}};
mark_skip(S)->S.

advance(S=#{queue:=[Next|Rest]}) ->
    prepare_next(Next,S#{queue=>Rest,enabled=>true,last_error=>undefined,manual_pause=>false,eof_pending=>false});
advance(S) -> choose(S).

prepare_next(T,S0) ->
    S=S0#{preparing=>history_track(T)},
    sync_protection(S),
    Player=module(player_module,erm_mpv_proc,S),
    Matcher=module(match_module,erm_dj_match,S),
    {Stage,Message,Timeout}=case remote(T) of
        true when map_get(cached,T)=:=true ->
            {fetching,track_message(<<"Checking cached audio">>,T),240000};
        true->{fetching,track_message(<<"Preparing Ektoplazm audio">>,T),240000};
        false->{preparing,track_message(<<"Preparing playback">>,T),30000}
    end,
    launch(prepare,fun(Ref,Parent) ->
        case prepare_after_retirement(Player,Parent,Ref) of
            ok->case prepare_track(T,Matcher) of
                {ok,Prepared}->Parent!{player_start,Ref},{Player:ensure_started(),Prepared};
                {error,Reason}->{fetch_error,Reason}
            end;
            {error,Reason}->{setup_error,Reason}
        end
    end,working(Stage,Message,S),Timeout).

prepare_after_retirement(Player,Parent,Ref) ->
    case gen_server:call(Parent,{before_prepare,Ref},20000) of
        {ok,Retired}->
            Checked=check_retired(Player,Retired),
            gen_server:call(Parent,{release_retired,Ref,Checked},5000);
        Error->Error
    end.

prepare_track(#{source:=ektoplazm_catalog}=T,Matcher) -> Matcher:prepare(T);
prepare_track(T,_) -> {ok,T}.

prefetch_limit(#{opts:=O}) ->
    Legacy=bounded(queue_depth,O,3,1,8)-1,
    bounded(prefetch_limit,O,Legacy,0,8).

selection_limit(S)->max(8,prefetch_limit(S)+1).

%% The queue preserves recommendation order. Only its head can be appended
%% to MPV. Further entries may download serially while that append is pending.
lookahead(S=#{enabled:=true,current:=#{},entry:=Entry,job:=undefined,want_next:=Why})
  when Entry=/=undefined, Why=/=false -> fulfill(S);
lookahead(S=#{enabled:=true,current:=#{},entry:=Entry,job:=Job}) when Entry=/=undefined,
    (Job=:=undefined orelse map_get(kind,Job)=:=voice orelse map_get(kind,Job)=:=control) ->
    case prefetch_limit(S) of
        0 -> S;
        Limit -> fill_window(Limit,stage_head(S))
    end;
lookahead(S)->S.

stage_head(S=#{queue:=[#{id:=Id}|_],warm:=Warm,entry:=Anchor,staged:=undefined,
               staging:=undefined,stage_error:=undefined}) when is_map_key(Id,Warm) ->
    M=module(match_module,erm_dj_match,S),P=module(player_module,erm_mpv_proc,S),
    T=maps:get(Id,Warm),
    %% A declined follow-up may need to re-stage the original head. Wait
    %% until the last cancelled append is reconciled with MPV first.
    Retiring=lists:any(fun(#{protected:=B})->B end,maps:values(maps:get(retired,S))),
    case {Retiring,erlang:function_exported(M,stage,4)} of
        {true,_} -> S;
        {false,true} -> start_ahead(staging,staging,T,fun(Ref)->stage_track(M,T,P,Anchor,Ref) end,15000,S);
        _ -> S#{stage_error=>unsupported}
    end;
stage_head(S)->S.

stage_track(M,T,P,Anchor,Ref) ->
    case M:stage(T,P,Anchor,Ref) of
        {error,playback_changed}=Changed ->
            %% Without keep-open, the anchor can finish just before append.
            %% Only an empty/finished owned tail may fall back to a direct load.
            case P:command(get_property,[<<"playlist">>],3000) of
                {ok,[]} -> {error,anchor_ended};
                {ok,Rows} when is_list(Rows) ->
                    case {lists:last(Rows),lists:any(fun(R)->maps:get(<<"current">>,R,false) end,Rows)} of
                        {#{<<"id">>:=Anchor},false}->{error,anchor_ended};
                        _->Changed
                    end;
                _ -> Changed
            end;
        Result -> Result
    end.

%% A full disk or unavailable gateway can reject every row. Bound failed
%% attempts per playing track as well as ready files in the window.
fill_window(Limit,S=#{rejected:=Bad}) when length(Bad)>=2,length(Bad)>=Limit->S;
fill_window(_,S=#{prefetch:=Worker}) when is_map(Worker)->S;
fill_window(Limit,S=#{queue:=Queue,warm:=Warm,ranked:=Ranked}) ->
    M=module(match_module,erm_dj_match,S),
    case [T || #{id:=Id}=T <- lists:sublist(Queue,Limit),not is_map_key(Id,Warm)] of
        [T|_] ->
            %% Defer a speculative transfer behind a cached or local head.
            %% As soon as it becomes current, reconsider the next candidate.
            case maps:is_key(maps:get(id,hd(Queue)),Warm) andalso
                 resident(hd(Queue)) andalso not resident(T) of
                true -> S;
                false ->
                    sync_protection(S,[T]),
                    start_ahead(prefetch,preparing,T,fun(_)->prepare_track(T,M) end,240000,S)
            end;
        [] when length(Queue)<Limit,not Ranked ->
            C=maps:get(context,S),
            Recent=maps:get(recent,S)++[maps:get(id,T) || T<-Queue]++maps:get(rejected,S)++maps:get(unavailable,S),
            start_ahead(prefetch,ranking,undefined,fun(_)->recommend(M,C,Recent,max(8,Limit+1),fun(_)->ok end) end,
                        bounded(match_timeout_ms,maps:get(opts,S),120000,1000,300000),S#{ranked=>true});
        [] -> S
    end.

recommend(M,Context,Recent,Limit,Progress) ->
    _=code:ensure_loaded(M),
    case erlang:function_exported(M,recommend,4) of
        true->M:recommend(Context,Recent,Limit,Progress);
        false->M:recommend(Context,Recent,Limit)
    end.

start_ahead(Slot,Kind,Track,Fun,Timeout,S) ->
    Parent=self(),Ref=make_ref(),
    %% The append may reach MPV as this server is shutting down. Its worker
    %% owns cleanup until the server acknowledges receiving the exact new ID.
    Pid=case Slot of
        staging ->
            Player=module(player_module,erm_mpv_proc,S),
            spawn(fun()->
                Mon=monitor(process,Parent),Result=run_ahead(Fun,Ref),
                Parent!{ahead_result,Slot,Ref,Result,self()},
                receive
                    {received,Ref}->demonitor(Mon,[flush]);
                    {'DOWN',Mon,process,Parent,_}->
                        case Result of
                            {ok,#{path:=Path},Id}->discard_next(Player,Id,Path);
                            _->ok
                        end
                end
            end);
        prefetch ->
            spawn_link(fun()->Parent!{ahead_result,Slot,Ref,run_ahead(Fun,Ref),self()} end)
    end,
    Timer=erlang:send_after(Timeout,self(),{ahead_timeout,Slot,Ref}),
    S#{Slot=>#{kind=>Kind,ref=>Ref,pid=>Pid,timer=>Timer,track=>Track}}.

run_ahead(Fun,Ref)->try Fun(Ref) catch Class:Reason->{error,{Class,Reason}} end.

ahead_result(#{kind:=ranking},{ok,Rows},S=#{queue:=Q,current:=#{id:=Current}}) when is_list(Rows) ->
    Exclude=[Current|[maps:get(id,T) || T<-Q]++maps:get(rejected,S)],
    Added=fresh(Rows,Exclude,prefetch_limit(S)-length(Q)),
    %% Some backends return one item even when asked for several. Keep
    %% filling while a response makes progress, stopping once nothing is new.
    Next=S#{queue=>Q++Added,ranked=>Added=:=[]},lookahead(Next);
ahead_result(#{kind:=ranking},_,S)->lookahead(S);
ahead_result(#{kind:=preparing,track:=#{id:=Id}},{ok,#{id:=Id}=Prepared},S=#{warm:=Warm}) ->
    Ready=S#{warm=>Warm#{Id=>Prepared}},
    %% The prepared file is about to be handed to MPV. Promote the reservation
    %% even when the prefetch window is full and fill_window starts no worker.
    sync_protection(Ready),lookahead(Ready);
ahead_result(#{kind:=preparing,track:=#{id:=Id}},Failure,S=#{queue:=Q,rejected:=Bad}) ->
    Rejected=[Id|Bad],
    Queue=case length(Rejected)>=max(2,prefetch_limit(S)) andalso maps:get(want_next,S)=:=false of
        true->Q;
        false->[T || T<-Q,maps:get(id,T)=/=Id]
    end,
    Next=(reject_candidate(Id,S))#{queue=>Queue,rejected=>Rejected,prefetch_error=>failure_reason(Failure)},
    sync_protection(Next),lookahead(Next);
ahead_result(#{kind:=staging,retiring:=true},{ok,T,Id},S=#{pending_start:=Started})->
    Retired=retire_stage(Id,T,S),
    Next=case Started of
        {Id,loaded}->adopt_retired(Id,Retired);
        {Id,opening}->Retired;
        undefined->Retired;
        _->foreign_start(Retired)
    end,
    sync_protection(Next),finish_retirement(Next);
ahead_result(#{kind:=staging,retiring:=true},_,S=#{pending_start:=undefined})->
    sync_protection(S),finish_retirement(S);
ahead_result(#{kind:=staging,retiring:=true},_,S)->foreign_start(S);
ahead_result(#{kind:=staging},{ok,T,Id},S=#{pending_start:=Started}) ->
    Next=S#{staged=>#{entry=>Id,track=>T}},
    case Started of
        {Id,loaded} -> adopt_stage(Next);
        {Id,opening} -> opening_stage(Next);
        undefined -> lookahead(Next);
        _ -> foreign_start(Next)
    end;
ahead_result(#{kind:=staging},{error,playback_changed},S)->foreign_start(S);
ahead_result(#{kind:=staging},_,S=#{pending_start:=Id}) when Id=/=undefined->foreign_start(S);
ahead_result(#{kind:=staging},Error,S)->lookahead(S#{stage_error=>Error}).

failure_reason({error,Reason})->Reason;
failure_reason(_)->invalid_prepare_result.

fresh(_,_,Limit) when Limit=<0->[];
fresh(Rows,Exclude,Limit)->
    {_,Items}=lists:foldl(fun
        (#{id:=Id}=T,{Seen,Acc}) when not is_map_key(Id,Seen),length(Acc)<Limit ->
            {Seen#{Id=>true},[T|Acc]};
        (_Row,Result)->Result
    end,{maps:from_keys(Exclude,true),[]},Rows),
    lists:reverse(Items).

adopt_stage(S=#{entry:=Old,staged:=#{entry:=Id,track:=T},queue:=[_|Rest],warm:=Warm}) ->
    M=module(match_module,erm_dj_match,S),
    %% Playlist persistence/legacy probing can block. Its outcome never replays
    %% the already-loaded audio or holds the session's player permit callback.
    Parent=self(),
    spawn_link(fun()->
        Result = try M:started(T)
                 catch
                     throw:Value -> Value;
                     exit:Why -> {'EXIT',Why};
                     error:Why:Stack -> {'EXIT',{Why,Stack}}
                 end,
        case Result of
            {ok,_}->ok;
            ok->ok;
            Reason->Parent!{accounting_error,Id,Reason}
        end
    end),
    TrackId=maps:get(id,T),
    Recent=lists:sublist([TrackId|lists:delete(TrackId,maps:get(recent,S))],40),
    discard(Old,maps:get(current,S),S),
    Next=(remember_played(T,S))#{current=>T,entry=>Id,leased=>T,queue=>Rest,staged=>undefined,retired=>#{},
            warm=>maps:remove(TrackId,Warm),ranked=>false,rejected=>[],prefetch_error=>undefined,stage_error=>undefined,
            pending_start=>undefined,skip_pending=>undefined,want_next=>false,manual_pause=>false,paused=>false,eof_pending=>false,
            recent=>Recent,last_error=>undefined},
    sync_protection(Next),
    case maps:get(job,Next) of
        #{kind:=voice}->lookahead(Next);
        #{kind:=eof_probe}->lookahead(set_phase(playing,<<"Playing your mix.">>,cancel_job(Next)));
        _->lookahead(set_phase(playing,<<"Playing your mix.">>,Next))
    end.

adopt_retired(Id,S=#{retired:=Retired}) ->
    %% An owned append can start just before a new selection removes it.
    %% Reflect the audio MPV really opened without cancelling that selection
    %% or replacing the history/forward queue captured by Previous.
    #{track:=T}=maps:get(Id,Retired),Navigation=maps:get(navigation,S),
    Progress=maps:with([phase,stage,message],S),
    Adopted=adopt_stage(S#{staged=>#{entry=>Id,track=>T},
                          queue=>[T|maps:get(queue,S)],navigation=>undefined}),
    Next=(maps:merge(Adopted,Progress))#{navigation=>Navigation},
    sync_protection(Next),Next.

foreign_start(S)->failed(playback_changed,(cancel_job(S))#{entry=>undefined,leased=>undefined,retired=>#{}}).

discard_stale(staging,{ok,T,Id},S)->discard(Id,T,S);
discard_stale(_,_,_)->ok.
discard(Id,#{path:=Path},S)->
    Player=module(player_module,erm_mpv_proc,S),
    spawn(fun()->discard_next(Player,Id,Path) end),ok.

discard_next(Player,Id,Path) ->
    try Player:command(discard_next,[Id,Path],3000)
    catch _:_ -> ok
    end.

retire_stage(Id,T,S) ->
    Token=make_ref(),Entry=#{track=>T,token=>Token,protected=>true},
    Retired=(maps:get(retired,S))#{Id=>Entry},
    Player=module(player_module,erm_mpv_proc,S),Parent=self(),
    %% Most canceled appends are still queued. Confirm their removal and
    %% release the cache pin even if the new intent/selection later fails.
    spawn(fun()->Parent!{retired_checked,check_retired(Player,#{Id=>Entry})} end),
    S#{retired=>Retired}.

check_retired(Player,Retired) ->
    [begin
        _=discard_next(Player,Id,Path),
        Check=try Player:command(get_property,[<<"playlist">>],3000) of
            {ok,Rows} when is_list(Rows)->
                Active=[maps:get(<<"id">>,Row,undefined) || Row<-Rows,is_map(Row),
                        maps:get(<<"current">>,Row,false) orelse maps:get(<<"playing">>,Row,false)],
                case [Row || #{<<"id">>:=RowId}=Row<-Rows,RowId=:=Id] of
                    []->absent;
                    [_|_]->case lists:member(Id,Active) of true->{active,Active};false->retained end
                end;
            _->retained
        catch _:_ ->retained end,
        {Id,Token,Check}
    end || {Id,#{token:=Token,track:=#{path:=Path},protected:=true}}<-maps:to_list(Retired)].

release_retired(Checked,S) ->
    lists:foldl(fun
        ({Id,Token,Result},Acc=#{retired:=Retired})->
            case maps:get(Id,Retired,undefined) of
                #{token:=Token}=Entry when Result=:=absent ->
                    Acc#{retired=>Retired#{Id=>Entry#{protected=>false}}};
                #{token:=Token} ->
                    case Result of
                        {active,Active}->
                            %% The owned successor is now MPV's current row.
                            %% Its old anchor no longer needs a playback pin,
                            %% even if file-loaded is still in the observer's mailbox.
                            case lists:member(maps:get(entry,Acc),Active) of
                                true->Acc;
                                false->Acc#{leased=>undefined}
                            end;
                        _->Acc
                    end;
                _->Acc
            end
    end,S,Checked).

finish_retirement(S) ->
    Next=reply_retire_waiter({ok,maps:get(retired,S)},S),
    %% A typed Next retires the old append while planning. Its demand may
    %% then wait in fulfill/1 with no foreground job. Once the append replies,
    %% resume that demand instead of leaving loading_player stuck forever.
    %% Preserve the existing observer confirmation path for an opening entry.
    case Next of
        #{pending_start:=undefined} -> lookahead(Next);
        _ -> Next
    end.

reply_retire_waiter(Reply,S=#{job:=#{retire_waiter:=From}=Job})->
    gen_server:reply(From,Reply),S#{job=>maps:remove(retire_waiter,Job)};
reply_retire_waiter(_,S)->S.

cancel_ahead(Slot,S)->
    case maps:get(Slot,S) of
        #{timer:=Timer,pid:=Pid} ->
            erlang:cancel_timer(Timer),
            %% A stage command can already be in MPV. Let it report its precise
            %% entry ID for removal in the stale-result handler.
            case Slot of staging->ok;prefetch->exit(Pid,kill) end,
            S#{Slot=>undefined};
        undefined -> S
    end.

clear_queue(S) -> hold_queue(S#{queue=>[]}).

hold_queue(S) ->
    S1=case maps:get(staged,S) of
        #{entry:=Id,track:=T}->
            %% This owned append may already have won the EOF race. Keep its
            %% identity and file protected until the replacement is confirmed.
            case maps:get(enabled,S) of
                true->retire_stage(Id,T,S);
                false->discard(Id,T,S),S
            end;
        undefined->S
    end,
    Staging=case maps:get(staging,S1) of
        Worker when is_map(Worker)->Worker#{retiring=>true};
        undefined->undefined
    end,
    Clean=(cancel_ahead(prefetch,S1))#{staged=>undefined,staging=>Staging,warm=>#{},
        ranked=>false,rejected=>[],prefetch_error=>undefined,stage_error=>undefined,preparing=>undefined,
        skip_pending=>undefined,want_next=>false,navigation=>undefined},
    sync_protection(Clean),
    Clean.

sync_protection(S)->sync_protection(S,[]).
sync_protection(S,New) ->
    case whereis(erm_dj_catalog) of
        undefined -> ok;
        _ ->
            %% A ranked but unprepared cache entry is still evictable. Pinning
            %% those candidates can prevent the higher-ranked head from fitting.
            Active=case maps:get(prefetch,S) of
                #{kind:=preparing,track:=T}->[T];
                _->[]
            end,
            Preparing=maps:get(preparing,S),
            Ready=case Preparing of #{media:=_}->[Preparing];_->[] end,
            Reserved=case Preparing of #{media:=_}->[];_->[Preparing] end,
            Retired=[T || #{track:=T,protected:=true}<-maps:values(maps:get(retired,S))],
            Retiring=case maps:get(staging,S) of #{retiring:=true,track:=T1}->[T1];_->[] end,
            Protected=[maps:get(leased,S)|Ready++maps:values(maps:get(warm,S))++Retired++Retiring],
            Pending=Reserved++Active++New,
            erm_dj_catalog:set_queue(session,
                [Id || #{source:=ektoplazm_catalog,id:=Id} <- Protected],
                [Id || #{source:=ektoplazm_catalog,id:=Id} <- Pending])
    end.

resident(#{source:=ektoplazm_catalog}=T) -> maps:get(cached,T,false)=:=true;
resident(_) -> true.

remote(#{source:=ektoplazm_catalog}) -> true;
remote(_) -> false.

play(T,S)->
    M=module(match_module,erm_dj_match,S),Player=module(player_module,erm_mpv_proc,S),
    launch(play,fun(Ref,_)->
        put(erm_dj_job_ref,Ref),
        case permit(Ref) of
            false->{error,cancelled};
            true->case M:play(T) of
                ok->resume_loaded(Player,T);
                {ok,Played} when is_map(Played)->resume_loaded(Player,Played);
                {error,_}=E->E;
                _->{error,playback_failed}
            end
        end
    end,loading_player(S#{entry=>undefined,eof_pending=>false}),15000).
resume_loaded(Player,T)->
    %% MPV retains its pause flag across loadfile, including keep-open EOF.
    %% This explicit selection owns the resume; a canceled generation cannot.
    case permitted_command(Player,play,[]) of
        ok->playing_entry(Player,T);
        {ok,_}->playing_entry(Player,T);
        {error,_}=E->E;
        _->{error,player_unavailable}
    end.
playing_entry(Player,T)->
    case Player:command(get_property,[<<"playlist">>],3000) of
        {ok,Rows} when is_list(Rows)->
            Entries=[E||E<-Rows,is_map(E),maps:get(<<"current">>,E,false)=:=true],
            case Entries of
                [#{<<"id">>:=Id,<<"filename">>:=Path}|_] ->
                    case same_path(Path,maps:get(path,T,undefined)) of
                        true->{ok,T,Id};false->{error,playback_changed}
                    end;
                _->{error,playback_not_confirmed}
            end;
        _->{error,playback_not_confirmed}
    end.
same_path(A,B) when (is_binary(A) orelse is_list(A)),(is_binary(B) orelse is_list(B))->
    unicode:characters_to_binary(filename:absname(A))=:=unicode:characters_to_binary(filename:absname(B));
same_path(_,_) ->false.

control(Action,S)->
    Player=module(player_module,erm_mpv_proc,S),
    launch(control,fun(Ref,_) ->
        put(erm_dj_job_ref,Ref),
        case Action of
            {volume,N}->control_reply(permitted_command(Player,set_volume,[N]),Action,#{});
            stop->control_reply(permitted_command(Player,stop,[]),stop,#{});
            pause->control_reply(permitted_command(Player,pause,[]),pause,#{});
            _->case Player:command(status,[],3000) of
                {ok,#{idle_active:=true}}->{ok,choose,#{}};
                {ok,#{pause:=Paused}=Status}->
                    Next=case {Action,Paused} of {toggle,false}->pause;_->play end,
                    control_reply(permitted_command(Player,Next,[]),Next,Status);
                _->{error,player_unavailable}
            end
        end
    end,case Action of stop->S#{enabled=>false,entry=>undefined};pause->S#{manual_pause=>true};_->S end,12000).
permitted_command(Player,Action,Args)->
    case permit(get(erm_dj_job_ref)) of
        true->Player:command(Action,Args,3000);false->{error,cancelled}
    end.
control_reply(ok,A,S)->{ok,A,S};
control_reply({ok,_},A,S)->{ok,A,S};
control_reply({error,_}=E,_,_)->E;
control_reply(_,_,_)->{error,player_unavailable}.
accept_control(choose,_,S)->choose(S);
accept_control(stop,_,S)->set_phase(idle,<<"Stopped.">>,clear_queue(S#{enabled=>false,entry=>undefined,leased=>undefined,paused=>false,retired=>#{}}));
accept_control(pause,_,S)->set_phase(paused,<<"Paused.">>,S#{paused=>true,manual_pause=>true});
accept_control(play,_,S)->set_phase(playing,<<"Playing.">>,S#{paused=>false,manual_pause=>false});
accept_control({volume,_},_,S)->set_phase(playback_phase(S),<<"Volume updated.">>,S).

connect_observer(S=#{socket:=Socket}) when Socket=/=undefined->{ok,S};
connect_observer(S)->
    O=maps:get(opts,S),
    case maps:get(observe_player,O,true) of
        false->{ok,S};
        true->Player=module(player_module,erm_mpv_proc,S),
            case gen_tcp:connect({local,Player:ipc_path()},0,
                [binary,{packet,line},{packet_size,65536},{active,once}],250) of
                {ok,Socket}->
                    %% A read-only subscription on a dedicated connection. All
                    %% mutations still go through the existing MPV owner.
                    Request=jsx:encode(#{command=>[<<"observe_property">>,1,<<"pause">>]}),
                    EOF=jsx:encode(#{command=>[<<"observe_property">>,2,<<"eof-reached">>]}),
                    case gen_tcp:send(Socket,[Request,<<"\n">>,EOF,<<"\n">>]) of
                        ok->{ok,S#{socket=>Socket}};
                        {error,R}->gen_tcp:close(Socket),{error,R,S}
                    end;
                {error,R}->{error,R,S}
            end
    end.
close_observer(#{socket:=undefined})->ok;
close_observer(#{socket:=Socket})->gen_tcp:close(Socket).
observer_lost(S)->
    failed(player_disconnected,(cancel_job(S))#{socket=>undefined,entry=>undefined,leased=>undefined,ended=>#{},retired=>#{}}).
event(#{<<"event">>:=<<"start-file">>,<<"playlist_entry_id">>:=Id},S=#{entry:=Id})->S;
event(#{<<"event">>:=<<"start-file">>,<<"playlist_entry_id">>:=Id},S=#{staged:=#{entry:=Id}})->
    opening_stage(S);
event(#{<<"event">>:=<<"start-file">>,<<"playlist_entry_id">>:=Id},
      S=#{retired:=Retired,job:=#{kind:=K}})
  when is_map_key(Id,Retired),(K=:=plan orelse K=:=match orelse K=:=prepare orelse K=:=play)->
    S#{pending_start=>{Id,opening}};
event(#{<<"event">>:=<<"start-file">>,<<"playlist_entry_id">>:=Id},S=#{staging:=Worker}) when is_map(Worker)->
    S#{pending_start=>{Id,opening}};
event(#{<<"event">>:=<<"start-file">>},S=#{enabled:=true,entry:=Entry}) when Entry=/=undefined->
    foreign_start(S);
%% file-loaded carries no ID. It belongs to the most recent start-file
%% on this same ordered observer stream.
event(#{<<"event">>:=<<"file-loaded">>},S=#{pending_start:={Id,opening},staged:=#{entry:=Id}})->
    adopt_stage(S);
event(#{<<"event">>:=<<"file-loaded">>},S=#{pending_start:={Id,opening},retired:=Retired})
  when is_map_key(Id,Retired)->
    adopt_retired(Id,S);
event(#{<<"event">>:=<<"file-loaded">>},S=#{pending_start:={Id,opening}})->
    S#{pending_start=>{Id,loaded}};
event(#{<<"event">>:=<<"end-file">>,<<"playlist_entry_id">>:=Id,<<"reason">>:=<<"error">>},
      S=#{pending_start:={Id,opening},staged:=#{entry:=Id,track:=#{id:=TrackId}},
          queue:=[#{id:=TrackId}|Rest]})->
    %% MPV never opened this successor. It must not enter history or be
    %% charged a play. Only other already-ranked choices can replace it.
    recover_track(TrackId,Rest,S#{staged=>undefined,pending_start=>undefined});
event(#{<<"event">>:=<<"end-file">>,<<"playlist_entry_id">>:=Id},S=#{pending_start:={Id,opening}})->
    failed(track_playback_failed,(cancel_job(S))#{entry=>undefined,leased=>undefined});
event(#{<<"event">>:=<<"end-file">>,<<"playlist_entry_id">>:=Id}=E,S)->
    Ended0=maps:get(ended,S),
    Ended=case map_size(Ended0)>=16 of true->#{Id=>E};false->Ended0#{Id=>E} end,
    S1=S#{ended=>Ended},
    case {maps:get(entry,S),maps:get(enabled,S),maps:get(job,S),maps:get(<<"reason">>,E,<<>>),maps:get(manual_pause,S)} of
        {Id,true,_,<<"eof">>,false} when map_get(staged,S1)=/=undefined ->
            watch_stage(S1#{recovering=>false});
        {Id,true,undefined,<<"eof">>,false}->demand(eof,S1#{recovering=>false});
        {Id,true,_,<<"eof">>,false}->S1#{recovering=>false};
        {Id,true,#{kind:=skip},<<"stop">>,_}->S1;
        {Id,false,_,<<"eof">>,_}->hold_queue(S1#{entry=>undefined,leased=>undefined});
        {Id,true,_,<<"stop">>,_} when map_get(staged,S1)=/=undefined;map_get(staging,S1)=/=undefined ->
            %% MPRIS/MPV Next also reports stop before start-file. Give its
            %% adjacent start event a chance to identify the new entry.
            erlang:send_after(200,self(),{stopped,Id}),S1;
        {Id,_,_,<<"stop">>,_}->stopped(S1);
        {Id,true,undefined,<<"error">>,false} when map_get(staged,S1)=/=undefined,
                                                   map_get(recovering,S1)=:=false ->
            watch_stage(S1#{recovering=>true});
        {Id,true,undefined,<<"error">>,false} when map_get(staging,S1)=:=undefined ->
            recover_track(maps:get(id,maps:get(current,S1)),maps:get(queue,S1),S1);
        {Id,_,_,<<"error">>,_}->failed(track_playback_failed,(cancel_job(S1))#{entry=>undefined,leased=>undefined});
        {Id,_,_,<<"quit">>,_}->observer_lost(S1);
        _->S1
    end;
event(#{<<"event">>:=<<"property-change">>,<<"name">>:=<<"eof-reached">>,<<"data">>:=true},S)->
    maybe_eof(S#{eof_pending=>true});
event(#{<<"event">>:=<<"property-change">>,<<"name">>:=<<"eof-reached">>,<<"data">>:=false},S)->
    S#{eof_pending=>false};
event(#{<<"event">>:=<<"property-change">>,<<"name">>:=<<"pause">>,<<"data">>:=B},S)
  when is_boolean(B)->
    S1=case B of false->S#{paused=>false,manual_pause=>false};true->S#{paused=>true} end,
    case {maps:get(entry,S1),maps:get(job,S1)} of
        {undefined,_}->S1;
        {_,undefined}->set_phase(case B of true->paused;false->playing end,
            case B of true-><<"Paused.">>;false-><<"Playing your mix.">> end,S1);
        {_,#{pause_probe:=_}} when B=:=false->
            finish_pause_probe(resume,S1);
        {Id,#{kind:=K}} when B=:=true,not map_get(paused,S),
                             (K=:=plan orelse K=:=match orelse K=:=prepare)->
            inspect_busy_pause(Id,S1);
        _->S1
    end;
event(_,S)->S.

opening_stage(S=#{staged:=#{opening:=_}})->S;
opening_stage(S=#{staged:=#{entry:=Id}=Stage})->
    Token=make_ref(),
    erlang:send_after(12000,self(),{opening_timeout,Id,Token}),
    S#{staged=>Stage#{opening=>Token},pending_start=>{Id,opening}}.

watch_stage(S=#{entry:=Anchor,staged:=#{entry:=Id}=Stage,pending_start:=undefined,
                skip_pending:=undefined,job:=undefined}) when not is_map_key(watch,Stage) ->
    Token=make_ref(),
    erlang:send_after(750,self(),{stage_eof,Anchor,Id,Token}),
    S#{staged=>Stage#{watch=>Token}};
watch_stage(S)->S.

%% Retry at most one failed playback per successful transition. Do not
%% re-rank an exhausted queue or take over a pause, stop or new request.
recover_track(Id,Queue,S=#{enabled:=true,manual_pause:=false,recovering:=false,
                            navigation:=undefined,job:=Job})
  when Job=:=undefined;map_get(kind,Job)=:=skip;map_get(kind,Job)=:=eof_probe ->
    case [T || #{id:=Other}=T <- Queue,Other=/=Id] of
        [Next|Rest] ->
            Clean=hold_queue(cancel_job(reject_candidate(Id,S))),
            prepare_next(Next,Clean#{leased=>undefined,queue=>Rest,recovering=>true,
                                      last_error=>track_playback_failed,eof_pending=>false});
        [] -> playback_failed(S)
    end;
recover_track(_,_,S)->playback_failed(S).

playback_failed(S)->failed(track_playback_failed,(cancel_job(S))#{entry=>undefined,leased=>undefined}).

stopped(S)->set_phase(idle,<<"Playback stopped. Auto DJ is off.">>,
    clear_queue((cancel_job(S))#{entry=>undefined,leased=>undefined,enabled=>false,retired=>#{}})).

%% --keep-open=yes pauses at the last sample instead of emitting end-file.
%% Confirm both the entry identity and eof-reached through the MPV owner before
%% advancing; an arbitrary idle/paused status is never an autoplay signal.
maybe_eof(S=#{enabled:=true,manual_pause:=false,job:=undefined,entry:=Id,want_next:=false,skip_pending:=undefined})
  when Id=/=undefined ->
    %% end-file can arrive while a voice or control worker is busy. Its exact
    %% entry ID is already authenticated by the observer; after the worker
    %% completes there may no longer be a current MPV row to probe.
    case maps:find(Id,maps:get(ended,S)) of
        {ok,#{<<"reason">>:=<<"eof">>}} when map_get(staged,S)=:=undefined->demand(eof,S);
        {ok,#{<<"reason">>:=<<"eof">>}}->watch_stage(S);
        _->probe_pending_eof(S)
    end;
maybe_eof(S)->S.

probe_pending_eof(S=#{eof_pending:=true,entry:=Id}) ->
    Player=module(player_module,erm_mpv_proc,S),
    launch(eof_probe,fun(_,_) -> owned_eof(Player,Id,3000) end,S,10000);
probe_pending_eof(S)->S.

owned_eof(Player,Id,Timeout)->
    case Player:command(get_property,[<<"playlist">>],Timeout) of
        {ok,Rows} when is_list(Rows)->
            case [maps:get(<<"id">>,E,undefined)||E<-Rows,is_map(E),maps:get(<<"current">>,E,false)=:=true] of
                [Id]->case Player:command(get_property,[<<"eof-reached">>],Timeout) of
                    {ok,true}->{ok,eof};{ok,false}->{ok,waiting};_->{error,player_unavailable}
                end;
                _->{ok,changed}
            end;
        _->{error,player_unavailable}
    end.

inspect_busy_pause(Id,S=#{job:=Job})->
    Owner=self(), Token=make_ref(), Player=module(player_module,erm_mpv_proc,S),
    %% If MPV cannot confirm EOF, honour Pause. Keep status and transport
    %% responsive even when the player owner is busy with another IPC request.
    Timer=erlang:send_after(1500,Owner,{pause_probe,Token,pause}),
    Pid=spawn_link(fun()->
        Decision=try owned_eof(Player,Id,600) of
            {ok,eof}->resume;
            _->pause
        catch _:_ -> pause end,
        Owner!{pause_probe,Token,Decision}
    end),
    S#{job=>Job#{pause_probe=>{Token,Pid,Timer}}}.

finish_pause_probe(pause,S)->
    set_phase(paused,<<"Paused.">>,clear_queue(cancel_job(S#{manual_pause=>true})));
finish_pause_probe(resume,S=#{job:=Job})->
    stop_pause_probe(Job),
    Next=S#{job=>maps:without([pause_probe,held_result],Job)},
    case maps:find(held_result,Job) of
        {ok,Result}->complete_job(Result,Next);
        error->Next
    end.
stop_pause_probe(#{pause_probe:={_,Pid,Timer}})->
    erlang:cancel_timer(Timer),
    exit(Pid,kill);
stop_pause_probe(_)->ok.


launch(Kind,Fun,S,Timeout)->
    Parent=self(),Ref=make_ref(),
    {Pid,Mon}=spawn_opt(fun()->
        R=try Fun(Ref,Parent) catch C:E->{error,{Kind,C,E}} end,
        Parent!{dj_result,Ref,R}
    end,[link,monitor]),
    Timer=erlang:send_after(Timeout,self(),{job_timeout,Ref}),
    Job=#{kind=>Kind,ref=>Ref,pid=>Pid,mon=>Mon,timer=>Timer},
    %% The visualizer's public capture ID is distinct from the worker reply token.
    S#{job=>case Kind of voice->Job#{mic_ref=>make_ref()};_->Job end}.
complete_job(Result,S=#{job:=#{kind:=Kind}=Job})->
    Next=accept(Kind,Result,finish_job(S)),
    %% Matching and preparation may hand off to another worker. Confirmation
    %% of playback finishes the skip even if that entry immediately emits EOF.
    Continued=case Job of
        #{manual_skip:=true} when Kind=:=match; Kind=:=prepare -> mark_skip(Next);
        _ -> Next
    end,
    maybe_eof(Continued).

finish_job(S=#{job:=undefined})->S;
finish_job(S=#{job:=J})->
    stop_pause_probe(J),clear_mic_level(J),
    erlang:cancel_timer(maps:get(timer,J)),erlang:demonitor(maps:get(mon,J),[flush]),S#{job=>undefined}.
clear_mic_level(#{kind:=voice,mic_ref:=Ref,mic_level:=_})->push_mic_level(Ref,0.0);
clear_mic_level(_)->ok.
push_mic_level(Ref,Level)->
    case whereis(erm_mpv) of
        Pid when is_pid(Pid)->Pid!{dj_mic_level,Ref,Level};
        undefined->ok
    end.
cancel_job(S=#{job:=undefined})->S;
cancel_job(S=#{job:=#{pid:=Pid,kind:=voice}})->
    Pid!cancel,erlang:send_after(750,self(),{kill_worker,Pid}),finish_job(S);
cancel_job(S=#{job:=#{pid:=Pid}})->exit(Pid,kill),finish_job(S).
set_phase(P,M,S)->S#{phase=>P,stage=>P,message=>M}.
working(Stage,Message,S)->S#{phase=>thinking,stage=>Stage,message=>Message}.
loading_player(S)->
    working(loading_player,track_message(<<"Loading in MPV">>,maps:get(preparing,S)),S).
track_message(Prefix,#{title:=Title}) when is_binary(Title),byte_size(Title)>0 ->
    <<Prefix/binary," · "/utf8,Title/binary>>;
track_message(Prefix,_) -> Prefix.
match_stage(scanning,S)->working(scanning,<<"Checking your music library…"/utf8>>,S);
match_stage(catalog,S)->working(catalog,<<"Checking the Ektoplazm catalog…"/utf8>>,S);
match_stage(matching,S)->working(matching,<<"Ranking matching tracks…"/utf8>>,S).
%% A failed recording never replaced the playing mix. Keep its queue and Auto state.
voice_error(R,S)->maybe_eof(set_phase(error,error_message(R),S#{last_error=>R})).
failed(R,S=#{navigation:=#{resume_queue:=Queue}})->
    halt_mix(R,S#{queue=>remaining_queue(Queue,S),navigation=>undefined});
failed(R,S)->halt_mix(R,S#{queue=>[]}).
halt_mix(R,S)->set_phase(error,error_message(R),hold_queue((cancel_job(S))#{enabled=>false,last_error=>R})).

%% Only planning/matching errors come here. A rejected refinement did not
%% replace the active mix. Preserve Auto, its constraints and any exact EOF
%% received while the worker ran. A first request must never broaden itself.
request_failed(R,S=#{enabled:=true,entry:=Id,current:=#{}}) when Id=/=undefined ->
    Kept=set_phase(error,error_message(R),(cancel_job(S))#{last_error=>R}),
    lookahead(maybe_eof(Kept));
request_failed(R,S)->halt_mix(R,S).
error_message({Kind,#{request:=#{cached_only:=true}}}) when Kind=:=empty_library; Kind=:=no_matching_tracks ->
    <<"No local or cached tracks match. Try a different request or remove 'cached only'.">>;
error_message({empty_library,#{request:=#{source:=ektoplazm}}})->
    <<"The Ektoplazm catalog has no playable tracks yet. Check its indexing progress.">>;
error_message({no_matching_tracks,#{request:=#{source:=ektoplazm,tags:=[_|_]=Tags}=Request}})
  when length(Tags)=<8 ->
    Styles=lists:join(" and ",Tags),
    Artist=case Request of #{artist:=A} when is_binary(A)->[" by ",A]; _->[] end,
    Tempo=case maps:get(tempo,Request,undefined) of
        #{min:=Lo,max:=Hi} when is_integer(Lo),is_integer(Hi)->
            io_lib:format(" at ~B to ~B BPM",[Lo,Hi]);
        Bpm when is_integer(Bpm)->io_lib:format(" around ~B BPM",[Bpm]);
        _->[]
    end,
    %% Keep model-provided labels on one line in the player, even for a
    %% request with eight long tags. last_error retains the complete filters.
    Filters=unicode:characters_to_binary([Styles,Artist,Tempo]),
    Line=re:replace(Filters,"[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]+"," ",[global,unicode,{return,binary}]),
    Display=case string:length(Line)>120 of
        true->[string:slice(Line,0,119),16#2026];
        false->[Line,"."]
    end,
    unicode:characters_to_binary(["No playable Ektoplazm tracks match ",Display]);
error_message({no_matching_tracks,#{request:=#{source:=ektoplazm}}})->
    <<"No Ektoplazm tracks match those filters. Try a different artist, genre or tempo.">>;
error_message({Kind,D}) when (Kind=:=empty_library orelse Kind=:=no_matching_tracks),is_map(D)->
    library_message(Kind,D);
error_message(empty_library)-><<"No audio files were found. Check your configured music folders.">>;
error_message(unsupported_request)-><<"Try a genre, artist, tempo, or 'play Ektoplazm tracks'.">>;
error_message(unsupported_exclusion)-><<"Choose the artist or genre you want to hear. Exclusions are unsupported.">>;
error_message(unclear_request)-><<"Specify a genre, artist, tempo, or music source.">>;
error_message(invalid_dj_json)-><<"The planner returned malformed JSON. Try a direct request such as 'play ambient from Ektoplazm'.">>;
error_message(invalid_dj_intent)-><<"The planner returned an invalid DJ action. Try a direct request such as 'play ambient from Ektoplazm'.">>;
error_message(invalid_volume)-><<"Choose a volume from 0 to 100.">>;
error_message(volume_out_of_range)->error_message(invalid_volume);
error_message(invalid_tempo)-><<"Choose a tempo such as 110 BPM or 100 to 120 BPM.">>;
error_message(tempo_out_of_range)-><<"Choose a tempo between 20 and 300 BPM.">>;
error_message({intent_timeout,ecai})-><<"ECAI took too long to interpret the request. Check the model service.">>;
error_message({intent_timeout,ollama})-><<"Ollama took too long to interpret the request. Check the model service.">>;
error_message({intent_unavailable,Reason})->intent_error(Reason);
error_message(intent_unavailable)-><<"The DJ language model is unavailable. Check the planner configuration.">>;
error_message(no_matching_tracks)-><<"No indexed tracks match that artist, genre or tempo.">>;
error_message(scan_cancelled)-><<"Your music library changed during scanning. Try the request again.">>;
error_message(no_previous_track)-><<"No previous track in this session yet.">>;
error_message({catalog_fetch,cached_file_changed})-><<"The cached recording failed verification. Choose another track.">>;
error_message(needs_track_reference)-><<"Start a track with artist or style tags, then try again.">>;
error_message({catalog_fetch,not_cached})-><<"The recording is no longer cached. Try another cached track.">>;
error_message(track_playback_failed)-><<"MPV could not open the recording. Check the file or try Next.">>;
error_message(needs_tempo_reference)-><<"Choose a tempo first, such as 110 BPM, then ask for faster or slower.">>;
error_message({whisper_cli_not_found,_})->
    <<"Talk needs whisper-cli. Open Voice settings and select the Whisper CLI executable.">>;
error_message({whisper_model_not_found,_})->
    <<"Talk needs a Whisper model. Open Voice settings and select your ggml model file.">>;
error_message(wake_microphone_busy)-><<"The microphone is in use. Try Talk again when the other capture or settings change finishes.">>;
error_message({wake_microphone,_})-><<"Could not pause the wake listener for Talk. Check Voice settings and try again.">>;
error_message({wake_microphone_restore,_})-><<"Could not resume the wake listener after Talk. Check its status in Voice settings.">>;
error_message({recorder_not_found,_})->
    <<"Talk could not find arecord. Install alsa-utils or set the DJ voice recorder path.">>;
error_message({tool_open,recorder,_})-><<"Could not start arecord. Check the recorder path and permissions.">>;
error_message({capture_exit,_})-><<"Microphone capture failed. Check the ALSA input device and whether it is busy.">>;
error_message({tool_open,transcriber,_})-><<"Could not start whisper-cli. Check its path and permissions in Voice settings.">>;
error_message({transcriber_exit,_})-><<"Whisper could not transcribe this recording. Check the CLI and model in Voice settings.">>;
error_message(missing_or_oversized_transcript)-><<"Whisper did not return a usable transcript. Check the CLI and model in Voice settings.">>;
error_message(configure_local_whisper_cli_and_model)-><<"Voice needs a local Whisper executable and model. You can type a request meanwhile.">>;
error_message(configure_arecord)-><<"The microphone recorder is unavailable. Configure arecord or type a request.">>;
error_message(invalid_voice_configuration)-><<"Check your local Whisper and microphone configuration, or type a request.">>;
error_message(no_speech_audio)-><<"No speech was captured. Try again closer to the microphone, or type a request.">>;
error_message(empty_transcript)-><<"I did not hear a request. Try again or type it below.">>;
error_message(whisper_unavailable)-><<"Voice needs a local Whisper executable and model. You can type a request meanwhile.">>;
error_message({voice_configuration,_})-><<"Open Voice settings to check the selected Whisper configuration.">>;
error_message(music_library_unavailable)-><<"The music library is unavailable. Start the playlist service and try again.">>;
error_message(music_backend_timeout)-><<"The music matcher took too long. Please try again.">>;
error_message(music_scan_timeout)-><<"Checking the music library took too long. Check scan status before trying again.">>;
error_message({music_backend_unavailable,_})-><<"The selected music backend is unavailable. Choose the automatic or ERM backend and try again.">>;
error_message({music_backend_failed,_})-><<"The selected music backend failed. Choose the automatic or ERM backend and try again.">>;
error_message(music_backend_unavailable)-><<"The music matcher is unavailable. Check DJ backend status and try again.">>;
error_message(capture_timeout)-><<"The microphone did not finish recording. Try again or type a request.">>;
error_message(transcription_timeout)-><<"Whisper took too long. Try again or type a request.">>;
error_message(ecai_music_unavailable)-><<"The music matcher is unavailable. Check DJ backend status and try again.">>;
error_message(no_matching_music)-><<"No matching music yet. Try another artist, genre or tempo.">>;
error_message(no_speech)-><<"I did not hear a request. Try again or type it below.">>;
error_message(timeout)-><<"That took too long. Please try again.">>;
error_message(catalog_disabled)-><<"The Ektoplazm catalog is disabled. Enable it in the DJ settings.">>;
error_message(catalog_indexing)-><<"The Ektoplazm catalog is still indexing its first playable releases.">>;
error_message({catalog_index,_})-><<"The Ektoplazm index is unavailable. Check catalog status for the source error.">>;
error_message({catalog_fetch,R}) when R=:=quota_exceeded; R=:=quota_exhausted ->
    <<"The DJ audio quota cannot fit the selected recording. Check cache usage and the quota.">>;
error_message({catalog_fetch,insufficient_free_space})->
    <<"The playback disk has too little free space for this recording.">>;
error_message({catalog_fetch,{ipfs_rpc,_}})->
    <<"The DJ could not reach Kubo to prepare the recording. Check the configured IPFS API.">>;
error_message({catalog_fetch,{http_status,Status}}) when is_integer(Status)->
    unicode:characters_to_binary(io_lib:format(
        "The recording download returned HTTP ~B. Try Next or check the catalog source.",[Status]));
error_message({catalog_fetch,timeout})->
    <<"The recording download timed out. Try Next or check the catalog connection.">>;
error_message({catalog_fetch,{connect,_}})->
    <<"Could not connect to the recording download server. Check the catalog connection.">>;
error_message({catalog_fetch,{transport,_}})->
    <<"The recording download connection failed. Check the catalog connection and try Next.">>;
error_message({catalog_fetch,archive_track_not_found})->
    <<"The selected track was not found in the downloaded album. Try Next.">>;
error_message({catalog_fetch,ambiguous_archive_track})->
    <<"The downloaded album has ambiguous track names. Try Next or check the catalog entry.">>;
error_message({catalog_fetch,audio_too_large})->
    <<"This recording exceeds the configured audio size limit. Try Next or raise that limit.">>;
error_message({catalog_fetch,archive_too_large})->
    <<"This album exceeds the configured archive size limit. Try Next or raise that limit.">>;
error_message({catalog_fetch,body_too_large})->
    <<"The recording download exceeds the configured download size limit. Try Next or raise that limit.">>;
error_message({catalog_fetch,size_limit_exceeded})->
    <<"The recording download exceeds the configured download size limit. Try Next or raise that limit.">>;
error_message({catalog_fetch,protected_cache_changed})->
    <<"The cached recording changed while it was in use. Try Next after that recording finishes.">>;
error_message({catalog_fetch,{cleanup_pending,_}})->
    <<"The audio cache has unfinished cleanup. Check catalog status, then try Next again.">>;
error_message({catalog_fetch,_})-><<"The catalog audio could not be prepared. Check DJ catalog status for the download or quota error.">>;
error_message(player_unavailable)-><<"MPV is unavailable. Check the player service and try Play again.">>;
error_message(playback_not_confirmed)-><<"MPV did not confirm the selected track. Check player status.">>;
error_message(staging_cleanup_timeout)->
    <<"MPV did not finish updating the next-track queue. Check player status, then try again.">>;
error_message(player_disconnected)-><<"Player disconnected. Press play to reconnect.">>;
error_message(playback_changed)-><<"Playback changed outside the DJ. Auto DJ is off.">>;
error_message({player_events,_})-><<"Could not connect to the player. Please try again.">>;
error_message(_)-><<"DJ request failed. See last_error in erm_dj_session:status().">>.
intent_error({Backend,Reason}) when Backend=:=ecai; Backend=:=ollama ->
    Name=case Backend of ecai-><<"ECAI">>; ollama-><<"Ollama">> end,
    Detail=case Reason of
        unavailable -> <<" is unavailable. Check the configured model service.">>;
        timeout -> <<" took too long to interpret the request.">>;
        busy -> <<" is busy. Try the request again shortly.">>;
        model_unavailable -> <<" could not load the configured model. Check the model name and installation.">>;
        model_required -> <<" needs a model selected in the DJ planner settings.">>;
        insufficient_balance -> <<" reports insufficient balance for this inference request.">>;
        pending -> <<" could not return a final result. Check the inference status before retrying.">>;
        unauthorized -> <<" denied access. Check the service credentials.">>;
        invalid_response -> <<" returned an unreadable answer to the DJ.">>;
        invalid_configuration -> <<" needs a valid DJ planner configuration.">>;
        _ -> <<" could not complete inference. Check the model service.">>
    end,
    <<Name/binary,Detail/binary>>;
intent_error({ollama_http_status,404})-><<"Ollama could not find the configured model or chat endpoint. Check the DJ model name and endpoint.">>;
intent_error({ollama_http_status,_})-><<"Ollama rejected the DJ request. Check the model service.">>;
intent_error({ollama_request_failed,_})-><<"The DJ could not reach Ollama. Check the configured model service.">>;
intent_error(invalid_ollama_response)-><<"Ollama returned an empty or unreadable response. Check the configured model.">>;
intent_error(_)->error_message(intent_unavailable).
library_message(Kind,D)->
    Scan=maps:get(scan,D,#{}),Request=maps:get(request,D,#{}),
    Local=maps:get(local_audio_tracks,D,0),
    MissingTempo=maps:is_key(tempo,Request) andalso maps:get(before_tempo,D,0)>0
        andalso maps:get(bpm_tagged_before_tempo,D,0)=:=0,
    MissingGenre=maps:get(tags,Request,[])=/=[] andalso maps:get(before_genre,D,0)>0
        andalso maps:get(genre_tagged_before_genre,D,0)=:=0,
    case {maps:get(last_error,Scan,undefined),Kind,maps:get(ffprobe_available,Scan,true),
          maps:get(probe_failures,Scan,0),MissingTempo,MissingGenre} of
        {{no_media_dirs_available,_},empty_library,_,_,_,_}->
            <<"Music folders are unavailable. Check your mounts and ERM media paths.">>;
        {_,empty_library,_,_,_,_}->
            <<"No playable audio files were found. Check your configured music folders.">>;
        {_,_,false,_,_,_} when Local>0->
            <<"ffprobe is unavailable. Install FFmpeg so ERM can read local artist, genre and BPM tags.">>;
        {_,_,_,Failures,_,_} when Failures>0,Local>0->
            unicode:characters_to_binary(io_lib:format(
                "No tracks match. Tags could not be read from ~p media files; check the scan status.",[Failures]));
        {_,_,_,_,true,_}->
            <<"The matching tracks have no BPM tags. Choose a request without tempo or add BPM tags.">>;
        {_,_,_,_,_,true}->
            <<"The matching tracks have no genre tags. Choose an artist or add genre tags.">>;
        _->unicode:characters_to_binary(io_lib:format(
            "No tracks match. ~p audio tracks available; ~p have genre tags and ~p have BPM tags.",
            [maps:get(audio_tracks,D,0),maps:get(genre_tagged,D,0),maps:get(bpm_tagged,D,0)]))
    end.
idle_after_cancel(S)->maybe_eof(set_phase(playback_phase(S),<<"Voice request cancelled.">>,S)).
playback_phase(#{paused:=true})->paused;
playback_phase(#{current:=T}) when is_map(T)->playing;
playback_phase(_)->idle.
public(S)->
    P=maps:get(phase,S),
    {MicRef,MicLevel}=case {P,maps:get(job,S)} of
        {listening,#{kind:=voice,mic_ref:=Ref}=Voice}->{Ref,maps:get(mic_level,Voice,0.0)};
        _->{undefined,0.0}
    end,
    Preparing=case maps:get(preparing,S) of
        Track when is_map(Track)->maps:with([id,title,artist,source],Track);
        _ -> undefined
    end,
    #{phase=>P,state=>P,stage=>maps:get(stage,S,P),planner=>maps:get(planner,S,undefined),
      preparing=>Preparing,message=>maps:get(message,S),enabled=>maps:get(enabled,S),
      active=>maps:get(enabled,S),busy=>maps:get(job,S)=/=undefined orelse maps:get(want_next,S)=/=false orelse maps:get(skip_pending,S)=/=undefined,
      prefetch=>ahead_status(S),
      can_previous=>maps:get(history,S)=/=[],
      current=>maps:get(current,S),context=>maps:get(context,S),
      queue=>[maps:with([id,title,artist,tags,score,source,cached],T) || T<-maps:get(queue,S)],
      last_request=>maps:get(last_request,S),last_error=>maps:get(last_error,S),
      mic_ref=>MicRef,mic_level=>MicLevel,voice_backend=>whisper,talk_backend=>whisper_cli,matcher=>erm_dj_engine}.
ahead_status(#{warm:=Warm,prefetch:=Worker,staging:=Staging,staged:=Staged}=S) ->
    Limit=prefetch_limit(S),Exhausted=length(maps:get(rejected,S))>=max(2,Limit),
    {State,Track}=case {Worker,Staging,Staged} of
        {#{kind:=K,track:=T},_,_}->{K,T};
        {_,#{track:=T},_}->{staging,T};
        {_,_,#{track:=T}}->{ready,T};
        _ when map_get(stage_error,S)=/=undefined;Exhausted->{unavailable,undefined};
        _ -> {idle,undefined}
    end,
    #{limit=>Limit,ready=>map_size(Warm),state=>State,error=>maps:get(prefetch_error,S),track=>summary(Track),
      staged=>case Staged of #{track:=Head}->summary(Head);_->undefined end}.
summary(T) when is_map(T)->maps:with([id,title,artist,source],T);
summary(_)->undefined.
module(Key,Default,S)->maps:get(Key,maps:get(opts,S),Default).
voice_timeout(O)->bounded(voice_timeout_ms,O,45000,5000,180000).
bounded(K,O,D,Lo,Hi)->case maps:get(K,O,D) of N when is_integer(N),N>=Lo,N=<Hi->N;_->D end.
text(T) when is_binary(T);is_list(T)->
    try unicode:characters_to_binary(T) of
        B when is_binary(B),byte_size(B)=<2000->case string:trim(B) of <<>>->{error,empty_request};V->{ok,V} end;
        _->{error,request_too_long}
    catch _:_->{error,invalid_request} end;
text(_)->{error,invalid_request}.
