%% Own the keys and the X screen saver for exactly one managed phone display.
%% Only the authenticated VM reads settings. Neither button can directly
%% authorize logout or shutdown.
-module(erm_phone_power).
-behaviour(gen_server).

-export([ensure_started/1, start_link/1, settings/0, save/1, action/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(DEFAULTS, #{short_press => screen_off, long_press => menu, hold_ms => 800, timeout => 15}).
-record(state, {role, config, port, dpms, key = idle, blank = false, woke}).

ensure_started(Role) ->
    Sup = case Role of session -> erm_sup; greeter -> erm_dm_sup end,
    Spec = #{id => ?MODULE, start => {?MODULE, start_link, [Role]}},
    case supervisor:start_child(Sup, Spec) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok;
        {error, Why} -> logger:warning("Phone controls unavailable: ~p", [Why])
    end.

start_link(Role) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Role, []).
settings() -> gen_server:call(?MODULE, settings).
save(Config) -> gen_server:call(?MODULE, {save, Config}).
action(Action) -> gen_server:call(?MODULE, {action, Action}, 10000).

init(Role) ->
    process_flag(trap_exit, true),
    Config = case Role of session -> load(); greeter -> ?DEFAULTS end,
    self() ! display,
    self() ! keys,
    {ok, #state{role = Role, config = Config}}.

handle_call(settings, _, S) ->
    {reply, S#state.config, S};
handle_call({save, Config}, _, #state{role = session} = S) ->
    case valid(Config) of
        false -> {reply, {error, invalid_settings}, S};
        true ->
            case persist(Config, S) of
                ok -> {reply, ok, S#state{config = Config}};
                Error -> {reply, Error, S}
            end
    end;
handle_call({action, screen_off}, _, S) ->
    {Result, Next} = sleep(S),
    {reply, Result, Next};
handle_call({action, logout}, _, #state{role = session} = S) ->
    %% The session host treats the WM exiting as logout.
    {reply, run("herbstclient", ["quit"]), S};
handle_call({action, Action}, _, S) when Action =:= poweroff; Action =:= reboot ->
    %% Respect logind authorization and other sessions' inhibitors.
    case can_show(S) of
        true -> {reply, run("systemctl", ["--no-ask-password", "--no-block", atom_to_list(Action)]), S};
        false -> {reply, {error, busy}, S}
    end;
handle_call(_, _, S) -> {reply, {error, forbidden}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(display, #state{dpms = undefined, config = Config} = S) ->
    Owner = self(),
    Opts = #{screensaver_timeout => maps:get(timeout, Config), dpms_on_saver => off,
             poll_ms => 100, on_start_delay => 0,
             on_start => fun() -> Owner ! blank, ok end,
             on_stop => fun() -> Owner ! awake, ok end},
    case erm_dpms:start_link(Opts) of
        {ok, Pid} ->
            %% Let the saver drive DPMS, including the "Never" setting.
            %% The saver can still blank outputs without the DPMS extension.
            _ = erm_dpms:set_dpms_timeouts(0, 0, 0),
            {noreply, S#state{dpms = Pid}};
        {error, Why} -> retry(display, Why, S)
    end;
handle_info(keys, #state{port = undefined} = S) ->
    Path = filename:join(code:priv_dir(erm), "erm_phone_keys"),
    try open_port({spawn_executable, Path}, [binary, exit_status, {line, 64}]) of
        P -> {noreply, S#state{port = P}}
    catch error:Why -> retry(keys, Why, S) end;
handle_info({Port, {data, {eol, Line}}}, #state{port = Port} = S) when is_port(Port) ->
    {noreply, key(Line, S)};
handle_info({timeout, Ref, hold}, #state{key = Ref} = S) when is_reference(Ref) ->
    {noreply, press(long_press, S#state{key = held})};
handle_info(blank, S) ->
    erm_phone_power_ui:close(),
    {noreply, S#state{blank = true}};
handle_info(awake, S) ->
    {noreply, S#state{blank = false, woke = erlang:monotonic_time(millisecond)}};
handle_info({Port, {exit_status, Why}}, #state{port = Port} = S) when is_port(Port) ->
    lost_keys(Why, S);
handle_info({'EXIT', Port, Why}, #state{port = Port} = S) when is_port(Port) ->
    lost_keys(Why, S);
handle_info({'EXIT', Pid, Why}, #state{dpms = Pid} = S) when is_pid(Pid) ->
    retry(display, Why, S#state{dpms = undefined, blank = false});
handle_info(_, S) -> {noreply, S}.

terminate(_, #state{port = Port, dpms = Pid, key = Key}) ->
    cancel(Key),
    try port_close(Port) catch error:badarg -> ok end,
    try gen_server:stop(Pid, normal, 2000) catch exit:_ -> ok end,
    ok.

retry(What, Why, S) ->
    logger:warning("Phone ~p unavailable (~p), retrying", [What, Why]),
    erlang:send_after(5000, self(), What),
    {noreply, S}.

lost_keys(Why, S) ->
    cancel(S#state.key),
    retry(keys, Why, S#state{port = undefined, key = idle}).

cancel(Ref) when is_reference(Ref) -> erlang:cancel_timer(Ref);
cancel(_) -> ok.

%% X can wake the panel just before delivering the key. Consume the whole
%% waking press in either event order, even if it stays down past the timer.
key(<<"down">>, #state{key = idle, blank = Blank, woke = Woke, config = Config} = S) ->
    case Blank orelse (is_integer(Woke) andalso erlang:monotonic_time(millisecond) - Woke < 200) of
        true ->
            _ = display(S, fun erm_dpms:wake/0),
            S#state{key = held, blank = false, woke = undefined};
        false ->
            S#state{key = erlang:start_timer(maps:get(hold_ms, Config), self(), hold)}
    end;
key(<<"up">>, #state{key = Ref} = S) when is_reference(Ref) ->
    cancel(Ref),
    press(short_press, S#state{key = idle});
key(<<"up">>, S) -> S#state{key = idle};
key(<<"volume-up">>, #state{role = session} = S) -> volume("+"), S;
key(<<"volume-down">>, #state{role = session} = S) -> volume("-"), S;
key(_, S) -> S.

press(Key, #state{config = Config, role = Role} = S) ->
    case maps:get(Key, Config) of
        screen_off -> element(2, sleep(S));
        menu ->
            case can_show(S) of
                true -> erm_phone_power_ui:show(menu, Role);
                false -> ok
            end,
            S;
        ignore -> S
    end.

can_show(#state{role = session}) -> true;
can_show(#state{role = greeter}) ->
    try erm_dm_auth:status() of #{phase := idle} -> true; _ -> false
    catch exit:_ -> false end.

sleep(S) ->
    case display(S, fun erm_dpms:sleep/0) of
        ok -> {ok, S#state{blank = true}};
        Error -> {Error, S}
    end.

display(#state{dpms = undefined}, _) -> {error, no_display};
display(_, Fun) ->
    try Fun() catch exit:_ -> {error, no_display} end.

volume(Sign) ->
    spawn(fun() ->
        case os:find_executable("wpctl") of
            false -> run("pactl", ["set-sink-volume", "@DEFAULT_SINK@", Sign ++ "5%"]);
            _ -> run("wpctl", ["set-volume", "-l", "1.0", "@DEFAULT_AUDIO_SINK@", "5%" ++ Sign])
        end
    end).

run(Name, Args) ->
    case erm_dm_ops:run(Name, Args, 5000) of
        {ok, _} -> ok;
        Error -> Error
    end.

valid(#{short_press := Short, long_press := Long, timeout := Sec, hold_ms := Hold} = Config) ->
    map_size(Config) =:= 4 andalso
    lists:all(fun(A) -> lists:member(A, [screen_off, menu, ignore]) end, [Short, Long]) andalso
    lists:member(Sec, [0, 15, 30, 60, 120, 300, 600]) andalso
    lists:member(Hold, [500, 800, 1200, 1500]);
valid(_) -> false.

path() ->
    Dir = case os:getenv("XDG_CONFIG_HOME") of
        [$/ | _] = Absolute -> Absolute;
        _ -> filename:join(os:getenv("HOME"), ".config")
    end,
    filename:join([Dir, "erm", "phone-power.json"]).

load() ->
    try
        {ok, Bin} = file:read_file(path()),
        true = byte_size(Bin) =< 1024,
        #{<<"short_press">> := Short, <<"long_press">> := Long,
          <<"timeout">> := Sec, <<"hold_ms">> := Hold} = Json = json:decode(Bin),
        4 = map_size(Json),
        Config = #{short_press => binary_to_existing_atom(Short),
                   long_press => binary_to_existing_atom(Long), timeout => Sec, hold_ms => Hold},
        true = valid(Config),
        Config
    catch _:_ -> ?DEFAULTS end.

persist(Config, #state{config = Old} = S) ->
    Path = path(),
    Temp = Path ++ "." ++ os:getpid() ++ "." ++ integer_to_list(erlang:unique_integer([positive])),
    case filelib:ensure_dir(Path) of
        ok ->
            case file:write_file(Temp, [json:encode(Config), "\n"], [exclusive]) of
                ok ->
                    try
                        ok = file:change_mode(Temp, 8#600),
                        Set = fun(C) -> erm_dpms:set_screensaver_timeout(maps:get(timeout, C)) end,
                        ok = display(S, fun() -> Set(Config) end),
                        case file:rename(Temp, Path) of
                            ok -> ok;
                            Error -> _ = display(S, fun() -> Set(Old) end), Error
                        end
                    catch error:{badmatch, Error0} -> Error0
                    after file:delete(Temp) end;
                Error -> Error
            end;
        Error -> Error
    end.
