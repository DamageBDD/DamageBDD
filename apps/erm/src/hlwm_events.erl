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

-export([start_link/1, get_or_start/1]).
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
    port = undefined,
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
        undefined ->
            case gen_server:start({local, ?MODULE}, ?MODULE, [Context], []) of
                {ok, Pid} -> Pid;
                {error, {already_started, Pid}} -> Pid;
                Error -> Error
            end;
        Pid ->
            Pid
    end.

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

start_link(Context) ->
    case lookup_monitor() of
        Existing when is_pid(Existing) -> link(Existing), {ok, Existing};
        undefined ->
            case gen_server:start_link({local, ?MODULE}, ?MODULE, [Context], []) of
                {error, {already_started, Pid}} -> link(Pid), {ok, Pid};
                Result -> Result
            end
    end.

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
handle_info({Port, {data, {eol, Line}}}, S0 = #state{port = Port}) ->
    case parse_event(Line) of
        {ok, Evt} ->
            S1 = update_client_cache(Evt, S0),
            S2 = maybe_start_pending_windows(S1),
            S3 = push_event(Evt, S2),
            broadcast(Evt, S3),
            {noreply, S3};
        _ ->
            {noreply, S0}
    end;
handle_info({Port, {exit_status, Status}}, State = #state{port = Port}) ->
    {noreply, monitor_down({exit_status, Status}, State)};
handle_info({'EXIT', Port, Reason}, State = #state{port = Port}) ->
    {noreply, monitor_down({port_exit, Reason}, State)};
handle_info(restart_monitor, State = #state{port = undefined}) ->
    {noreply, start_monitor(State#state{restart_timer = undefined})};
handle_info(restart_monitor, State) ->
    {noreply, State#state{restart_timer = undefined}};
handle_info(start_pending_windows, State) ->
    {noreply, maybe_start_pending_windows(State#state{pending_timer = undefined})};
handle_info({Port, {exit_status, _}}, State) when is_port(Port) ->
    {noreply, terminal_exited(Port, State)};
handle_info({'EXIT', Port, _}, State) when is_port(Port) ->
    {noreply, terminal_exited(Port, State)};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(Reason, #state{port = Port, restart_timer = Timer, pending_timer = PendingTimer}) ->
    cancel_timer(Timer),
    cancel_timer(PendingTimer),
    safe_port_close(Port),
    ?LOG_INFO("hlwm_events terminating ~p", [Reason]),
    ok.
code_change(_V, S, _E) -> {ok, S}.

start_monitor(State) ->
    cancel_timer(State#state.restart_timer),
    case os:find_executable("herbstclient") of
        false ->
            schedule_monitor_restart(herbstclient_not_found, State);
        Executable ->
            try
                open_port(
                    {spawn_executable, Executable},
                    [
                        {args, ["--idle"]},
                        {line, 1024},
                        exit_status,
                        use_stdio,
                        stderr_to_stdout
                    ]
                )
            of
                Port ->
                    ?LOG_INFO("hlwm event monitor started with ~ts", [Executable]),
                    State#state{port = Port, restart_timer = undefined}
            catch
                Class:Reason:Stacktrace ->
                    schedule_monitor_restart(
                        {open_port_failed, Class, Reason, Stacktrace},
                        State
                    )
            end
    end.

monitor_down(Reason, State = #state{port = Port}) ->
    safe_port_close(Port),
    schedule_monitor_restart(Reason, State#state{port = undefined}).

schedule_monitor_restart(Reason, State) ->
    cancel_timer(State#state.restart_timer),
    ?LOG_WARNING("hlwm event monitor unavailable: ~p; retrying in ~B ms", [
        Reason, ?PORT_RETRY_MS
    ]),
    Timer = erlang:send_after(?PORT_RETRY_MS, self(), restart_monitor),
    State#state{port = undefined, restart_timer = Timer}.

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
    case whereis(?MODULE) of
        Pid when is_pid(Pid) -> Pid;
        undefined -> lookup_gproc_monitor()
    end.

lookup_gproc_monitor() ->
    try gproc:where({n, l, {hlwm_events, monitor}}) of
        Pid when is_pid(Pid) -> Pid;
        _ -> undefined
    catch
        _:_ -> undefined
    end.

safe_port_close(Port) when is_port(Port) ->
    try erlang:port_close(Port) of
        _ -> ok
    catch
        error:badarg -> ok
    end;
safe_port_close(_Port) ->
    ok.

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

broadcast(Evt, #state{hooks = Hooks}) ->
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
            {ok, #{type => "focus_changed", win_id => WinIdStr}};
        ["window_title_changed", WinIdStr | Rest] ->
            Title = string:trim(string:join(Rest, " "), both, "\""),
            {ok, #{type => "window_title_changed", win_id => WinIdStr, title => Title}};
        ["tag_changed", Index, Name] ->
            {ok, #{type => "tag_changed", index => Index, name => Name}};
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
