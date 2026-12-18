%% One optional supervisor child owns the per-user watcher port. No GTK
%% window, network listener or Damage service is required for background work.
-module(erm_locate_watch).
-behaviour(gen_server).
-export([start_link/0, sync/1, status/0, configure/1, reload/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

session() ->
    DM = application:get_env(erm, display_manager, #{}),
    Mode = case DM of
        M when is_map(M) -> maps:get(mode, M, disabled);
        L when is_list(L) -> proplists:get_value(mode, L, disabled);
        _ -> invalid
    end,
    Mode =:= disabled andalso application:get_env(erm, enabled, true) =:= true
        andalso not persistent_term:get({erm, damage_dev_shell}, false)
        andalso (is_pid(whereis(erm_cli_server)) orelse os:getenv("ERM_USER_SERVICE") =:= "1"
            orelse lists:any(fun(K) -> os:getenv(K, "") =/= "" end,
                             ["DISPLAY","WAYLAND_DISPLAY","MIR_SOCKET"])).

%% A retry for an unrelated optional service must not trigger another scan.
sync(Trigger) ->
    case {session(), whereis(erm_sup), whereis(?MODULE)} of
        {_, undefined, _} -> {error, erm_not_started};
        {false, _, undefined} -> ok;
        {false, Sup, _} ->
            _ = supervisor:terminate_child(Sup, ?MODULE),
            _ = supervisor:delete_child(Sup, ?MODULE),
            ok;
        {true, _, Pid} when is_pid(Pid) ->
            case Trigger of manual -> gen_server:cast(Pid, reload); _ -> ok end,
            {ok, Pid};
        {true, Sup, _} ->
            Spec = #{id => ?MODULE, start => {?MODULE, start_link, []},
                     restart => permanent, shutdown => 4000, type => worker, modules => [?MODULE]},
            case supervisor:start_child(Sup, Spec) of
                {error, {already_started, P}} -> {ok, P};
                {error, already_present} -> supervisor:restart_child(Sup, ?MODULE);
                Result -> Result
            end
    end.

status() ->
    case call(status) of
        {error, _} -> (erm_locate_schedule:defaults())#{state => stopped, last_scan => undefined};
        Reply -> Reply
    end.
reload() -> call(reload).
configure(Config) -> call({configure, Config}).

call(Request) ->
    try gen_server:call(?MODULE, Request, 3000)
    catch
        exit:{timeout, _} -> {error, timeout};
        exit:_ -> {error, not_started}
    end.

init([]) ->
    process_flag(trap_exit, true),
    process_flag(sensitive, true),
    self() ! bootstrap,
    {ok, #{config => erm_locate_schedule:defaults(), state => starting, port => undefined,
           timer => undefined, retry_ms => 1000, last_error => undefined,
           last_scan => undefined, reason => undefined, count => 0, errors => 0, scans => 0}}.

handle_call(status, _, S) ->
    Public = maps:without([config, port, timer, retry_ms], S),
    {reply, maps:merge(maps:get(config, S), Public), S};
handle_call({configure, New}, _, S) ->
    case erm_locate_schedule:save(New) of
        ok -> {reply, ok, activate(New, S)};
        Error -> {reply, Error, S}
    end;
handle_call(reload, _, S) ->
    {Reply, Next} = read_settings(S),
    {reply, Reply, Next};
handle_call(_, _, S) -> {reply, {error, invalid_request}, S}.

handle_cast(reload, S) ->
    {_, Next} = read_settings(S),
    {noreply, Next};
handle_cast(_, S) -> {noreply, S}.

handle_info(bootstrap, S) ->
    {_, Next} = read_settings(S),
    {noreply, Next};
handle_info({Port, {data, {eol, Line}}}, #{port := Port} = S) when is_port(Port) ->
    %% Only aggregate protocol records are retained. Ignore stderr and paths.
    Event = try json:decode(Line) catch error:_ -> invalid end,
    {noreply, event(Event, S)};
handle_info({Port, {exit_status, Status}}, #{port := Port} = S) when is_port(Port) ->
    {noreply, closed(Status, S)};
handle_info({'EXIT', Port, _}, #{port := Port} = S) when is_port(Port) ->
    {noreply, closed(port_closed, S)};
handle_info({timeout, Ref, retry}, #{timer := Ref} = S) ->
    {noreply, launch(S#{timer := undefined})};
handle_info({timeout, Ref, start_timeout}, #{timer := Ref} = S) ->
    {noreply, retry(start_timeout, close(S))};
handle_info({timeout, Ref, stop_timeout}, #{timer := Ref} = S) ->
    {noreply, launch(close(S))};
handle_info(_, S) -> {noreply, S}.

read_settings(S) ->
    case erm_locate_schedule:load() of
        {ok, C} -> {ok, activate(C, S)};
        {error, Reason} = E ->
            %% Malformed edits never replace an active configuration. At boot
            %% invalid preferences must not silently enable the watcher.
            State = case maps:get(port, S) of
                undefined -> (cancel(S))#{state := error};
                _ -> S
            end,
            {E, State#{last_error := Reason}}
    end.

activate(C, #{state := stopping} = S) -> S#{config := C};
activate(#{enabled := true} = C, #{config := C, port := Port, state := running} = S)
  when is_port(Port) ->
    case send(Port, <<"reload\n">>) of
        true -> S#{last_error := undefined};
        false -> retry(port_busy, close(S))
    end;
activate(C, #{port := undefined} = S) ->
    launch((cancel(S))#{config := C, retry_ms := 1000});
activate(C, #{port := Port} = S) ->
    %% Wait asynchronously for the previous lock owner to exit first.
    _ = send(Port, <<"stop\n">>),
    timer(stop_timeout, 2000, S#{state := stopping, config := C, retry_ms := 1000}).

launch(#{config := #{enabled := false}} = S) ->
    S#{state := disabled, last_error := undefined};
launch(#{config := #{interval := N, rescan_at := Clock}} = S) ->
    case session() of
        false -> S#{state := stopped, last_error := not_desktop};
        true ->
            try ecai_locate:open_watch(N, Clock) of
                {ok, P} -> timer(start_timeout, 15000, S#{port := P, state := starting});
                {error, Why} -> retry(Why, S)
            catch error:_ -> retry(helper_unavailable, S) end
    end.

send(Port, Cmd) ->
    try erlang:port_command(Port, Cmd, [nosuspend]) catch error:badarg -> false end.

event(#{<<"event">> := <<"ready">>}, #{state := starting} = S) ->
    (cancel(S))#{state := running, last_error := undefined};
event(#{<<"event">> := <<"scan">>, <<"reason">> := Reason, <<"count">> := N,
        <<"errors">> := Errors}, #{state := running} = S)
  when is_integer(N), N >= 0, is_integer(Errors), Errors >= 0, is_binary(Reason) ->
    case lists:member(Reason, [<<"startup">>, <<"event">>, <<"interval">>,
                               <<"daily">>, <<"reload">>, <<"roots">>]) of
        true -> S#{last_scan := erlang:system_time(second), reason := Reason,
                   count := N, errors := Errors, scans := maps:get(scans, S) + 1, retry_ms := 1000};
        false -> S
    end;
event(_, S) -> S.

closed(_, #{state := stopping} = S) -> launch(close(S));
closed(75, S) -> timer(retry, 10000, (close(S))#{state := external, last_error := already_watching});
closed(Status, S) -> retry({watch_exit, Status}, close(S)).

retry(Reason, #{retry_ms := Wait} = S) ->
    timer(retry, Wait, S#{state := retrying, last_error := Reason, retry_ms := min(60000, Wait * 2)}).

timer(Kind, Delay, S) ->
    (cancel(S))#{timer := erlang:start_timer(Delay, self(), Kind)}.
cancel(#{timer := undefined} = S) -> S;
cancel(#{timer := Ref} = S) ->
    _ = erlang:cancel_timer(Ref),
    S#{timer := undefined}.

close(S) ->
    case maps:get(port, S) of
        undefined -> ok;
        Port ->
            %% An exit notification can arrive after the port has closed.
            try erlang:port_close(Port) catch error:badarg -> ok end
    end,
    (cancel(S))#{port := undefined}.

terminate(_, S) ->
    case maps:get(port, S) of
        undefined -> ok;
        Port ->
            _ = send(Port, <<"stop\n">>),
            receive {Port, {exit_status, _}} -> ok; {'EXIT', Port, _} -> ok
            after 1500 -> ok end
    end,
    _ = close(S),
    ok.

code_change(_, S, _) ->
    self() ! bootstrap,
    {ok, S}.
