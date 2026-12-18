%%%-------------------------------------------------------------------
%%%  hlwm_events.erl
%%%  Event monitor: spawns `herbstclient --idle` and parses events
%%%-------------------------------------------------------------------
-module(hlwm_events).
-author("Steven Joseph <steven@damagebdd.com>").

-copyright("Steven Joseph <steven@damagebdd.com>").

-license("Apache-2.0").
-include_lib("kernel/include/logger.hrl").
-behaviour(gen_server).
-define(NOTIFY_ID, "42").
-define(NOTIFY_TIMEOUT, "1000").
-define(PORT_RETRY_MS, 5000).
-define(MAX_EVENT_BYTES, 16384).
-define(PROCESS_STOP_MS, 2000).

-export([start_link/1, get_or_start/1, subscribe/1, unsubscribe/1, status/0]).
-export([init/1, handle_call/3, handle_info/2, handle_cast/2, terminate/2, code_change/3]).
-export([
    ensure_tmux_terminal/1,
    ensure_tmux_terminal/2,
    window_exists/2,
    terminal_exists/2,
    launch_st_tmux/1
]).
-export([test/0]).

-record(state, {
    process_pid = undefined,
    os_pid = undefined,
    process_monitor = undefined,
    line_buffer = <<>>,
    dropping_line = false,
    subscribers = #{},
    restart_timer = undefined,
    hooks = #{},
    events = [],
    max_events = 256,
    %% WinId => #{title := ..., class := ..., instance := ...}
    clients = #{},
    %% names to launch once hlwm is ready
    pending_windows = [],
    pending_timer = undefined,
    launching = #{}
}).
notify_dunst(Msg) ->
    case os:find_executable("notify-send") of
        false ->
            {error, notify_send_not_found};
        NotifySend ->
            RunOpts = [sync, stderr],
            case
                exec:run(
                    [
                        NotifySend,
                        "-t",
                        ?NOTIFY_TIMEOUT,
                        "-r",
                        ?NOTIFY_ID,
                        "-a",
                        "erm",
                        Msg
                    ],
                    RunOpts
                )
            of
                {ok, _Output} -> ok;
                Error -> {error, {notify_failed, Error}}
            end
    end.

init([Ctx]) ->
    process_flag(trap_exit, true),
    _ = maybe_register_monitor(),

    DeskHook =
        fun(Evt) ->
            case maps:get(type, Evt, undefined) of
                "tag_changed" ->
                    Name = maps:get(name, Evt, ""),
                    notify_dunst(io_lib:format("Workspace: ~s", [Name])),
                    ok;
                _ ->
                    ok
            end
        end,

    Pending = maps:get(start_windows, Ctx, []),
    Clients = refresh_clients(),

    State0 = #state{
        hooks = #{desktop_notify => DeskHook},
        clients = Clients,
        pending_windows = Pending
    },
    self() ! start_pending_windows,
    {ok, start_monitor(State0)}.

get_or_start(Context) ->
    case lookup_monitor() of
        undefined -> start_owner(Context);
        Pid -> Pid
    end.

start_owner(Context) ->
    case whereis(erm_sup) of
        undefined ->
            %% Standalone/dev-shell use has no application supervisor yet.
            normalize_owner_start(gen_server:start({local, ?MODULE}, ?MODULE, [Context], []));
        Sup ->
            %% Queue behind supervisor initialization/restart. Never fill that
            %% gap with an unrelated standalone process that blocks its child.
            Spec = #{id => ?MODULE, start => {?MODULE, start_link, [Context]},
                     restart => permanent, shutdown => 5000,
                     type => worker, modules => [?MODULE]},
            try normalize_owner_start(supervisor:start_child(Sup, Spec))
            catch exit:Reason -> {error, {supervisor_unavailable, Reason}} end
    end.

normalize_owner_start({ok, Pid}) -> Pid;
normalize_owner_start({ok, Pid, _}) -> Pid;
normalize_owner_start({error, {already_started, Pid}}) -> Pid;
normalize_owner_start(Error) -> Error.

ensure_tmux_terminal(Name) ->
    case get_or_start(#{start_windows => [to_list(Name)]}) of
        Pid when is_pid(Pid) -> ensure_tmux_terminal(Pid, Name);
        Error -> Error
    end.

ensure_tmux_terminal(Pid, Name0) ->
    Name = to_list(Name0),
    gen_server:call(Pid, {ensure_tmux_terminal, Name}, 60000).

window_exists(Pid, Name0) ->
    Name = to_list(Name0),
    gen_server:call(Pid, {window_exists, Name}).

%% Managed terminal identity survives title changes and tmux switch-client.
%% Keep the general window/title lookup separate for existing callers.
terminal_exists(Pid, Name0) ->
    Name = to_list(Name0),
    gen_server:call(Pid, {terminal_exists, Name}).

%% A registered process cannot be adopted by linking it: gen_server retains
%% its original parent and would ignore shutdown from the new supervisor.
start_link(Context) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [Context], []).

subscribe(Monitor) when is_pid(Monitor) ->
    gen_server:call(Monitor, {subscribe, self()}).

unsubscribe(Monitor) when is_pid(Monitor) ->
    gen_server:call(Monitor, {unsubscribe, self()}).

status() ->
    case whereis(?MODULE) of
        undefined -> {error, not_running};
        Pid -> gen_server:call(Pid, status)
    end.

handle_call(status, _From, S) ->
    {reply, #{owner_pid => self(), process_pid => S#state.process_pid, os_pid => S#state.os_pid,
              pending_windows => length(S#state.pending_windows),
              pending_launches => map_size(S#state.launching),
              subscribers => map_size(S#state.subscribers),
              buffered_bytes => byte_size(S#state.line_buffer),
              dropping_line => S#state.dropping_line,
              restart_pending => S#state.restart_timer =/= undefined}, S};
handle_call({subscribe, Pid}, {Pid, _}, S = #state{subscribers = Subs}) ->
    case maps:is_key(Pid, Subs) of
        true -> {reply, ok, S};
        false ->
            Ref = erlang:monitor(process, Pid),
            {reply, ok, S#state{subscribers = Subs#{Pid => Ref}}}
    end;
handle_call({unsubscribe, Pid}, {Pid, _}, S) ->
    {reply, ok, remove_subscriber(Pid, S)};

handle_call({ensure_tmux_terminal, Name}, _From, S) ->
    {Reply, S1} = ensure_terminal(Name, S),
    {reply, Reply, S1};
handle_call({window_exists, Name}, _From, S) ->
    Clients = refresh_clients(),
    {reply, client_exists(Name, Clients), S#state{clients = Clients}};
handle_call({terminal_exists, Name}, _From, S) ->
    Clients = refresh_clients(),
    {reply, terminal_client_exists(Name, Clients), S#state{clients = Clients}};
handle_call(refresh_clients, _From, S) ->
    Clients = refresh_clients(),
    {reply, {ok, Clients}, S#state{clients = Clients}};
handle_call({add_hook, Id, Fun}, _From, S = #state{hooks = H}) when is_function(Fun, 1) ->
    {reply, ok, S#state{hooks = maps:put(Id, Fun, H)}};
handle_call({get, events}, _From, S = #state{events = E}) ->
    {reply, E, S};
handle_call({query, focused_title}, _From, S) ->
    Title = string:trim(os:cmd("herbstclient attr clients.focus.title")),
    {reply, {ok, Title}, S};
handle_call(_Any, _From, S) ->
    {reply, ok, S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info({stdout, OsPid, Data}, S = #state{os_pid = OsPid})
  when is_integer(OsPid), is_binary(Data) ->
    {Lines, Buffer, Dropping} = frame_chunk(Data, S#state.line_buffer,
                                          S#state.dropping_line),
    S1 = S#state{line_buffer = Buffer, dropping_line = Dropping},
    {noreply, lists:foldl(fun accept_line/2, S1, Lines)};
handle_info({stdout, OsPid, eof}, S = #state{os_pid = OsPid})
  when is_integer(OsPid) ->
    stop_monitor_process(S),
    {noreply, monitor_down(stdout_eof, S)};
handle_info({stderr, OsPid, Data}, S = #state{os_pid = OsPid})
  when is_integer(OsPid), is_binary(Data) ->
    %% Error output is diagnostic text, never a window-manager event.
    ?LOG_WARNING("herbstclient idle stderr: ~ts", [binary:part(Data, 0,
        min(byte_size(Data), 512))]),
    {noreply, S};
handle_info({'EXIT', Pid, Reason}, S = #state{process_pid = Pid}) when is_pid(Pid) ->
    {noreply, monitor_down({process_exit, Reason}, S)};
handle_info({'DOWN', Ref, process, Pid, Reason},
            S = #state{process_pid = Pid, process_monitor = Ref}) when is_pid(Pid) ->
    {noreply, monitor_down({process_down, Reason}, S)};
handle_info({'DOWN', Ref, process, Pid, _}, S = #state{subscribers = Subs}) ->
    case maps:get(Pid, Subs, undefined) of
        Ref -> {noreply, S#state{subscribers = maps:remove(Pid, Subs)}};
        _ -> {noreply, S}
    end;
handle_info({timeout, Ref, restart_monitor},
            S = #state{process_pid = undefined, restart_timer = Ref}) ->
    {noreply, start_monitor(S#state{restart_timer = undefined})};
handle_info({timeout, _Ref, restart_monitor}, S) ->
    {noreply, S};

handle_info(start_pending_windows, State) ->
    {noreply, maybe_start_pending_windows(State#state{pending_timer = undefined})};
handle_info({Port, {exit_status, _}}, State) when is_port(Port) ->
    {noreply, terminal_exited(Port, State)};
handle_info({'EXIT', Port, _}, State) when is_port(Port) ->
    {noreply, terminal_exited(Port, State)};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(Reason, S) ->
    cancel_timer(S#state.restart_timer),
    cancel_timer(S#state.pending_timer),
    stop_monitor_process(S),
    ?LOG_INFO("hlwm_events terminating ~p", [Reason]),
    ok.
code_change(_V, S, _E) -> {ok, S}.

start_monitor(State) ->
    cancel_timer(State#state.restart_timer),
    case os:find_executable("herbstclient") of
        false ->
            schedule_monitor_restart(herbstclient_not_found, State);
        Executable ->
            %% Closing a raw port only closes pipes. An idle X client need not
            %% read stdin and can survive its VM. erlexec owns, signals and reaps
            %% the child; run_link also covers owner death without terminate/2.
            try start_exec_monitor(Executable) of
                {ok, Pid, OsPid} ->
                    Ref = erlang:monitor(process, Pid),
                    ?LOG_INFO("hlwm event monitor started os_pid=~p with ~ts",
                              [OsPid, Executable]),
                    State#state{process_pid = Pid, os_pid = OsPid,
                                process_monitor = Ref, line_buffer = <<>>,
                                dropping_line = false, restart_timer = undefined};
                Error -> schedule_monitor_restart({exec_start_failed, Error}, State)
            catch
                Class:Reason ->
                    schedule_monitor_restart({exec_start_failed, Class, Reason}, State)
            end
    end.

start_exec_monitor(Executable) ->
    %% Standalone callers do not necessarily start erm.app's dependencies.
    case os:getenv("SHELL") of
        false -> os:putenv("SHELL", "/bin/sh");
        "" -> os:putenv("SHELL", "/bin/sh");
        _ -> ok
    end,
    case application:ensure_all_started(erlexec) of
        {ok, _} -> exec:run_link([Executable, "--idle"],
                                [stdout, stderr, {kill_timeout, 1}]);
        {error, Reason} -> {error, {erlexec_unavailable, Reason}}
    end.

monitor_down(Reason, S) ->
    demonitor_process(S#state.process_monitor),
    S1 = lists:foldl(fun accept_line/2, S,
                    finish_frame(S#state.line_buffer, S#state.dropping_line)),
    schedule_monitor_restart(Reason, S1#state{process_pid = undefined,
        os_pid = undefined, process_monitor = undefined,
        line_buffer = <<>>, dropping_line = false}).

schedule_monitor_restart(Reason, State) ->
    cancel_timer(State#state.restart_timer),
    Delay = restart_delay(),
    ?LOG_WARNING("hlwm event monitor unavailable: ~p; retrying in ~B ms", [Reason, Delay]),
    Timer = erlang:start_timer(Delay, self(), restart_monitor),
    State#state{restart_timer = Timer}.

-ifdef(TEST).
restart_delay() -> application:get_env(erm, hlwm_restart_ms, ?PORT_RETRY_MS).
-else.
restart_delay() -> ?PORT_RETRY_MS.
-endif.

stop_monitor_process(#state{process_pid = Pid, process_monitor = Ref}) when is_pid(Pid) ->
    %% Use the managed Erlang identity, not a potentially recycled OS PID.
    %% stop/1 exists in older erlexec versions, unlike stop_and_wait/2.
    %% Older exec:stop/1 has a fixed 30-second call timeout. Bound our whole
    %% shutdown even if the exec manager is stalled; owner linkage still
    %% requests cleanup when this server exits.
    {Stopper, StopRef} = spawn_monitor(fun() ->
        try exec:stop(Pid) catch _:_ -> ok end
    end),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after ?PROCESS_STOP_MS ->
        ?LOG_WARNING("Timed out waiting for herbstclient owner ~p to stop", [Pid])
    end,
    exit(Stopper, kill),
    erlang:demonitor(StopRef, [flush]),
    demonitor_process(Ref),
    ok;
stop_monitor_process(_) -> ok.

demonitor_process(Ref) when is_reference(Ref) -> erlang:demonitor(Ref, [flush]), ok;
demonitor_process(_) -> ok.

remove_subscriber(Pid, S = #state{subscribers = Subs}) ->
    case maps:take(Pid, Subs) of
        {Ref, Rest} ->
            erlang:demonitor(Ref, [flush]),
            S#state{subscribers = Rest};
        error -> S
    end.

accept_line(Line, S0) ->
    case parse_event(binary_to_list(Line)) of
        {ok, Evt} ->
            S1 = update_client_cache(Evt, S0),
            S2 = maybe_start_pending_windows(S1),
            S3 = push_event(Evt, S2),
            broadcast(Evt, S3),
            S3;
        _ -> S0
    end.

%% Keep only a bounded incomplete line. Discard an overlong record through
%% its newline so a suffix cannot masquerade as a new event.
frame_chunk(Data, Buffer, Dropping) ->
    frame_chunk(Data, Buffer, Dropping, []).

frame_chunk(Data, Buffer, Dropping, Acc) ->
    case binary:match(Data, <<"\n">>) of
        nomatch when Dropping -> {lists:reverse(Acc), <<>>, true};
        nomatch when byte_size(Buffer) + byte_size(Data) > ?MAX_EVENT_BYTES ->
            {lists:reverse(Acc), <<>>, true};
        nomatch -> {lists:reverse(Acc), <<Buffer/binary, Data/binary>>, false};
        {Pos, 1} ->
            <<Part:Pos/binary, _Newline, Rest/binary>> = Data,
            Next = case Dropping orelse byte_size(Buffer) + Pos > ?MAX_EVENT_BYTES of
                true -> Acc;
                false -> [trim_cr(<<Buffer/binary, Part/binary>>) | Acc]
            end,
            frame_chunk(Rest, <<>>, false, Next)
    end.

finish_frame(<<>>, _) -> [];
finish_frame(_, true) -> [];
finish_frame(Buffer, false) -> [trim_cr(Buffer)].

trim_cr(<<>>) -> <<>>;
trim_cr(Line) ->
    case binary:last(Line) of
        $\r -> binary:part(Line, 0, byte_size(Line) - 1);
        _ -> Line
    end.

maybe_register_monitor() ->
    try gproc:reg({n, l, {hlwm_events, monitor}}) of
        _ -> ok
    catch
        Class:Reason ->
            ?LOG_WARNING("Could not register hlwm event monitor in gproc: ~p", [
                {Class, Reason}
            ]),
            {error, Reason}
    end.

lookup_monitor() ->
    %% The registered name is the single local authority. A gproc entry from
    %% another/older process is not permission to adopt that process.
    whereis(?MODULE).

cancel_timer(undefined) ->
    ok;
cancel_timer(Timer) ->
    _ = erlang:cancel_timer(Timer),
    ok.

push_event(E, S = #state{events = Evts, max_events = Max}) ->
    Evts1 =
        case length(Evts) < Max of
            true -> [E | Evts];
            false -> [E | lists:sublist(Evts, Max - 1)]
        end,
    S#state{events = Evts1}.

broadcast(Evt, #state{hooks = Hooks, subscribers = Subs}) ->
    %% Use the existing WM event stream, including after the monitor restarts.
    %% A cast to an absent optional worker is harmless.
    case Evt of
        #{type := "reload"} -> gen_server:cast(erm_locate_watch, reload);
        _ -> ok
    end,
    maps:foreach(fun(Pid, _Ref) -> Pid ! {hlwm_event, self(), Evt} end, Subs),
    maps:foreach(fun(_K, Fun) -> safe_hook(Fun, Evt) end, Hooks),
    ok.

safe_hook(Fun, Event) ->
    try Fun(Event) of
        _ -> ok
    catch
        Class:Reason:Stacktrace ->
            ?LOG_WARNING("hlwm event hook failed: ~p", [{Class, Reason, Stacktrace}]),
            ok
    end.

%%
%% Example lines (from `herbstclient --idle`):
%%  focus_changed 0x58026c6 1
%%  window_title_changed 0x58026c6 "ChatGPT - DamageBDD – Ablaze Floorp"
%%  tag_changed 4 staging
%%
parse_event(Line) ->
    Tokens = string:tokens(Line, " \t"),
    case Tokens of
        ["focus_changed", WinIdStr, _Idx] ->
            {ok, #{type => "focus_changed", win_id => WinIdStr, raw => Line}};
        ["window_title_changed", WinIdStr | Rest] ->
            Title = string:trim(string:join(Rest, " "), both, "\""),
            {ok, #{type => "window_title_changed", win_id => WinIdStr, title => Title, raw => Line}};
        ["tag_changed", Index, Name] ->
            {ok, #{type => "tag_changed", index => Index, name => Name, raw => Line}};
        [Other | _] ->
            {ok, #{type => Other, raw => Line}};
        _ ->
            {error, nomatch}
    end.
update_client_cache(
    #{type := "window_title_changed", win_id := WinId, title := Title},
    S = #state{clients = Clients}
) ->
    Client0 = maps:get(WinId, Clients, #{}),
    Client1 = maps:put(title, Title, Client0),
    S#state{clients = maps:put(WinId, Client1, Clients)};
update_client_cache(
    #{type := "focus_changed", win_id := WinId},
    S = #state{clients = Clients}
) ->
    %% Focus event proves client exists; fill metadata lazily if missing.
    case maps:is_key(WinId, Clients) of
        true ->
            S;
        false ->
            Client =
                case read_client_safe(WinId) of
                    {ok, C} -> C;
                    error -> #{title => "", class => "", instance => ""}
                end,
            S#state{clients = maps:put(WinId, Client, Clients)}
    end;
update_client_cache(_, S) ->
    S.

client_exists(Name, Clients) ->
    Needle = string:lowercase(to_list(Name)),
    lists:any(
        fun({_WinId, Client}) ->
            lists:any(fun(Value) -> string:lowercase(string:trim(Value)) =:= Needle end,
                      [maps:get(title, Client, ""), maps:get(class, Client, ""),
                       maps:get(instance, Client, "")])
        end,
        maps:to_list(Clients)
    ).

terminal_client_exists(Name, Clients) ->
    lists:any(fun(Client) -> terminal_identity(Name, Client) end,
              maps:values(Clients)).

terminal_identity(Name, Client) ->
    Class = maps:get(class, Client, ""),
    Instance = maps:get(instance, Client, ""),
    %% Both ERM launch paths set class=Name. Older terminals may instead use
    %% a generic terminal class and a named instance. A mutable title never
    %% identifies a managed workspace, and case-distinct tmux names differ.
    Class =:= Name orelse
        (Instance =:= Name andalso
         lists:member(string:lowercase(Class), ["st", "xterm", "uxterm"])).

refresh_clients() ->
    %% list_clients without a tag only lists the currently focused tag. A
    %% managed terminal on any other tag must still count as present, or the
    %% workspace initializer keeps retrying after a successful launch.
    %% Enumerate the global clients object, excluding its focus alias.
    Output = os:cmd("herbstclient foreach C clients. "
                    "'--filter-name=0x[0-9a-fA-F]+' echo C 2>/dev/null"),
    Ids = lists:usort([WinId || Object <- string:tokens(Output, "\n\r"),
        {match, [WinId]} <- [re:run(string:trim(Object),
            "^clients\\.(0x[0-9a-fA-F]+)$", [{capture, [1], list}])]]),
    lists:foldl(
        fun(WinId, Acc) ->
            case read_client_safe(WinId) of
                {ok, Client} ->
                    maps:put(WinId, Client, Acc);
                error ->
                    Acc
            end
        end,
        #{},
        Ids
    ).

read_client_safe(WinId) ->
    try
        {ok, read_client(WinId)}
    catch
        Class:Reason:Stack ->
            ?LOG_WARNING(
                "failed to read hlwm client winid=~p class=~p reason=~p stack=~p",
                [WinId, Class, Reason, Stack]
            ),
            error
    end.

read_client(WinId) ->
    #{
        title => hc_attr(["clients.", WinId, ".title"]),
        class => hc_attr(["clients.", WinId, ".class"]),
        instance => hc_attr(["clients.", WinId, ".instance"])
    }.

hc_attr(PathIo) ->
    Cmd = lists:flatten(["herbstclient attr ", PathIo, " 2>/dev/null"]),
    Output = os:cmd(Cmd),
    %% WM_CLASS is an identity, so preserve valid spaces in workspace names.
    %% Remove only the newline herbstclient adds to the attribute value.
    case lists:reverse(Output) of
        [$\n | Value] -> lists:reverse(Value);
        _ -> Output
    end.
maybe_start_pending_windows(S = #state{pending_windows = []}) ->
    S;
maybe_start_pending_windows(S = #state{pending_windows = Names}) ->
    cancel_timer(S#state.pending_timer),
    {Pending, S1} = lists:foldl(fun(Name, {Failed, Acc}) ->
        case ensure_terminal(Name, Acc) of
            {ok, Next} ->
                case terminal_client_exists(Name, Next#state.clients) of
                    true -> {Failed, Next};
                    false -> {[Name | Failed], Next}
                end;
            {_, Next} -> {[Name | Failed], Next}
        end
    end, {[], S}, Names),
    Timer = case Pending of
        [] -> undefined;
        _ -> erlang:send_after(?PORT_RETRY_MS, self(), start_pending_windows)
    end,
    S1#state{pending_windows = lists:reverse(Pending), pending_timer = Timer}.

ensure_terminal(Name, S = #state{launching = Launching}) ->
    %% Refresh closes the gap between native launch and the first WM event.
    Clients = refresh_clients(), Now = erlang:monotonic_time(millisecond),
    {LaunchPort, Until} = maps:get(Name, Launching, {undefined, Now - 1}),
    InFlight = Until > Now orelse
        (is_port(LaunchPort) andalso erlang:port_info(LaunchPort) =/= undefined),
    S1 = S#state{clients = Clients},
    case terminal_client_exists(Name, Clients) orelse InFlight of
        true -> {ok, S1};
        false ->
            case launch_st_tmux_port(Name) of
                {ok, Port} ->
                    Deadline = erlang:monotonic_time(millisecond) + 5000,
                    {ok, S1#state{launching = maps:put(Name, {Port, Deadline}, Launching)}};
                Error -> {Error, S1}
            end
    end.

terminal_exited(Port, S = #state{launching = Launching}) ->
    S#state{launching = maps:map(fun(_, {P, Until}) ->
        case P =:= Port of true -> {undefined, Until}; false -> {P, Until} end
    end, Launching)}.

launch_st_tmux(Name) ->
    case launch_st_tmux_port(Name) of
        {ok, _Port} -> ok;
        Error -> Error
    end.

launch_st_tmux_port(Name0) ->
    Name = to_list(Name0),
    Opts = erm_tmux:options(),
    case erm_tmux:ready_environment(Opts) of
        {ok, Env} -> launch_terminal(Name, Opts#{environment => Env}, Env);
        Error -> Error
    end.

launch_terminal(Name, Opts, Env) ->
    case terminal_helper(Opts) of
        {ok, Helper} -> launch_terminal(Name, Opts, Env, Helper);
        Error -> Error
    end.

launch_terminal(Name, Opts, Env, Helper) ->
    Server = maps:get(outer_server, Opts),
    case tmux_py:start(Server, Name, Opts#{detached => true}) of
        {ok, Ctl} ->
            try
                TerminalOpts = Opts#{environment => Env,
                    terminal_path => Helper,
                    terminal_args => ["--exec-terminal", Name, "--",
                                      to_list(maps:get(terminal_path, Opts))] ++
                                     terminal_window_args(Name, Opts) ++
                                     maps:get(terminal_args, Opts)},
                case tmux_py:attach(Server, Name, TerminalOpts) of
                    {ok, Port} when is_port(Port) -> {ok, Port};
                    Error -> Error
                end
            after tmux_control:stop(Ctl) end;
        Error -> Error
    end.

terminal_helper(Opts) ->
    Path = case maps:find(terminal_helper_path, Opts) of
        {ok, Custom} -> to_list(Custom);
        error ->
            case code:priv_dir(erm) of
                {error, _} -> undefined;
                Priv -> filename:join([Priv, "herbstluftwm", "bin", "term.sh"])
            end
    end,
    case Path =/= undefined andalso filelib:is_regular(Path) of
        true -> {ok, Path};
        false -> {error, terminal_helper_unavailable}
    end.

terminal_window_args(Name, Opts) ->
    case filename:basename(to_list(maps:get(terminal_path, Opts))) of
        "xterm" -> ["-tn", "xterm-256color", "-fa", "Hack", "-fs", "12", "-T", Name,
                    "-name", Name, "-class", Name];
        "uxterm" -> ["-tn", "xterm-256color", "-fa", "Hack", "-fs", "12", "-T", Name,
                     "-name", Name, "-class", Name];
        _ -> ["-f", "Hack:size=12", "-T", Name, "-t", Name, "-c", Name, "-n", Name]
    end.

to_list(B) when is_binary(B) -> unicode:characters_to_list(B);
to_list(A) when is_atom(A) -> atom_to_list(A);
to_list(L) when is_list(L) -> L.

test() ->
    notify_dunst("test erm notification").

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

-ifdef(ERM_LOCATE_ISOLATED).
locate_reload_hook_test() ->
    true = register(erm_locate_watch, self()),
    try
        _ = accept_line(<<"tag_changed\t1\twork">>, #state{}),
        receive {'$gen_cast', reload} -> error(unexpected_reload) after 0 -> ok end,
        _ = accept_line(<<"reload">>, #state{}),
        receive {'$gen_cast', reload} -> ok after 100 -> error(missing_reload) end
    after unregister(erm_locate_watch) end.
-endif.

chunked_lines_test() ->
    {[], Buffer, false} = frame_chunk(<<"custom\tpart">>, <<>>, false),
    {[<<"custom\tpartial">>, <<"next">>], <<"tail">>, false} =
        frame_chunk(<<"ial\r\nnext\ntail">>, Buffer, false),
    ?assertEqual([<<"tail">>], finish_frame(<<"tail">>, false)).

oversized_line_drops_through_newline_test() ->
    {[], <<>>, true} = frame_chunk(binary:copy(<<"x">>, ?MAX_EVENT_BYTES + 1), <<>>, false),
    {[], <<>>, true} = frame_chunk(<<"fake_event">>, <<>>, true),
    ?assertEqual({[<<"real_event">>], <<>>, false},
                 frame_chunk(<<"suffix\nreal_event\n">>, <<>>, true)),
    ?assertEqual([], finish_frame(<<>>, true)).

oversized_complete_record_does_not_hide_next_test() ->
    Long = binary:copy(<<"x">>, ?MAX_EVENT_BYTES + 1),
    ?assertEqual({[<<"ok">>], <<>>, false},
                 frame_chunk(<<Long/binary, "\nok\n">>, <<>>, false)).

boundary_line_and_empty_eof_test() ->
    Full = binary:copy(<<"x">>, ?MAX_EVENT_BYTES),
    ?assertEqual({[Full], <<>>, false}, frame_chunk(<<"\n">>, Full, false)),
    ?assertEqual([], finish_frame(<<>>, false)).

stale_restart_and_exit_do_not_replace_process_test() ->
    S = #state{process_pid = self(), os_pid = 123, restart_timer = make_ref()},
    ?assertEqual({noreply, S}, handle_info({timeout, make_ref(), restart_monitor}, S)),
    ?assertEqual({noreply, S}, handle_info({'DOWN', make_ref(), process, self(), normal}, S)),
    ?assertEqual({noreply, S}, handle_info({stdout, 456, <<"old\n">>}, S)).

raw_event_preserved_for_legacy_subscribers_test() ->
    Line = "window_title_changed\t0x123\tTitle with spaces",
    {ok, Event} = parse_event(Line),
    ?assertEqual(Line, maps:get(raw, Event)),
    ?assertEqual("Title with spaces", maps:get(title, Event)).
-endif.
