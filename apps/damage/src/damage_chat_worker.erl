-module(damage_chat_worker).
-behaviour(gen_server).
-export([start_link/0, wake/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3,
         format_status/1]).
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
wake() -> gen_server:cast(?MODULE, wake).
init([]) ->
    ok = damage_chat_gateway:recover_running(),
    self() ! tick,
    {ok, idle}.
handle_call(_, _, S) -> {reply, {error, bad_request}, S}.
handle_cast(wake, idle) -> self() ! tick, {noreply, idle};
handle_cast(_, S) -> {noreply, S}.
handle_info(tick, idle) ->
    flush_ticks(),
    case damage_chat_gateway:claim() of
        {ok, none} -> erlang:send_after(1000, self(), tick), {noreply, idle};
        {ok, R} ->
            Parent = self(),
            {Pid, Ref} = spawn_monitor(fun() ->
                %% A parent crash must not leave an orphaned inference process.
                link(Parent),
                Result = try {ok, damage_chat_gateway:execute(R)}
                    catch throw:{bridge_error, C} -> {error, C}; _:_ -> {error, ecai_unavailable} end,
                Parent ! {result, self(), Result}
            end),
            Timer = erlang:send_after(damage_jabber:get(chat_timeout_ms, 30000), self(), {timeout, Pid}),
            {noreply, #{pid => Pid, ref => Ref, timer => Timer, request => R}};
        _ -> erlang:send_after(1000, self(), tick), {noreply, idle}
    end;
handle_info(tick, S) -> {noreply, S};
handle_info({result, Pid, Result}, #{pid := Pid} = S) ->
    erlang:cancel_timer(maps:get(timer, S)),
    erlang:demonitor(maps:get(ref, S), [flush]),
    unlink(Pid),
    _ = damage_chat_gateway:finish(maps:get(request, S), Result),
    self() ! tick, {noreply, idle};
handle_info({timeout, Pid}, #{pid := Pid} = S) ->
    unlink(Pid), exit(Pid, kill),
    erlang:demonitor(maps:get(ref, S), [flush]),
    _ = damage_chat_gateway:finish(maps:get(request, S), {error, backend_timeout}),
    self() ! tick, {noreply, idle};
handle_info({'DOWN', Ref, process, _, _}, #{ref := Ref} = S) ->
    erlang:cancel_timer(maps:get(timer, S)),
    _ = damage_chat_gateway:finish(maps:get(request, S), {error, backend_timeout}),
    self() ! tick, {noreply, idle};
handle_info(_, S) -> {noreply, S}.
flush_ticks() -> receive tick -> flush_ticks() after 0 -> ok end.
terminate(_, idle) -> ok;
terminate(_, #{pid := Pid}) -> unlink(Pid), exit(Pid, kill), ok.
code_change(_, S, _) -> {ok, S}.
format_status(Status) -> maps:without([message, log, reason], Status#{state => redacted}).
