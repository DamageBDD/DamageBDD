-module(erm_window_event_handler).
-behaviour(gen_server).

%% Compatibility API. Event callbacks still receive a list of event tokens.
-export([start_link/0, stop/0, subscribe/1, unsubscribe/0]).
-export([init/1, handle_info/2, handle_cast/2, handle_call/3, terminate/2, code_change/3]).

-record(state, {
    source = undefined,
    source_monitor = undefined,
    retry_timer = undefined,
    subscribers = #{}
}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
stop() -> gen_server:cast(?MODULE, stop).
subscribe(Fun) when is_function(Fun, 1) ->
    gen_server:call(?MODULE, {subscribe, self(), Fun}).
unsubscribe() -> gen_server:call(?MODULE, {unsubscribe, self()}).

init([]) ->
    %% All listeners share the single supervised/standalone hlwm_events owner.
    %% Opening another raw --idle port here used to leak on handler failure.
    {ok, connect(#state{})}.

handle_info({hlwm_event, Source, Event},
            S = #state{source = Source, subscribers = Subs}) when is_pid(Source) ->
    Tokens = string:tokens(maps:get(raw, Event, ""), " \t"),
    maps:foreach(fun(_Pid, {_Ref, Fun}) ->
        try Fun(Tokens) catch _:_ -> ok end
    end, Subs),
    {noreply, S};
handle_info({'DOWN', Ref, process, Source, _},
            S = #state{source = Source, source_monitor = Ref}) ->
    {noreply, schedule_connect(S#state{source = undefined, source_monitor = undefined})};
handle_info({'DOWN', Ref, process, Pid, _}, S = #state{subscribers = Subs}) ->
    case maps:get(Pid, Subs, undefined) of
        {Ref, _Fun} -> {noreply, S#state{subscribers = maps:remove(Pid, Subs)}};
        _ -> {noreply, S}
    end;
handle_info({timeout, Ref, connect}, S = #state{retry_timer = Ref}) ->
    {noreply, connect(S#state{retry_timer = undefined})};
handle_info(_, S) -> {noreply, S}.

handle_call({subscribe, Pid, Fun}, {Pid, _}, S) when is_function(Fun, 1) ->
    S1 = remove_subscriber(Pid, S),
    Ref = erlang:monitor(process, Pid),
    {reply, ok, S1#state{subscribers = (S1#state.subscribers)#{Pid => {Ref, Fun}}}};
handle_call({unsubscribe, Pid}, {Pid, _}, S) ->
    {reply, ok, remove_subscriber(Pid, S)};
handle_call(_, _From, S) -> {reply, ok, S}.

handle_cast(stop, S) -> {stop, normal, S};
handle_cast(_, S) -> {noreply, S}.

terminate(_Reason, S) ->
    cancel_timer(S#state.retry_timer),
    case S#state.source of
        Pid when is_pid(Pid) ->
            try hlwm_events:unsubscribe(Pid) catch _:_ -> ok end;
        _ -> ok
    end,
    ok.

code_change(_OldVsn, S, _Extra) -> {ok, S}.

connect(S) ->
    try hlwm_events:get_or_start(#{}) of
        Pid when is_pid(Pid) ->
            Ref = erlang:monitor(process, Pid),
            try hlwm_events:subscribe(Pid) of
                ok -> S#state{source = Pid, source_monitor = Ref}
            catch _:_ ->
                erlang:demonitor(Ref, [flush]),
                schedule_connect(S)
            end;
        _ -> schedule_connect(S)
    catch _:_ -> schedule_connect(S)
    end.

schedule_connect(S) ->
    cancel_timer(S#state.retry_timer),
    S#state{retry_timer = erlang:start_timer(1000, self(), connect)}.

cancel_timer(undefined) -> ok;
cancel_timer(Ref) -> erlang:cancel_timer(Ref), ok.

remove_subscriber(Pid, S = #state{subscribers = Subs}) ->
    case maps:take(Pid, Subs) of
        {{Ref, _Fun}, Rest} ->
            erlang:demonitor(Ref, [flush]),
            S#state{subscribers = Rest};
        error -> S
    end.
