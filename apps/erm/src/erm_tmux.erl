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
    %% A touch-only phone should not open development terminals at login.
    %% Explicit settings in user.config still take precedence.
    Auto = case os:getenv("ERM_DEVICE_PROFILE") of "pinephone" -> false; _ -> auto end,
    Defaults = maps:merge(
        #{enabled => Auto, launch_terminals => true, retry_ms => 5000,
          init_timeout_ms => 60000, use_erm_display => true}, Managed),
    maps:merge(tmux_py:default_opts(), maps:merge(Defaults, Config)).

init([]) ->
    process_flag(trap_exit, true),
    self() ! reconcile,
    {ok, #{phase => waiting, job => undefined, timer => undefined, resync => false,
           resume => undefined, job_options => undefined,
           outer_sessions => [], inner_sessions => [], pending_terminals => [],
           last_error => undefined}}.
handle_call(status, _From, S) ->
    {reply, maps:without([job, timer, resync, resume, job_options], S), S};
handle_call(_, _From, S) -> {reply, {error, bad_request}, S}.
handle_cast(sync, S) ->
    %% A running job holds a config snapshot: retain a request to reload it.
    case maps:get(job, S) of
        undefined -> self() ! reconcile, {noreply, S#{resume => undefined}};
        _ -> {noreply, S#{resync => true, resume => undefined}}
    end;
handle_cast(_, S) -> {noreply, S}.
handle_info(reconcile, S = #{job := undefined}) ->
    cancel(maps:get(timer, S)),
    Parent = self(), Ref = make_ref(), Opts = options(),
    Resume = case maps:get(resume, S, undefined) of
        #{options := Opts} = Cached -> Cached;
        _ -> undefined
    end,
    {Pid, Mon} = spawn_opt(fun() ->
        {Result, NextResume} = run(Opts, Resume),
        Parent ! {result, Ref, Result, NextResume}
    end, [monitor, link]),
    Deadline = erlang:send_after(interval(init_timeout_ms, Opts, 60000), self(), {deadline, Ref}),
    {noreply, S#{phase => initializing, timer => undefined,
                 resume => Resume, job_options => Opts,
                 job => {Ref, Pid, Mon, Deadline}}};
handle_info(reconcile, S) -> {noreply, S};
handle_info({result, Ref, Result, Resume}, S = #{job := {Ref, _Pid, Mon, Deadline}}) ->
    cancel(Deadline), erlang:demonitor(Mon, [flush]),
    {noreply, completed(Result, S#{job => undefined, resume => Resume})};
%% An initializer started before a code upgrade uses the original envelope.
handle_info({result, Ref, Result}, S) ->
    handle_info({result, Ref, Result, undefined}, S);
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

run(Opts, Resume) ->
    try
        case run_decision(Opts) of
            disabled -> {disabled, undefined};
            {error, _} = Error -> {Error, undefined};
            run -> initialize(Opts, Resume)
        end
    catch Class:Reason -> {{error, {Class, Reason}}, Resume} end.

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

initialize(Opts, Resume) ->
    Environment = ready_environment(Opts),
    NeedsDesktop = maps:get(enabled, Opts) =:= auto orelse managed_session(),
    case {NeedsDesktop, Environment} of
        {true, {error, Reason}} -> {{error, Reason}, Resume};
        _ ->
            InitOpts = case Environment of
                {ok, Env} -> Opts#{environment => Env};
                _ -> Opts#{environment => [{"DISPLAY", false}, {"XAUTHORITY", false}]}
            end,
            %% A delayed graphical terminal must not replay workspace setup:
            %% that attaches management clients and rewrites session options.
            %% Reuse only a plan built with this config and validated display.
            case Resume of
                #{init_options := InitOpts, plan := Plan} ->
                    resume_launch(Plan, Opts, InitOpts, Environment);
                _ ->
                    case tmux_py:initialize(InitOpts) of
                        {ok, Plan} ->
                            Pending = case maps:get(launch_terminals, Opts) of
                                false -> [];
                                true -> maps:get(outer_sessions, Plan)
                            end,
                            resume_launch(Plan#{pending_terminals => Pending},
                                          Opts, InitOpts, Environment);
                        Error -> {Error, undefined}
                    end
            end
    end.

resume_launch(Plan, Opts, InitOpts, Environment) ->
    Console = case maps:get(console, Plan, undefined) of
        undefined -> ensure_console(Plan, InitOpts);
        #{phase := waiting} -> ensure_console(Plan, InitOpts);
        Info -> Info
    end,
    ConsolePlan = Plan#{console => Console},
    Resume = #{options => Opts, init_options => InitOpts, plan => ConsolePlan},
    try
        Result = launch(ConsolePlan, Opts, Environment),
        NextPlan = case Result of
            {ready, P} -> P;
            {pending, P, _} -> P
        end,
        {Result, Resume#{plan => NextPlan}}
    catch Class:Reason -> {{error, {Class, Reason}}, Resume} end.

ensure_console(Plan, Opts) ->
    try tmux_py:ensure_console(Plan, Opts) of
        {ok, Info} -> Info;
        {error, Why} -> #{phase => waiting, last_error => Why}
    catch Class:Reason -> #{phase => waiting, last_error => {Class, Reason}} end.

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
    Names = maps:get(pending_terminals, Plan, maps:get(outer_sessions, Plan)),
    Failed = [{N, E} || N <- Names, E <- [ensure_terminal(N)], E =/= ok],
    Next = Plan#{pending_terminals => [N || {N, _} <- Failed]},
    case Failed of
        [] -> {ready, Next};
        _ -> {pending, Next, {terminal_launch_failed, Failed}}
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
    try
        case hlwm_events:ensure_tmux_terminal(Name) of
            ok ->
                case hlwm_events:terminal_exists(hlwm_events:get_or_start(#{}), Name) of
                    true -> ok;
                    false -> {error, terminal_starting}
                end;
            Error -> Error
        end
    catch Class:Reason -> {error, {Class, Reason}} end.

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
    JobOptions = maps:get(job_options, S, undefined),
    Reload = maps:get(resync, S) orelse
        (JobOptions =/= undefined andalso JobOptions =/= options()),
    Next = finish(Result, S#{job_options => undefined}),
    log_transition(S, Next),
    case Reload of
        true ->
            cancel(maps:get(timer, Next)),
            self() ! reconcile,
            Next#{resync => false, resume => undefined, timer => undefined};
        false -> Next
    end.
finish(disabled, S) -> S#{phase => disabled, pending_terminals => [],
                         resume => undefined, last_error => undefined};
finish({ready, Plan}, S) ->
    Ready = maps:merge(S, Plan#{phase => ready, pending_terminals => [], last_error => undefined}),
    case maps:get(console, Plan, #{phase => disabled}) of
        #{phase := waiting, last_error := Reason} ->
            retry(Ready#{phase => waiting, last_error => {console_not_ready, Reason}});
        _ -> Ready
    end;
finish({pending, Plan, Reason}, S) -> retry(maps:merge(S, Plan#{phase => waiting,
    pending_terminals => maps:get(pending_terminals, Plan, maps:get(outer_sessions, Plan)),
    last_error => Reason}));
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

%% A managed hotkey cannot attach until this worker publishes the endpoints.
%% Report why it is waiting, once per changed failure, in the runtime logs.
log_transition(S, Next) ->
    Previous = maps:get(last_error, S),
    case maps:get(last_error, Next) of
        Previous -> ok;
        undefined ->
            case maps:get(phase, Next) of
                ready -> logger:info("ERM tmux workspaces are ready again.");
                _ -> ok
            end;
        Reason ->
            logger:warning("ERM tmux workspace setup is waiting (~tp); retrying. "
                           "See erm_tmux:status() for details.", [log_reason(Reason)])
    end.

%% Errors may contain YAML commands, environment values or subprocess output.
%% Keep only reason tags and exit codes; detailed state remains available locally.
log_reason({workspace_initialization_failed, #{cause := Cause}}) ->
    {workspace_initialization_failed, log_reason(Cause)};
log_reason(#{cause := Cause}) -> log_reason(Cause);
log_reason({terminal_launch_failed, Failures}) when is_list(Failures) ->
    {terminal_launch_failed, lists:usort([log_reason(Cause) || {_, Cause} <- Failures])};
log_reason({tmux_server_owner_failed, _Unit, Cause}) ->
    {tmux_server_owner_failed, log_reason(Cause)};
log_reason({tmux_command_failed, Cause, _Output}) ->
    {tmux_command_failed, log_reason(Cause)};
log_reason({startup_failed, Cause, _Output}) ->
    {startup_failed, log_reason(Cause)};
log_reason({tmux_exit, Status}) when is_integer(Status) -> {tmux_exit, Status};
log_reason({exit_status, Status, _Output}) when is_integer(Status) -> {exit_status, Status};
log_reason({wm_unavailable, Status}) when is_integer(Status) -> {wm_unavailable, Status};
log_reason({Tag, Cause}) when Tag =:= error; Tag =:= exit; Tag =:= throw;
                              Tag =:= initializer_exit; Tag =:= console_not_ready;
                              Tag =:= control_start_failed; Tag =:= tmux_command_failed ->
    {Tag, log_reason(Cause)};
log_reason(Reason) when is_atom(Reason) -> Reason;
log_reason(Reason) when is_tuple(Reason), tuple_size(Reason) > 0,
                        is_atom(element(1, Reason)) -> element(1, Reason);
log_reason(_) -> unknown_error.
