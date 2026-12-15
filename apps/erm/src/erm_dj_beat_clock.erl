%% Schedule decoded audio transients against MPV's media clock. Each analysis
%% covers a small seekable window; neither decoding nor timing runs on the UI.
-module(erm_dj_beat_clock).
-export([start_link/1, sync/5, stop/1]).
-ifdef(TEST).
-export([start_link/2]).
-endif.

-define(COAST_MS, 1800).
-define(STALL_MS, 160).
-define(LATE_MS, 55).

-record(clock, {owner, monitor, analyze, window_ms, media = undefined,
                position = 0, speed = 1, sampled, moved, last_beat = -1,
                windows = #{}, job = undefined}).

start_link(Owner) -> start_link(Owner, fun erm_dj_beats:analyze/2).
start_link(Owner, Analyze) ->
    {ok, spawn_link(fun() ->
        loop(#clock{owner = Owner, monitor = monitor(process,Owner), analyze = Analyze,
                    window_ms = erm_dj_beats:window_ms()})
    end)}.

sync(Clock, Media, PositionMs, Speed, SampledMs)
  when is_pid(Clock), is_number(PositionMs), PositionMs >= 0,
       is_number(Speed), Speed > 0, is_integer(SampledMs) ->
    Clock ! {sync, Media, round(PositionMs), Speed, SampledMs}, ok.

stop(Clock) -> Clock ! stop, ok.

loop(S0) ->
    {S, Timeout} = schedule(S0, erlang:monotonic_time(millisecond)),
    receive
        {sync, Media, Pos, Speed, Stamp} ->
            loop(anchor(Media, Pos, Speed, Stamp, S));
        {analyzed, Ref, Result} when element(1,S#clock.job) =:= Ref ->
            {_, _, Start} = S#clock.job,
            Windows = maps:put(Start, beats(Start,Result), S#clock.windows),
            loop(S#clock{windows = Windows, job = undefined});
        stop -> cancel(S#clock.job);
        {'DOWN', Mon, process, _, _} when Mon =:= S#clock.monitor -> cancel(S#clock.job);
        _ -> loop(S)
    after Timeout -> loop(S)
    end.

%% Discard obsolete MPV reports. Preserve the emission cursor across ordinary
%% clock corrections so a late sample cannot flash the same onset twice.
anchor(_, _, _, Stamp, S = #clock{sampled = Old}) when is_integer(Old), Stamp < Old -> S;
anchor(Media, Pos, Speed, Stamp, S = #clock{media = Previous}) when Media =/= Previous ->
    cancel(S#clock.job),
    S#clock{media = Media, position = Pos, speed = Speed, sampled = Stamp,
            moved = Stamp, last_beat = Pos-1, windows = #{}, job = undefined};
anchor(_, Pos, Speed, Stamp, S) ->
    Moved = case Pos =:= S#clock.position of true -> S#clock.moved; false -> Stamp end,
    Last = case abs(Pos - projected(S,Stamp)) > 120 of
        true -> Pos-1;
        false -> S#clock.last_beat
    end,
    S#clock{position = Pos, speed = Speed, sampled = Stamp, moved = Moved, last_beat = Last}.

projected(S, Now) -> S#clock.position + round((Now-S#clock.sampled)*S#clock.speed).

schedule(S = #clock{media = undefined}, _) -> {S,infinity};
schedule(S = #clock{sampled = Stamp, moved = Moved}, Now)
  when Now - Stamp >= ?COAST_MS; Stamp - Moved >= ?STALL_MS -> {S,infinity};
schedule(S0, Now) ->
    Pos = max(0, projected(S0,Now)),
    Width = S0#clock.window_ms,
    Start = Pos div Width * Width,
    Next = Start + Width,
    S = load_window(Start, Next, Pos, S0),
    {_, Events} = maps:get(Start,S#clock.windows,{Start,[]}),
    Floor = max(S#clock.last_beat+1, Pos-round(?LATE_MS*S#clock.speed)),
    Remaining = lists:dropwhile(fun({At,_}) -> At < Floor end, Events),
    {Due, Future} = lists:splitwith(fun({At,_}) -> At =< Pos end, Remaining),
    Last = case Due of
        [] -> S#clock.last_beat;
        _ ->
            %% If the process woke up late, emit at most the newest live beat.
            {At,Strength} = lists:last(Due),
            S#clock.owner ! {dj_beat,self(),S#clock.media,At,Strength/255},
            At
    end,
    WakeAt = case Future of [{Beat,_}|_] -> Beat; [] -> Next end,
    Delay = max(1,ceil((WakeAt-Pos)/S#clock.speed)),
    Timeout = case Now+Delay < S#clock.sampled+?COAST_MS of
        true -> Delay;
        false -> infinity
    end,
    {S#clock{last_beat = Last},Timeout}.

load_window(Start, Next, Pos, S) ->
    Windows = maps:with([Start,Next],S#clock.windows),
    Wanted = case maps:find(Start,Windows) of
        error -> Start;
        {ok,{End,_}} when End >= Next, Next-Pos =< 5000*S#clock.speed,
                           not is_map_key(Next,Windows) -> Next;
        _ -> none
    end,
    case S#clock.job of
        {_,_,Wanted} -> S#clock{windows = Windows};
        {_,_,Next} when is_map_key(Start,Windows) -> S#clock{windows = Windows};
        Existing ->
            cancel(Existing),
            Job = start_analysis(Wanted,S),
            S#clock{windows = Windows, job = Job}
    end.

start_analysis(none, _) -> undefined;
start_analysis(Start, #clock{analyze = Analyze, media = Media}) ->
    Clock = self(), Ref = make_ref(),
    Pid = spawn_link(fun() ->
        Result = try Analyze(Media,Start) catch Class:Reason -> {error,{Class,Reason}} end,
        Clock ! {analyzed,Ref,Result}
    end),
    {Ref,Pid,Start}.

cancel(undefined) -> ok;
cancel({_,Pid,_}) -> unlink(Pid), exit(Pid,kill), ok.

%% Each analysis frame stores bass energy, treble energy and onset strength.
%% Only onsets cause GUI messages. A failed window is remembered until a seek
%% or track change removes it, avoiding a decode retry on every MPV poll.
beats(Start,{ok,#{start_ms := Start, step_ms := Step, end_ms := End, frames := Frames}}) ->
    {End, onsets(Frames,Start,Step,[])};
beats(Start,_) -> {Start,[]}.

onsets(<<_,_,0,Rest/binary>>, At, Step, Acc) -> onsets(Rest,At+Step,Step,Acc);
onsets(<<_,_,Level,Rest/binary>>, At, Step, Acc) -> onsets(Rest,At+Step,Step,[{At,Level}|Acc]);
onsets(<<>>, _, _, Acc) -> lists:reverse(Acc).
