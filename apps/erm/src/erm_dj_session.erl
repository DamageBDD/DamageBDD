%% Autonomous local DJ. Model work and audio capture never run in the server.
%% Only an EOF for this session's exact MPV playlist entry advances the set.
-module(erm_dj_session).
-behaviour(gen_server).
-export([start/0,start_link/0,start_link/1,child_spec/0,status/0,request/1,
         listen/0,cancel_listen/0,toggle/0,next/0,enable/1,permit/1]).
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
status()->case whereis(?MODULE) of undefined->public(initial(#{}));_->call(status) end.
request(Text)->call_started({request,Text}).
listen()->call_started(listen).
cancel_listen()->call(cancel_listen).
toggle()->call_started(toggle).
next()->call_started(next).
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
    {ok,initial(O)};
init(_)->{stop,invalid_dj_session_options}.
initial(O)->#{opts=>O,enabled=>false,phase=>idle,
    message=><<"Ask for an artist, genre or tempo.">>,context=>#{},current=>undefined,
    queue=>[],prefetch=>undefined,preparing=>undefined,leased=>undefined,
    recent=>[],last_request=><<>>,last_error=>undefined,job=>undefined,planner=>undefined,stage=>idle,
    socket=>undefined,entry=>undefined,ended=>#{},paused=>false,manual_pause=>false,eof_pending=>false}.

handle_call(status,_,S)->{reply,public(S),S};
handle_call({permit,Ref},_,S)->
    {reply,case maps:get(job,S) of #{ref:=Ref,kind:=K} when K=:=play;K=:=control->true;_->false end,S};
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
        (clear_queue(cancel_job(S)))#{enabled=>false})};
handle_call({enable,true},_,S=#{entry:=Entry,current:=Current}) when Entry=/=undefined,is_map(Current)->
    {reply,ok,maybe_eof(set_phase(playback_phase(S),<<"Auto DJ is on.">>,S#{enabled=>true}))};
handle_call({enable,true},_,S)->{reply,ok,choose(cancel_job(S))};
handle_call(next,_,S)->{reply,ok,request_next(S)};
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
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref}})->
    {noreply,failed(timeout,cancel_job(S))};
handle_info({'DOWN',Mon,process,_,Reason},S=#{job:=#{mon:=Mon,kind:=voice}})->
    {noreply,voice_error({worker_down,Reason},finish_job(S))};
handle_info({'DOWN',Mon,process,_,Reason},S=#{job:=#{mon:=Mon}})->
    {noreply,failed({worker_down,Reason},finish_job(S))};
handle_info({prefetched,Ref},S=#{prefetch:=#{ref:=Ref}})->
    {noreply,S#{prefetch=>undefined}};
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
    _=clear_queue((cancel_job(S))#{leased=>undefined}),close_observer(S),ok.
code_change(_,S,_)->{ok,S}.

plan(T,S0)->
    S=hold_queue(S0),
    O=maps:get(opts,S),Current=maps:get(current,S),
    BPM=case Current of #{bpm:=N} when is_number(N)->N;_->undefined end,
    PlanOpts=O#{context=>maps:get(context,S),current_bpm=>BPM},
    M=module(intent_module,erm_dj_intent,S),
    launch(plan,fun(Ref,Parent) ->
        Progress=fun(Backend)->Parent!{intent_phase,Ref,Backend},ok end,
        M:plan(T,PlanOpts#{intent_progress=>Progress})
    end,working(planning,<<"Reading your request…"/utf8>>,S#{last_request=>T,planner=>local,last_error=>undefined}),
        bounded(plan_timeout_ms,O,60000,1000,60000)).
choose(S)->choose(maps:get(context,S),S).
choose(C,S0)->
    %% Until matching succeeds, Next still owns the existing mix and queue.
    %% On a first request its recovery scope is the requested music source.
    S=hold_queue(S0),
    Continue=case {maps:get(current,S),maps:get(queue,S)} of
        {undefined,[]} -> maps:with([source],C);
        _ -> maps:get(context,S)
    end,
    M=module(match_module,erm_dj_match,S),Recent=maps:get(recent,S),
    Stage=case C of #{source:=ektoplazm}->catalog; _->scanning end,
    launch(match,fun(Ref,Parent) ->
        _=code:ensure_loaded(M),
        Result=case erlang:function_exported(M,recommend,4) of
            true->M:recommend(C,Recent,8,fun(P)->Parent!{match_phase,Ref,P} end);
            false->M:recommend(C,Recent,8)
        end,
        {selection,C,Result}
    end,
        match_stage(Stage,S#{context=>Continue,enabled=>true,last_error=>undefined,manual_pause=>false,eof_pending=>false}),
        bounded(match_timeout_ms,maps:get(opts,S),120000,1000,300000)).
accept(plan,{ok,#{action:=select,context:=C}},S) when is_map(C)->choose(C,S);
accept(plan,{ok,#{action:=volume}=A},S)->
    N=maps:get(value,A,maps:get(level,A,undefined)),
    case is_integer(N) andalso N>=0 andalso N=<100 of
        true->control({volume,N},S);false->failed(invalid_volume,S)
    end;
accept(plan,{ok,#{action:=next}},S)->request_next(S);
accept(plan,{ok,#{action:=A}},S) when A=:=play;A=:=pause;A=:=stop->control(A,S);
accept(plan,{error,R},S)->request_failed(R,S);
accept(plan,_,S)->request_failed(invalid_dj_intent,S);
accept(voice,{ok,T},S)->case text(T) of {ok,Text}->plan(Text,S);_->voice_error(no_speech,S) end;
accept(voice,{error,cancelled},S)->idle_after_cancel(S);
accept(voice,{error,R},S)->voice_error(R,S);
accept(voice,_,S)->voice_error(voice_failed,S);
accept(match,{selection,C,{ok,[T|Rest]=Rows}},S) when is_map(T)->
    %% Local-only sessions keep ranking anew on every advance. A remote
    %% result builds a small explicit queue so its next download can overlap
    %% playback, while subsequent requests can still replace the entire mix.
    Queue=case lists:any(fun remote/1,Rows) of
        true->lists:sublist(Rest,bounded(queue_depth,maps:get(opts,S),3,1,8)-1);
        false->[]
    end,
    prepare_next(T,S#{context=>C,queue=>Queue});
accept(match,{selection,_,{ok,[]}},S)->request_failed(no_matching_music,S);
accept(match,{selection,C,{error,{no_matching_tracks,_}=R}},S=#{context:=Mix}) when C=/=Mix ->
    Rejected=request_failed(R,S),
    Hint=case {maps:get(current,S),Mix} of
        {undefined,#{source:=ektoplazm}} -> <<" Press Next to browse Ektoplazm.">>;
        {undefined,_} -> <<" Press Next to browse your library.">>;
        _ -> <<" Press Next to continue your mix.">>
    end,
    Message=maps:get(message,Rejected),
    Rejected#{message=><<Message/binary,Hint/binary>>};
accept(match,{selection,_,{error,R}},S)->request_failed(R,S);
accept(match,{error,R},S)->request_failed(R,S);
accept(match,_,S)->request_failed(invalid_recommendation,S);
accept(prepare,{ok,T},S)->
    case connect_observer(S) of
        {ok,S1}->play(T,S1);
        {error,R,S1}->failed({player_events,R},S1)
    end;
accept(prepare,{fetch_error,R},S=#{queue:=[Next|Rest]})->
    prepare_next(Next,S#{queue=>Rest,last_error=>R});
accept(prepare,{fetch_error,R},S)->failed({catalog_fetch,R},S);
accept(prepare,{{error,R},_},S)->failed(R,S);
accept(prepare,_,S)->failed(player_unavailable,S);
accept(play,{ok,T,Entry},S)->
    Id=maps:get(id,T),Recent=lists:sublist([Id|lists:delete(Id,maps:get(recent,S))],40),
    Loaded=S#{current=>T,entry=>Entry,recent=>Recent,leased=>T,preparing=>undefined,
              paused=>false,manual_pause=>false,eof_pending=>false,last_error=>undefined},
    sync_protection(Loaded),
    S1=set_phase(playing,<<"Playing your mix.">>,Loaded),
    case maps:find(Entry,maps:get(ended,S1)) of
        {ok,E}->event(E,S1);
        error->prefetch_next(S1)
    end;
accept(play,{error,R},S)->failed(R,S);
accept(play,_,S)->failed(playback_failed,S);
accept(eof_probe,{ok,eof},S)->advance(S#{entry=>undefined,leased=>undefined,eof_pending=>false});
accept(eof_probe,{ok,changed},S)->failed(playback_changed,S#{entry=>undefined});
accept(eof_probe,{ok,waiting},S)->S#{eof_pending=>false};
accept(eof_probe,{error,R},S)->failed(R,S);
accept(control,{ok,Action,Status},S)->maybe_eof(accept_control(Action,Status,S));
accept(control,{error,R},S)->failed(R,S);
accept(control,_,S)->failed(player_unavailable,S).

%% The same visible track can receive several skips before its replacement
%% is ready. Only a manual skip owns this marker; other actions can cancel it.
request_next(S=#{job:=#{manual_skip:=true}})->S;
request_next(S)->mark_skip(advance(cancel_job(S))).

mark_skip(S=#{job:=Job}) when is_map(Job)->S#{job=>Job#{manual_skip=>true}};
mark_skip(S)->S.

advance(S=#{queue:=[Next|Rest]}) ->
    prepare_next(Next,S#{queue=>Rest,enabled=>true,last_error=>undefined,manual_pause=>false,eof_pending=>false});
advance(S) -> choose(S).

prepare_next(T,S0) ->
    S=stop_prefetch(S0#{preparing=>T}),
    sync_protection(S),
    Player=module(player_module,erm_mpv_proc,S),
    Matcher=module(match_module,erm_dj_match,S),
    {Stage,Message,Timeout}=case remote(T) of
        true->{fetching,track_message(<<"Preparing Ektoplazm audio">>,T),240000};
        false->{preparing,track_message(<<"Preparing playback">>,T),12000}
    end,
    launch(prepare,fun(Ref,Parent) ->
        case prepare_track(T,Matcher) of
            {ok,Prepared}->Parent!{player_start,Ref},{Player:ensure_started(),Prepared};
            {error,Reason}->{fetch_error,Reason}
        end
    end,working(Stage,Message,S),Timeout).

prepare_track(#{source:=ektoplazm_catalog}=T,Matcher) -> Matcher:prepare(T);
prepare_track(T,_) -> {ok,T}.

prefetch_next(S=#{queue:=[#{source:=ektoplazm_catalog}=Next|_]}) ->
    Parent=self(),Ref=make_ref(),Matcher=module(match_module,erm_dj_match,S),
    Pid=spawn_link(fun()->
        try prepare_track(Next,Matcher) after Parent!{prefetched,Ref} end
    end),
    S#{prefetch=>#{pid=>Pid,ref=>Ref}};
prefetch_next(S) -> S.

stop_prefetch(S=#{prefetch:=#{pid:=Pid}}) -> exit(Pid,kill),S#{prefetch=>undefined};
stop_prefetch(S) -> S.

clear_queue(S) -> hold_queue(S#{queue=>[]}).

hold_queue(S) ->
    Clean=stop_prefetch(S#{preparing=>undefined}),
    sync_protection(Clean),
    Clean.

sync_protection(S) ->
    case whereis(erm_dj_catalog) of
        undefined -> ok;
        _ ->
            Rows=[maps:get(leased,S),maps:get(preparing,S)|maps:get(queue,S)],
            erm_dj_catalog:set_queue([Id || #{source:=ektoplazm_catalog,id:=Id} <- Rows])
    end.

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
    end,loading_player(S#{entry=>undefined}),15000).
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
accept_control(stop,_,S)->set_phase(idle,<<"Stopped.">>,clear_queue(S#{enabled=>false,entry=>undefined,leased=>undefined,paused=>false}));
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
    failed(player_disconnected,(cancel_job(S))#{socket=>undefined,entry=>undefined}).
event(#{<<"event">>:=<<"end-file">>,<<"playlist_entry_id">>:=Id}=E,S)->
    Ended0=maps:get(ended,S),
    Ended=case map_size(Ended0)>=16 of true->#{Id=>E};false->Ended0#{Id=>E} end,
    S1=S#{ended=>Ended},
    case {maps:get(entry,S),maps:get(enabled,S),maps:get(job,S),maps:get(<<"reason">>,E,<<>>),maps:get(manual_pause,S)} of
        {Id,true,undefined,<<"eof">>,false}->advance(S1#{entry=>undefined,leased=>undefined});
        {Id,false,_,<<"eof">>,_}->hold_queue(S1#{entry=>undefined,leased=>undefined});
        {Id,_,_,<<"stop">>,_}->set_phase(idle,<<"Playback stopped. Auto DJ is off.">>,
            clear_queue((cancel_job(S1))#{entry=>undefined,leased=>undefined,enabled=>false}));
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

%% --keep-open=yes pauses at the last sample instead of emitting end-file.
%% Confirm both the entry identity and eof-reached through the MPV owner before
%% advancing; an arbitrary idle/paused status is never an autoplay signal.
maybe_eof(S=#{enabled:=true,manual_pause:=false,eof_pending:=true,job:=undefined,entry:=Id})
  when Id=/=undefined->
    Player=module(player_module,erm_mpv_proc,S),
    launch(eof_probe,fun(_,_) -> owned_eof(Player,Id,3000) end,S,10000);
maybe_eof(S)->S.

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
    case Job of
        #{manual_skip:=true} when Kind=:=match; Kind=:=prepare -> mark_skip(Next);
        _ -> Next
    end.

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
failed(R,S)->request_failed(R,S#{queue=>[]}).
request_failed(R,S)->set_phase(error,error_message(R),(hold_queue(cancel_job(S)))#{enabled=>false,last_error=>R}).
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
error_message({catalog_fetch,_})-><<"The catalog audio could not be prepared. Check DJ catalog status for the download or quota error.">>;
error_message(player_unavailable)-><<"MPV is unavailable. Check the player service and try Play again.">>;
error_message(playback_not_confirmed)-><<"MPV did not confirm the selected track. Check player status.">>;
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
idle_after_cancel(S)->set_phase(playback_phase(S),<<"Voice request cancelled.">>,S).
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
      active=>maps:get(enabled,S),busy=>maps:get(job,S)=/=undefined,
      current=>maps:get(current,S),context=>maps:get(context,S),
      queue=>[maps:with([id,title,artist,tags,score,source],T) || T<-maps:get(queue,S)],
      last_request=>maps:get(last_request,S),last_error=>maps:get(last_error,S),
      mic_ref=>MicRef,mic_level=>MicLevel,voice_backend=>whisper,talk_backend=>whisper_cli,matcher=>erm_dj_engine}.
module(Key,Default,S)->maps:get(Key,maps:get(opts,S),Default).
voice_timeout(O)->bounded(voice_timeout_ms,O,45000,5000,180000).
bounded(K,O,D,Lo,Hi)->case maps:get(K,O,D) of N when is_integer(N),N>=Lo,N=<Hi->N;_->D end.
text(T) when is_binary(T);is_list(T)->
    try unicode:characters_to_binary(T) of
        B when is_binary(B),byte_size(B)=<2000->case string:trim(B) of <<>>->{error,empty_request};V->{ok,V} end;
        _->{error,request_too_long}
    catch _:_->{error,invalid_request} end;
text(_)->{error,invalid_request}.
