%%% Bounded tmux control-mode transport. A controller owns only its client,
%%% never the tmux server or the sessions to which it attaches.
-module(tmux_control).
-behaviour(gen_server).
-export([start/1, start_link/1, stop/1, await_ready/2, quote/1]).
-export([cmd/2, cmd/3, list_sessions/1, new_session/3, new_window/3, kill_session/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-define(MAX_QUEUE, 64).
-define(MAX_OUTPUT, 1048576).
-define(MAX_STARTUP_OUTPUT, 65536).
-define(FAILED_START_RETENTION_MS, 1000).
-define(MAX_LINE, 1048576).
-define(MAX_COMMAND, 65536).
-define(MAX_TIMEOUT, 60000).
-record(st, {port, buffer = <<>>, ready = false, startup = undefined,
             startup_out = [], startup_bytes = 0, startup_truncated = false, startup_timer,
             startup_failure = undefined, failure_timer = undefined,
             waiters = #{}, queue = queue:new(), active = undefined,
             owner_monitor = undefined}).

start(Opts0) ->
    Opts = opts(Opts0),
    gen_server:start(?MODULE, Opts#{owner => maps:get(owner, Opts, self())}, []).
start_link(Opts) -> gen_server:start_link(?MODULE, Opts, []).
stop(Pid) ->
    try gen_server:call(Pid, stop, 5000)
    catch exit:{noproc, _} -> ok; exit:{normal, _} -> ok end.
await_ready(Pid, Timeout) ->
    T = deadline(Timeout),
    gen_server:call(Pid, {await_ready, T}, T + 1000).
cmd(Pid, Line) -> cmd(Pid, Line, 5000).
cmd(Pid, Line, Timeout) ->
    T = deadline(Timeout),
    gen_server:call(Pid, {cmd, Line, T}, T + 1000).
list_sessions(Pid) -> cmd(Pid, "list-sessions").
new_session(Pid, Name, Dir) ->
    cmd(Pid, ["new-session -d -s ", quote(Name), " -c ", quote(Dir)]).
new_window(Pid, Session, Name) ->
    cmd(Pid, ["new-window -t ", quote(["=", text(Session), ":"]), " -n ", quote(Name)]).
kill_session(Pid, Name) ->
    cmd(Pid, ["kill-session -t ", quote(["=", text(Name)])]).

%% Quoting is for tmux's command parser, not a shell. Single-quoted segments
%% preserve literal $, #, spaces, semicolons and backslashes.
quote(Value) ->
    S = text(Value),
    true = safe_text(S),
    Bytes = binary_to_list(unicode:characters_to_binary(S)),
    "'" ++ lists:flatten(string:replace(Bytes, "'", "'\"'\"'", all)) ++ "'".

deadline(infinity) -> ?MAX_TIMEOUT;
deadline(T) when is_integer(T), T >= 1 -> min(T, ?MAX_TIMEOUT);
deadline(_) -> error(badarg).

init(Opts0) ->
    process_flag(trap_exit, true),
    try
        Opts = opts(Opts0),
        Tmux = text(maps:get(tmux_path, Opts, "/usr/bin/tmux")),
        true = safe_text(Tmux),
        Env = environment(maps:get(environment, Opts, [])),
        Args = startup_args(Opts, Env),
        OwnerRef = case maps:get(owner, Opts, undefined) of
            undefined -> undefined;
            Owner when is_pid(Owner) -> erlang:monitor(process, Owner)
        end,
        Port = open_port({spawn_executable, Tmux},
                         [{args, Args}, {env, [{"TMUX", false}, {"TMUX_PANE", false} | Env]},
                          exit_status, use_stdio, stderr_to_stdout, binary, stream]),
        T = deadline(maps:get(startup_timeout_ms, Opts, 5000)),
        Timer = erlang:send_after(T, self(), startup_timeout),
        {ok, #st{port = Port, startup_timer = Timer, owner_monitor = OwnerRef}}
    catch
        error:Reason -> {stop, {tmux_start_failed, Reason}}
    end.

handle_call(stop, _From, St) ->
    {stop, normal, ok, fail_pending(stopped, St)};
handle_call({await_ready, _T}, _From, #st{startup_failure = Failure} = St)
  when Failure =/= undefined ->
    {stop, normal, {error, Failure}, St};
handle_call({await_ready, _T}, _From, #st{ready = true} = St) -> {reply, ok, St};
handle_call({await_ready, T}, From, #st{waiters = Waiters} = St) ->
    case map_size(Waiters) < ?MAX_QUEUE of
        true ->
            Ref = make_ref(), Timer = erlang:send_after(T, self(), {ready_timeout, Ref}),
            {noreply, St#st{waiters = Waiters#{Ref => {From, Timer}}}};
        false -> {reply, {error, queue_full}, St}
    end;
handle_call({cmd, _Line0, _T}, _From, #st{startup_failure = Failure} = St)
  when Failure =/= undefined ->
    {stop, normal, command_error(Failure, []), St};
handle_call({cmd, Line0, T}, From, St) ->
    case command_line(Line0) of
        {ok, Line} ->
            case queue:len(St#st.queue) + active_count(St) < ?MAX_QUEUE of
                true ->
                    Ref = make_ref(), Timer = erlang:send_after(T, self(), {command_timeout, Ref}),
                    Request = #{ref => Ref, from => From, timer => Timer, line => Line,
                                guard => undefined, out => [], bytes => 0},
                    St1 = St#st{queue = queue:in(Request, St#st.queue)},
                    dispatch_next(St1);
                false -> {reply, command_error(queue_full, []), St}
            end;
        error -> {reply, command_error(invalid_command, []), St}
    end;
handle_call(_, _From, St) -> {reply, {error, unknown_request}, St}.
handle_cast(stop, St) -> {stop, normal, fail_pending(stopped, St)};
handle_cast(_, St) -> {noreply, St}.

handle_info({'DOWN', Ref, process, _Owner, _Reason}, #st{owner_monitor = Ref} = St)
  when is_reference(Ref) ->
    {stop, normal, fail_pending(owner_down, St)};
handle_info(startup_failure_expired, #st{startup_failure = Failure} = St)
  when Failure =/= undefined ->
    {stop, normal, St};
handle_info(_Message, #st{startup_failure = Failure} = St)
  when Failure =/= undefined ->
    %% Port-close/exit and an already queued startup timer cannot replace or
    %% extend the retained failure while its first caller is on the way.
    {noreply, St};
handle_info({Port, {data, Data}}, #st{port = Port} = St) when is_binary(Data) ->
    consume(<<(St#st.buffer)/binary, Data/binary>>, St#st{buffer = <<>>});
handle_info({Port, {exit_status, Status}}, #st{port = Port} = St) ->
    transport_failed({tmux_exit, Status}, St);
handle_info({Port, closed}, #st{port = Port} = St) ->
    transport_failed(tmux_closed, St);
handle_info({'EXIT', Port, Reason}, #st{port = Port} = St) ->
    transport_failed({tmux_port_exit, Reason}, St);
handle_info(startup_timeout, #st{ready = false} = St) ->
    transport_failed(startup_timeout, St);
handle_info(startup_timeout, St) -> {noreply, St};
handle_info({ready_timeout, Ref}, #st{waiters = W} = St) ->
    case maps:take(Ref, W) of
        {{From, _}, Rest} ->
            gen_server:reply(From, {error, startup_reason(startup_timeout, St)}),
            {noreply, St#st{waiters = Rest}};
        error -> {noreply, St}
    end;
handle_info({command_timeout, Ref}, #st{active = #{ref := Ref}} = St) ->
    %% A response may still arrive. Closing this client is the only reliable
    %% way to prevent a late frame being assigned to a subsequent command.
    {stop, normal, fail_pending(timeout, St)};
handle_info({command_timeout, Ref}, #st{queue = Q} = St) ->
    {Expired, Keep} = lists:partition(fun(R) -> maps:get(ref, R) =:= Ref end, queue:to_list(Q)),
    [reply_request(R, command_error(timeout, [])) || R <- Expired],
    {noreply, St#st{queue = queue:from_list(Keep)}};
handle_info(_, St) -> {noreply, St}.

terminate(_, St) ->
    _ = fail_pending(stopped, St),
    cancel(St#st.startup_timer),
    cancel(St#st.failure_timer),
    case St#st.owner_monitor of
        undefined -> ok;
        Ref -> erlang:demonitor(Ref, [flush])
    end,
    try port_close(St#st.port) catch error:badarg -> ok end,
    ok.
code_change(_, St, _) -> {ok, St}.

startup_args(Opts, Env) ->
    Base = ["-C"] ++ option_args("-f", maps:get(config_file, Opts, undefined)) ++
                      option_args("-S", maps:get(socket_path, Opts, undefined)),
    case maps:get(bootstrap_session, Opts, undefined) of
        undefined ->
            Target = maps:get(session, Opts, maps:get(attach_session, Opts, undefined)),
            Base ++ ["-N", "attach-session", "-E"] ++ option_args("-t", Target);
        Session ->
            Name = checked_text(Session),
            First = checked_text(maps:get(bootstrap_window, Opts, "0")),
            Dir = checked_text(maps:get(bootstrap_directory, Opts, os:getenv("HOME", "/"))),
            Cmd = maps:get(bootstrap_command, Opts, undefined),
            NoStart = case maps:get(no_start_server, Opts, false) of true -> ["-N"]; false -> [] end,
            Base ++ NoStart ++ ["new-session", "-A", "-E", "-s", Name, "-n", First, "-c", Dir] ++
                %% tmux -e KEY (without =) is ignored; KEY= must shadow a
                %% stale server-global value before the very first pane exists.
                %% The facade subsequently unsets false values in both scopes.
                lists:append([["-e", K ++ "=" ++ env_value(V)] || {K, V} <- Env]) ++
                case Cmd of undefined -> []; _ -> [checked_text(Cmd)] end
    end.
env_value(false) -> "";
env_value(V) -> V.
option_args(_, undefined) -> [];
option_args(Flag, V) -> [Flag, checked_text(V)].
checked_text(V) -> S = text(V), true = safe_text(S), S.
environment(M) when is_map(M) -> environment(maps:to_list(M));
environment(L) when is_list(L) ->
    Allowed = ["DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
               "SSH_AUTH_SOCK", "SSH_AGENT_PID", "LANG", "LC_ALL"],
    lists:map(fun({K0, V0}) ->
        K = checked_text(K0), true = lists:member(K, Allowed),
        V = case V0 of false -> false; _ -> checked_text(V0) end,
        {K, V}
    end, L).
opts(M) when is_map(M) -> M;
opts(L) when is_list(L) -> maps:from_list(L).
text(A) when is_atom(A) -> atom_to_list(A);
text(B) when is_binary(B) -> unicode:characters_to_list(B);
text(L) when is_list(L) -> unicode:characters_to_list(L).
safe_text(S) when is_list(S) ->
    lists:all(fun(C) -> is_integer(C) andalso C =/= 0 andalso C =/= 10 andalso C =/= 13 end, S);
safe_text(_) -> false.
command_line(Io) ->
    try iolist_to_binary(Io) of
        B when byte_size(B) > 0, byte_size(B) =< ?MAX_COMMAND ->
            %% Accept the API's historical one trailing newline; embedded
            %% delimiters are rejected instead of creating extra commands.
            Body = case binary:last(B) of
                10 -> binary:part(B, 0, byte_size(B) - 1);
                _ -> B
            end,
            case byte_size(Body) > 0 andalso binary:match(Body, [<<0>>, <<10>>, <<13>>]) =:= nomatch of
                true -> {ok, <<Body/binary, 10>>};
                false -> error
            end;
        _ -> error
    catch _:_ -> error end.

active_count(#st{active = undefined}) -> 0;
active_count(_) -> 1.
dispatch_next(#st{ready = true, active = undefined, queue = Q, port = Port} = St) ->
    case queue:out(Q) of
        {{value, Request}, Rest} ->
            try port_command(Port, maps:get(line, Request)) of
                true -> {noreply, St#st{queue = Rest, active = Request}};
                false -> {stop, normal, fail_pending(tmux_unavailable, St)}
            catch error:badarg -> {stop, normal, fail_pending(tmux_unavailable, St)} end;
        {empty, _} -> {noreply, St}
    end;
dispatch_next(St) -> {noreply, St}.

consume(_Data, #st{startup_failure = Failure} = St) when Failure =/= undefined ->
    {noreply, St};
consume(Data, St) ->
    case binary:match(Data, <<10>>) of
        nomatch when St#st.ready =:= false,
                     byte_size(Data) > ?MAX_STARTUP_OUTPUT - St#st.startup_bytes ->
            Keep = max(0, ?MAX_STARTUP_OUTPUT - St#st.startup_bytes),
            Limited = St#st{buffer = binary:part(Data, 0, Keep), startup_truncated = true},
            transport_failed(output_too_large, Limited);
        nomatch when byte_size(Data) =< ?MAX_LINE -> {noreply, St#st{buffer = Data}};
        nomatch -> transport_failed(output_too_large, St);
        {Pos, 1} when Pos =< ?MAX_LINE ->
            <<Line:Pos/binary, 10, Rest/binary>> = Data,
            case process_line(strip_cr(Line), St) of
                {noreply, St1} -> consume(Rest, St1);
                Stop -> Stop
            end;
        _ -> transport_failed(output_too_large, St)
    end.
strip_cr(<<>>) -> <<>>;
strip_cr(B) ->
    case binary:last(B) of 13 -> binary:part(B, 0, byte_size(B) - 1); _ -> B end.

process_line(Line, St) ->
    case guard_line(Line) of
        {begin_guard, G} -> begin_guard(G, St);
        {end_guard, G} -> end_guard(G, ok, St);
        {error_guard, G} -> end_guard(G, tmux_error, St);
        ordinary -> add_output(Line, St)
    end.
guard_line(Line) ->
    case binary:split(Line, <<" ">>, [global]) of
        [<<"%begin">>, T, N, F] -> parse_guard(begin_guard, T, N, F);
        [<<"%end">>, T, N, F] -> parse_guard(end_guard, T, N, F);
        [<<"%error">>, T, N, F] -> parse_guard(error_guard, T, N, F);
        _ -> ordinary
    end.
parse_guard(Type, T, N, F) ->
    try {binary_to_integer(T), binary_to_integer(N), binary_to_integer(F)} of
        G -> {Type, G}
    catch error:badarg -> ordinary end.
begin_guard(G, #st{ready = false, startup = undefined} = St) ->
    {noreply, St#st{startup = G}};
begin_guard(_G, #st{ready = false} = St) -> {noreply, St};
begin_guard({_T, _N, Flags} = G, #st{active = #{guard := undefined} = R} = St)
  when Flags band 1 =:= 1 ->
    {noreply, St#st{active = R#{guard := G}}};
begin_guard(_, St) -> {noreply, St}.
end_guard(G, Status, #st{ready = false, startup = G} = St) ->
    case Status of
        ok ->
            cancel(St#st.startup_timer),
            maps:foreach(fun(_, {From, Timer}) -> cancel(Timer), gen_server:reply(From, ok) end,
                         St#st.waiters),
            dispatch_next(St#st{ready = true, startup = undefined, startup_out = [],
                                startup_bytes = 0, startup_truncated = false, waiters = #{}});
        _ ->
            Reason = {startup_failed, lists:reverse(St#st.startup_out)},
            transport_failed(Reason, St)
    end;
end_guard(G, Status, #st{ready = true, active = #{guard := G} = Request} = St) ->
    Out = lists:reverse(maps:get(out, Request)),
    Reply = case Status of
        ok -> {ok, #{stdout => Out, stderr => []}};
        _ -> command_error(Status, Out)
    end,
    reply_request(Request, Reply),
    dispatch_next(St#st{active = undefined});
end_guard(_, _, St) -> {noreply, St}.

add_output(Line, St) ->
    [Kind | _] = binary:split(Line, <<" ">>),
    case Kind of
        <<"%exit">> -> transport_failed(tmux_detached, St);
        _ ->
            case notification(Line) of
                true -> {noreply, St};
                false -> collect_output(Line, St)
            end
    end.
notification(Line) ->
    [Kind | _] = binary:split(Line, <<" ">>),
    Notifications = [<<"%output">>, <<"%extended-output">>, <<"%window-add">>,
        <<"%window-close">>, <<"%window-renamed">>, <<"%unlinked-window-add">>,
        <<"%unlinked-window-close">>, <<"%unlinked-window-renamed">>,
        <<"%layout-change">>, <<"%pane-mode-changed">>, <<"%window-pane-changed">>,
        <<"%session-changed">>, <<"%session-renamed">>, <<"%sessions-changed">>,
        <<"%session-window-changed">>, <<"%client-session-changed">>,
        <<"%client-detached">>, <<"%subscription-changed">>, <<"%config-error">>],
    lists:member(Kind, Notifications).
collect_output(Line, #st{ready = false, startup_out = Out, startup_bytes = B} = St) ->
    %% Native startup errors (socket, config, terminal or invocation failures)
    %% can precede the first %begin. Keep them for the local readiness caller;
    %% successful handshakes discard this separate bounded diagnostic buffer.
    Size = B + byte_size(Line) + 1,
    case Size =< ?MAX_STARTUP_OUTPUT of
        true -> {noreply, St#st{startup_out = [Line | Out], startup_bytes = Size}};
        false ->
            Keep = max(0, ?MAX_STARTUP_OUTPUT - B - 1),
            Limited = case Keep of
                0 -> St;
                _ -> St#st{startup_out = [binary:part(Line, 0, Keep) | Out],
                            startup_bytes = B + Keep + 1}
            end,
            transport_failed(output_too_large, Limited#st{startup_truncated = true})
    end;
collect_output(Line, #st{active = #{guard := G, out := Out, bytes := Bytes} = R} = St)
  when G =/= undefined ->
    Size = Bytes + byte_size(Line) + 1,
    case Size =< ?MAX_OUTPUT of
        true -> {noreply, St#st{active = R#{out := [Line | Out], bytes := Size}}};
        false -> {stop, normal, fail_pending(output_too_large, St)}
    end;
collect_output(_, St) -> {noreply, St}.

reply_request(R, Reply) -> cancel(maps:get(timer, R)), gen_server:reply(maps:get(from, R), Reply).
command_error(Reason, Out) -> {error, Reason, #{stdout => [], stderr => Out}}.
%% This port merges stderr into stdout, so the retained startup text is a
%% diagnostic stream, not command output. Do not print it in normal logs: it
%% may contain paths or values from user configuration. Preserve the historical
%% no-output reasons and framed %error reply shape for existing callers.
startup_reason({startup_failed, _} = Reason, _St) -> Reason;
startup_reason(Reason, #st{ready = false, startup_out = Out, buffer = Buffer,
                           startup_truncated = Truncated}) ->
    Tail = strip_cr(Buffer),
    Lines = lists:reverse(Out) ++ case Tail =:= <<>> orelse notification(Tail) of
        true -> [];
        false -> [Tail]
    end,
    case Lines of
        [] when Truncated =:= false -> Reason;
        _ -> {startup_failed, Reason, #{stderr => Lines, truncated => Truncated}}
    end;
startup_reason(Reason, _St) -> Reason.

%% A native client can fail between start/1 returning and its caller sending
%% await_ready/2. Preserve that already bounded failure briefly instead of
%% replacing the useful native diagnostic with a race-dependent noproc exit.
%% No client is kept alive: only the first pending API reply is retained.
transport_failed(Reason, #st{ready = false, waiters = Waiters,
                            active = undefined, queue = Queue} = St)
  when map_size(Waiters) =:= 0 ->
    case queue:is_empty(Queue) of
        false -> {stop, normal, fail_pending(Reason, St)};
        true ->
            Failure = startup_reason(Reason, St),
            cancel(St#st.startup_timer),
            try port_close(St#st.port) catch error:badarg -> ok end,
            Timer = erlang:send_after(?FAILED_START_RETENTION_MS, self(), startup_failure_expired),
            {noreply, St#st{startup_failure = Failure, failure_timer = Timer,
                           startup_timer = undefined, buffer = <<>>, startup_out = [],
                           startup_bytes = 0, startup_truncated = false}}
    end;
transport_failed(Reason, St) -> {stop, normal, fail_pending(Reason, St)}.

fail_pending(Reason0, St) ->
    Reason = startup_reason(Reason0, St),
    cancel(St#st.startup_timer),
    maps:foreach(fun(_, {From, Timer}) ->
        cancel(Timer), gen_server:reply(From, {error, Reason}) end, St#st.waiters),
    case St#st.active of
        undefined -> ok;
        ActiveRequest -> reply_request(ActiveRequest, command_error(Reason, []))
    end,
    [reply_request(QueuedRequest, command_error(Reason, []))
     || QueuedRequest <- queue:to_list(St#st.queue)],
    St#st{waiters = #{}, active = undefined, queue = queue:new()}.
cancel(undefined) -> ok;
cancel(Timer) -> erlang:cancel_timer(Timer), ok.
