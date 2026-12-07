%%% Optional per-user workspace initialization. Never runs in the login TCB.
-module(erm_tmux).
-behaviour(gen_server).
-export([start_link/0, child_spec/0, sync/0, status/0, options/0, ready_environment/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

child_spec() ->
    #{id => ?MODULE, start => {?MODULE, start_link, []}, restart => permanent,
      shutdown => 5000, type => worker, modules => [?MODULE]}.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
sync() -> gen_server:cast(?MODULE, sync).
status() ->
    case whereis(?MODULE) of
        undefined -> not_running;
        _ -> gen_server:call(?MODULE, status)
    end.

options() ->
    Config = as_map(application:get_env(erm, tmux, #{})),
    Managed = case managed_session() of
        true -> #{sessions => ["term0", "term1", "term2"]};
        false -> #{}
    end,
    Defaults = maps:merge(
        #{enabled => auto, launch_terminals => true, retry_ms => 5000,
          init_timeout_ms => 60000, use_erm_display => true}, Managed),
    maps:merge(tmux_py:default_opts(), maps:merge(Defaults, Config)).

init([]) ->
    process_flag(trap_exit, true),
    self() ! reconcile,
    {ok, #{phase => waiting, job => undefined, timer => undefined, resync => false,
           outer_sessions => [], inner_sessions => [], pending_terminals => [],
           last_error => undefined}}.
handle_call(status, _From, S) ->
    {reply, maps:without([job, timer, resync], S), S};
handle_call(_, _From, S) -> {reply, {error, bad_request}, S}.
handle_cast(sync, S) ->
    %% A running job holds a config snapshot: retain a request to reload it.
    case maps:get(job, S) of
        undefined -> self() ! reconcile, {noreply, S};
        _ -> {noreply, S#{resync => true}}
    end;
handle_cast(_, S) -> {noreply, S}.
handle_info(reconcile, S = #{job := undefined}) ->
    cancel(maps:get(timer, S)),
    Parent = self(), Ref = make_ref(), Opts = options(),
    {Pid, Mon} = spawn_opt(fun() -> Parent ! {result, Ref, run(Opts)} end, [monitor, link]),
    Deadline = erlang:send_after(interval(init_timeout_ms, Opts, 60000), self(), {deadline, Ref}),
    {noreply, S#{phase => initializing, timer => undefined,
                 job => {Ref, Pid, Mon, Deadline}}};
handle_info(reconcile, S) -> {noreply, S};
handle_info({result, Ref, Result}, S = #{job := {Ref, _Pid, Mon, Deadline}}) ->
    cancel(Deadline), erlang:demonitor(Mon, [flush]),
    {noreply, completed(Result, S#{job => undefined})};
handle_info({deadline, Ref}, S = #{job := {Ref, Pid, Mon, _}}) ->
    exit(Pid, kill), erlang:demonitor(Mon, [flush]),
    {noreply, completed({error, initialization_timeout}, S#{job => undefined})};
handle_info({'DOWN', Mon, process, _Pid, Reason}, S = #{job := {_, _, Mon, Deadline}}) ->
    cancel(Deadline),
    {noreply, completed({error, {initializer_exit, Reason}}, S#{job => undefined})};
handle_info(_, S) -> {noreply, S}.
terminate(_, S) ->
    cancel(maps:get(timer, S)),
    case maps:get(job, S) of
        {_, Pid, _, Deadline} -> cancel(Deadline), exit(Pid, kill);
        undefined -> ok
    end,
    ok.
code_change(_, S, _) -> {ok, S}.

run(Opts) ->
    try
        case run_decision(Opts) of
            disabled -> disabled;
            {error, _} = Error -> Error;
            run -> initialize(Opts)
        end
    catch Class:Reason -> {error, {Class, Reason}} end.

run_decision(Opts) ->
    Dm = as_map(application:get_env(erm, display_manager, #{})),
    Allowed = not persistent_term:get({erm, damage_dev_shell}, false)
        andalso application:get_env(erm, enabled, true) =/= false
        andalso maps:get(mode, Dm, disabled) =:= disabled,
    case {Allowed, maps:get(enabled, Opts)} of
        {false, _} -> disabled;
        {_, false} -> disabled;
        {true, true} -> run;
        {true, auto} ->
            case tmux_py:connection_opts(maps:get(outer_server, Opts), Opts) of
                {ok, #{windows_config := undefined}} -> {error, windows_config_unavailable};
                {ok, _} -> run;
                Error -> Error
            end;
        _ -> {error, invalid_enabled_option}
    end.

initialize(Opts) ->
    Environment = ready_environment(Opts),
    NeedsDesktop = maps:get(enabled, Opts) =:= auto orelse managed_session(),
    case {NeedsDesktop, Environment} of
        {true, {error, Reason}} -> {error, Reason};
        _ ->
            InitOpts = case Environment of
                {ok, Env} -> Opts#{environment => Env};
                _ -> Opts#{environment => [{"DISPLAY", false}, {"XAUTHORITY", false}]}
            end,
            case tmux_py:initialize(InitOpts) of
                {ok, Plan} -> launch(Plan, Opts, Environment);
                Error -> Error
            end
    end.

%% Refresh rather than trust a stale DISPLAY inherited before X login.
%% Managed logins additionally require this login's autostart nonce: an X
%% connection alone does not mean rules/tags/environment are ready yet.
ready_environment(Opts) ->
    Environment = case maps:get(use_erm_display, Opts, true) of
        false -> {ok, []};
        true ->
            case erm_display:refresh() of
                {ok, _} -> erm_display:child_env();
                Error -> Error
            end
    end,
    case Environment of
        {ok, Env} ->
            case managed_ready(Env) of ok -> {ok, Env}; Error1 -> Error1 end;
        Error2 -> Error2
    end.

managed_session() -> os:getenv("ERM_MANAGED_SESSION") =:= "1".
managed_ready(Env) ->
    case managed_session() of
        false -> ok;
        true ->
            case os:getenv("ERM_HLWM_SESSION_TOKEN") of
                false -> {error, managed_session_token_unavailable};
                "" -> {error, managed_session_token_unavailable};
                Token ->
                    case wm_command(Env, ["get_attr", "my_erm_session_ready"]) of
                        {ok, Output} ->
                            case string:trim(unicode:characters_to_list(Output)) =:= Token of
                                true -> ok;
                                false -> {error, wm_session_not_ready}
                            end;
                        _ -> {error, wm_session_not_ready}
                    end
            end
    end.

launch(Plan, Opts = #{launch_terminals := false}, Environment) ->
    case managed_session() of
        false -> {ready, Plan};
        true -> prepare_launch(Plan, Opts, Environment)
    end;
launch(Plan, Opts, Environment) -> prepare_launch(Plan, Opts, Environment).
prepare_launch(Plan, _Opts, {error, Reason}) -> {pending, Plan, Reason};
prepare_launch(Plan, Opts, {ok, Env}) ->
    case wm_ready(Env) of
        ok ->
            case publish_workspace_environment(Opts, Env) of
                ok -> launch_terminals(Plan, Opts);
                Error -> {pending, Plan, Error}
            end;
        Error -> {pending, Plan, Error}
    end.
launch_terminals(Plan, #{launch_terminals := false}) -> {ready, Plan};
launch_terminals(Plan, _Opts) ->
    Names = maps:get(outer_sessions, Plan),
    Failed = [{N, E} || N <- Names, E <- [ensure_terminal(N)], E =/= ok],
    case Failed of
        [] -> {ready, Plan};
        _ -> {pending, Plan, {terminal_launch_failed, Failed}}
    end.

%% Native WM hotkeys attach to the very same endpoints selected by Erlang.
%% They must not invent a default, named or legacy server of their own.
publish_workspace_environment(Opts, Env) ->
    OuterResult = tmux_py:connection_opts(maps:get(outer_server, Opts), Opts),
    InnerResult = tmux_py:connection_opts(maps:get(inner_server, Opts), Opts),
    case {OuterResult, InnerResult} of
        {{ok, Outer}, {ok, Inner}} ->
            Values = [{"ERM_TMUX_PATH", maps:get(tmux_path, Outer)},
                      {"ERM_TMUX_OUTER_SOCKET", maps:get(socket_path, Outer)},
                      {"ERM_TMUX_INNER_SOCKET", maps:get(socket_path, Inner)},
                      {"ERM_TMUX_OUTER_CONFIG", maps:get(config_file, Outer)},
                      {"ERM_TMUX_INNER_CONFIG", maps:get(config_file, Inner)}],
            publish_values(Values, Env);
        {{error, _} = Error, _} -> Error;
        {_, {error, _} = Error} -> Error
    end.
publish_values([], _Env) -> ok;
publish_values([{Name, Value} | Rest], Env) ->
    Args = case Value of
        undefined -> ["unsetenv", Name];
        _ -> ["setenv", Name, Value]
    end,
    case wm_command(Env, Args) of
        {ok, _} -> publish_values(Rest, Env);
        Error -> Error
    end.

ensure_terminal(Name) ->
    case hlwm_events:ensure_tmux_terminal(Name) of
        ok ->
            case hlwm_events:window_exists(hlwm_events:get_or_start(#{}), Name) of
                true -> ok;
                false -> {error, terminal_starting}
            end;
        Error -> Error
    end.

wm_ready(Env) ->
    case wm_command(Env, ["list_clients"]) of {ok, _} -> ok; Error -> Error end.
wm_command(Env, Args) ->
    case os:find_executable("herbstclient") of
        false -> {error, herbstclient_not_found};
        Exe ->
            Port = open_port({spawn_executable, Exe},
                             [binary, exit_status, stderr_to_stdout,
                              {args, Args}, {env, Env}]),
            try wait_wm(Port, erlang:monotonic_time(millisecond) + 2000, <<>>)
            after
                try erlang:port_close(Port) catch error:badarg -> ok end
            end
    end.
wait_wm(_Port, _Until, Output) when byte_size(Output) > 65536 ->
    {error, wm_output_too_large};
wait_wm(Port, Until, Output) ->
    Remaining = max(0, Until - erlang:monotonic_time(millisecond)),
    receive
        {Port, {exit_status, 0}} -> {ok, Output};
        {Port, {exit_status, Status}} -> {error, {wm_unavailable, Status}};
        {Port, {data, Chunk}} -> wait_wm(Port, Until, <<Output/binary, Chunk/binary>>)
    after Remaining -> {error, wm_probe_timeout}
    end.

completed(Result, S) ->
    Next = finish(Result, S),
    case maps:get(resync, Next) of
        true -> self() ! reconcile, Next#{resync => false};
        false -> Next
    end.
finish(disabled, S) -> S#{phase => disabled, last_error => undefined};
finish({ready, Plan}, S) -> maps:merge(S, Plan#{phase => ready,
    pending_terminals => [], last_error => undefined});
finish({pending, Plan, Reason}, S) -> retry(maps:merge(S, Plan#{phase => waiting,
    pending_terminals => maps:get(outer_sessions, Plan), last_error => Reason}));
finish({error, Reason}, S) -> retry(S#{phase => waiting, last_error => Reason}).
retry(S) ->
    Timer = erlang:send_after(interval(retry_ms, options(), 5000), self(), reconcile),
    S#{timer => Timer}.
interval(Key, Opts, Default) ->
    case maps:get(Key, Opts, Default) of
        N when is_integer(N), N >= 100, N =< 300000 -> N;
        _ -> Default
    end.
cancel(undefined) -> ok;
cancel(Timer) -> erlang:cancel_timer(Timer), ok.
as_map(M) when is_map(M) -> M;
as_map(L) when is_list(L) -> maps:from_list(L);
as_map(_) -> #{}.
