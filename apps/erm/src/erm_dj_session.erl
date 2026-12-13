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
    recent=>[],last_request=><<>>,last_error=>undefined,job=>undefined,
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
        Mod:capture(O,fun(Phase)->Parent!{voice_phase,Ref,Phase} end)
    end,set_phase(listening,<<"Listening… say what you would like to hear.">>,S1),voice_timeout(O))};
handle_call(cancel_listen,_,S=#{job:=#{kind:=voice}})->
    {reply,ok,idle_after_cancel(cancel_job(S))};
handle_call(cancel_listen,_,S)->{reply,ok,S};
handle_call({enable,false},_,S)->
    {reply,ok,set_phase(idle,<<"Auto DJ is off. Playback continues.">>,
        (clear_queue(cancel_job(S)))#{enabled=>false})};
handle_call({enable,true},_,S=#{entry:=Entry,current:=Current}) when Entry=/=undefined,is_map(Current)->
    {reply,ok,maybe_eof(set_phase(playback_phase(S),<<"Auto DJ is on.">>,S#{enabled=>true}))};
handle_call({enable,true},_,S)->{reply,ok,choose(cancel_job(S))};
handle_call(next,_,S)->{reply,ok,advance(cancel_job(S))};
handle_call(toggle,_,S=#{job:=#{kind:=K}}) when K=:=plan;K=:=match;K=:=prepare;K=:=play->
    {reply,ok,control(pause,clear_queue(cancel_job(S)))};
handle_call(toggle,_,S)->{reply,ok,control(toggle,cancel_job(S))};
handle_call(_,_,S)->{reply,{error,bad_request},S}.
handle_cast(_,S)->{noreply,S}.

handle_info({dj_result,Ref,Result},S=#{job:=#{ref:=Ref,kind:=K}})->
    {noreply,accept(K,Result,finish_job(S))};
handle_info({voice_phase,Ref,Phase},S=#{job:=#{ref:=Ref,kind:=voice}})->
    Message=case Phase of transcribing-><<"Understanding your request…">>;_-><<"Listening…">> end,
    {noreply,set_phase(case Phase of transcribing->transcribing;_->listening end,Message,S)};
handle_info({match_phase,Ref,Phase},S=#{job:=#{ref:=Ref,kind:=match}})->
    Message=case Phase of
        scanning-><<"Checking your music library…">>;
        _-><<"Choosing the next track…">>
    end,
    {noreply,set_phase(thinking,Message,S#{match_stage=>Phase})};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref,kind:=match},match_stage:=scanning})->
    {noreply,failed(music_scan_timeout,cancel_job(S))};
handle_info({job_timeout,Ref},S=#{job:=#{ref:=Ref}})->
    {noreply,failed(timeout,cancel_job(S))};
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
    S=clear_queue(S0),
    O=maps:get(opts,S),Current=maps:get(current,S),
    BPM=case Current of #{bpm:=N} when is_number(N)->N;_->undefined end,
    PlanOpts=O#{context=>maps:get(context,S),current_bpm=>BPM},
    M=module(intent_module,erm_dj_intent,S),
    launch(plan,fun(_,_) ->M:plan(T,PlanOpts) end,
        set_phase(thinking,<<"Finding your sound…">>,S#{last_request=>T,last_error=>undefined}),
        bounded(plan_timeout_ms,O,20000,1000,60000)).
choose(S0)->
    S=clear_queue(S0),
    M=module(match_module,erm_dj_match,S),C=maps:get(context,S),Recent=maps:get(recent,S),
    launch(match,fun(Ref,Parent) ->
        _=code:ensure_loaded(M),
        case erlang:function_exported(M,recommend,4) of
            true->M:recommend(C,Recent,8,fun(P)->Parent!{match_phase,Ref,P} end);
            false->M:recommend(C,Recent,8)
        end
    end,
        set_phase(thinking,<<"Checking your music library…">>,S#{enabled=>true,last_error=>undefined,
            match_stage=>scanning,manual_pause=>false,eof_pending=>false}),
        bounded(match_timeout_ms,maps:get(opts,S),120000,1000,300000)).
accept(plan,{ok,#{action:=select,context:=C}},S) when is_map(C)->choose(S#{context=>C});
accept(plan,{ok,#{action:=volume}=A},S)->
    N=maps:get(value,A,maps:get(level,A,undefined)),
    case is_integer(N) andalso N>=0 andalso N=<100 of
        true->control({volume,N},S);false->failed(invalid_volume,S)
    end;
accept(plan,{ok,#{action:=next}},S)->advance(S);
accept(plan,{ok,#{action:=A}},S) when A=:=play;A=:=pause;A=:=stop->control(A,S);
accept(plan,{error,R},S)->failed(R,S);
accept(plan,_,S)->failed(invalid_dj_intent,S);
accept(voice,{ok,T},S)->case text(T) of {ok,Text}->plan(Text,S);_->failed(no_speech,S) end;
accept(voice,{error,cancelled},S)->idle_after_cancel(S);
accept(voice,{error,R},S)->failed(R,S);
accept(voice,_,S)->failed(voice_failed,S);
accept(match,{ok,[T|Rest]=Rows},S) when is_map(T)->
    %% Local-only sessions keep ranking anew on every advance. A remote
    %% result builds a small explicit queue so its next download can overlap
    %% playback, while subsequent requests can still replace the entire mix.
    Queue=case lists:any(fun remote/1,Rows) of
        true->lists:sublist(Rest,bounded(queue_depth,maps:get(opts,S),3,1,8)-1);
        false->[]
    end,
    prepare_next(T,S#{queue=>Queue});
accept(match,{ok,[]},S)->failed(no_matching_music,S);
accept(match,{error,R},S)->failed(R,S);
accept(match,_,S)->failed(invalid_recommendation,S);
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

advance(S=#{queue:=[Next|Rest]}) ->
    prepare_next(Next,S#{queue=>Rest,enabled=>true,manual_pause=>false,eof_pending=>false});
advance(S) -> choose(S).

prepare_next(T,S0) ->
    S=stop_prefetch(S0#{preparing=>T}),
    sync_protection(S),
    Player=module(player_module,erm_mpv_proc,S),
    Matcher=module(match_module,erm_dj_match,S),
    {Message,Timeout}=case remote(T) of
        true->{<<"Fetching the recommended track…">>,240000};
        false->{<<"Preparing playback…">>,12000}
    end,
    launch(prepare,fun(_,_) ->
        case prepare_track(T,Matcher) of
            {ok,Prepared}->{Player:ensure_started(),Prepared};
            {error,Reason}->{fetch_error,Reason}
        end
    end,set_phase(thinking,Message,S),Timeout).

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

clear_queue(S) ->
    Clean=stop_prefetch(S#{queue=>[],preparing=>undefined}),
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
    end,S#{entry=>undefined},15000).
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
        {Id,false,_,<<"eof">>,_}->clear_queue(S1#{entry=>undefined,leased=>undefined});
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
        {_,#{kind:=K}} when B=:=true,(K=:=plan orelse K=:=match orelse K=:=prepare)->
            set_phase(paused,<<"Paused.">>,clear_queue(cancel_job(S1)));
        _->S1
    end;
event(_,S)->S.

%% --keep-open=yes pauses at the last sample instead of emitting end-file.
%% Confirm both the entry identity and eof-reached through the MPV owner before
%% advancing; an arbitrary idle/paused status is never an autoplay signal.
maybe_eof(S=#{enabled:=true,manual_pause:=false,eof_pending:=true,job:=undefined,entry:=Id})
  when Id=/=undefined->
    P=module(player_module,erm_mpv_proc,S),
    launch(eof_probe,fun(_,_) ->
        case P:command(get_property,[<<"playlist">>],3000) of
            {ok,Rows} when is_list(Rows)->
                case [maps:get(<<"id">>,E,undefined)||E<-Rows,is_map(E),maps:get(<<"current">>,E,false)=:=true] of
                    [Id]->case P:command(get_property,[<<"eof-reached">>],3000) of
                        {ok,true}->{ok,eof};{ok,false}->{ok,waiting};_->{error,player_unavailable}
                    end;
                    _->{ok,changed}
                end;
            _->{error,player_unavailable}
        end
    end,S,10000);
maybe_eof(S)->S.


launch(Kind,Fun,S,Timeout)->
    Parent=self(),Ref=make_ref(),
    {Pid,Mon}=spawn_opt(fun()->
        R=try Fun(Ref,Parent) catch C:E->{error,{Kind,C,E}} end,
        Parent!{dj_result,Ref,R}
    end,[link,monitor]),
    Timer=erlang:send_after(Timeout,self(),{job_timeout,Ref}),
    S#{job=>#{kind=>Kind,ref=>Ref,pid=>Pid,mon=>Mon,timer=>Timer}}.
finish_job(S=#{job:=undefined})->S;
finish_job(S=#{job:=J})->
    erlang:cancel_timer(maps:get(timer,J)),erlang:demonitor(maps:get(mon,J),[flush]),S#{job=>undefined}.
cancel_job(S=#{job:=undefined})->S;
cancel_job(S=#{job:=#{pid:=Pid,kind:=voice}})->
    Pid!cancel,erlang:send_after(750,self(),{kill_worker,Pid}),finish_job(S);
cancel_job(S=#{job:=#{pid:=Pid}})->exit(Pid,kill),finish_job(S).
set_phase(P,M,S)->S#{phase=>P,message=>M}.
failed(R,S)->set_phase(error,error_message(R),(clear_queue(cancel_job(S)))#{enabled=>false,last_error=>R}).
error_message({Kind,D}) when (Kind=:=empty_library orelse Kind=:=no_matching_tracks),is_map(D)->
    library_message(Kind,D);
error_message(empty_library)-><<"No audio files were found. Check your configured music folders.">>;
error_message(no_matching_tracks)-><<"No indexed tracks match that artist, genre or tempo.">>;
error_message(scan_cancelled)-><<"Your music library changed during scanning. Try the request again.">>;
error_message(needs_tempo_reference)-><<"Choose a tempo first, such as 110 BPM, then ask for faster or slower.">>;
error_message(configure_local_whisper_cli_and_model)-><<"Voice needs a local Whisper executable and model. You can type a request meanwhile.">>;
error_message(configure_arecord)-><<"The microphone recorder is unavailable. Configure arecord or type a request.">>;
error_message(invalid_voice_configuration)-><<"Check your local Whisper and microphone configuration, or type a request.">>;
error_message(no_speech_audio)-><<"No speech was captured. Try again closer to the microphone, or type a request.">>;
error_message(empty_transcript)-><<"I did not hear a request. Try again or type it below.">>;
error_message(whisper_unavailable)-><<"Voice needs a local Whisper executable and model. You can type a request meanwhile.">>;
error_message({voice_configuration,_})-><<"Check your local Whisper model and microphone settings, or type a request.">>;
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
error_message(catalog_indexing)-><<"The Ektoplazm catalog is still indexing its first playable releases.">>;
error_message({catalog_index,_})-><<"The Ektoplazm index is unavailable. Check catalog status for the source error.">>;
error_message({catalog_fetch,_})-><<"The catalog audio could not be prepared. Check DJ catalog status for the download or quota error.">>;
error_message(player_disconnected)-><<"Player disconnected. Press play to reconnect.">>;
error_message(playback_changed)-><<"Playback changed outside the DJ. Auto DJ is off.">>;
error_message({player_events,_})-><<"Could not connect to the player. Please try again.">>;
error_message(_)-><<"Could not complete that request. Try again or type a request.">>.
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
    #{phase=>P,state=>P,message=>maps:get(message,S),enabled=>maps:get(enabled,S),
      active=>maps:get(enabled,S),busy=>maps:get(job,S)=/=undefined,
      current=>maps:get(current,S),context=>maps:get(context,S),
      queue=>[maps:with([id,title,artist,tags,score,source],T) || T<-maps:get(queue,S)],
      last_request=>maps:get(last_request,S),last_error=>maps:get(last_error,S),
      voice_backend=>whisper,matcher=>erm_dj_engine}.
module(Key,Default,S)->maps:get(Key,maps:get(opts,S),Default).
voice_timeout(O)->bounded(voice_timeout_ms,O,45000,5000,180000).
bounded(K,O,D,Lo,Hi)->case maps:get(K,O,D) of N when is_integer(N),N>=Lo,N=<Hi->N;_->D end.
text(T) when is_binary(T);is_list(T)->
    try unicode:characters_to_binary(T) of
        B when is_binary(B),byte_size(B)=<2000->case string:trim(B) of <<>>->{error,empty_request};V->{ok,V} end;
        _->{error,request_too_long}
    catch _:_->{error,invalid_request} end;
text(_)->{error,invalid_request}.
