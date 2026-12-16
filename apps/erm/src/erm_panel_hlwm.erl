%% Desktop state for all the bars on one display. Keep process I/O off the
%% drawing path, with at most one snapshot and one queued refresh.
-module(erm_panel_hlwm).
-behaviour(gen_server).

-export([start_link/0, subscribe/0, use/2, getenv/1, command/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([snapshot/1, select_args/2, frames/2, event/1, run/3, idle/3]).
-endif.

-record(state, {command, subscribers = #{}, desktop, listener, worker, pending = false, select}).
-define(REPAIR_MS, 10000).
-define(FRAME_MS, 16).
-define(BACKGROUND_MS, 75).
-define(MAX_HOOK, 65536).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, fun ?MODULE:command/1, []).
subscribe() -> gen_server:call(?MODULE, subscribe).
use(Index, Name) when is_integer(Index), Index >= 0, is_binary(Name), Name /= <<>> ->
    gen_server:cast(?MODULE, {use, Index, Name}).

getenv(Key) -> command(["getenv", Key]).

command(Args) ->
    case os:find_executable("herbstclient") of
        false -> error;
        Path -> run(Path, ["-n" | Args], 2000)
    end.

run(Path, Args, Timeout) ->
    try open_port({spawn_executable, Path},
                  [binary, exit_status, stderr_to_stdout, {args, Args}]) of
        Port -> collect(Port, <<>>, erlang:monotonic_time(millisecond) + Timeout)
    catch error:_ -> error end.

collect(Port, Bytes, Deadline) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    receive
        {Port, {data, Part}} when byte_size(Bytes) + byte_size(Part) =< 1048576, Left > 0 ->
            collect(Port, <<Bytes/binary, Part/binary>>, Deadline);
        {Port, {data, _}} -> erm_dm_ops:stop_port(Port), error;
        {Port, {exit_status, 0}} -> {ok, Bytes};
        {Port, {exit_status, _}} -> error;
        {'EXIT', Port, _} -> error
    after max(0, Left) -> erm_dm_ops:stop_port(Port), error
    end.

init(Command) ->
    process_flag(trap_exit, true),
    self() ! listen,
    erlang:send_after(?REPAIR_MS, self(), repair),
    {ok, #state{command = Command}}.

handle_call(subscribe, {Pid, _}, S = #state{subscribers = Subs, desktop = Desktop}) ->
    case Desktop of
        undefined -> ok;
        _ -> Pid ! {panel_desktop, Desktop}
    end,
    case maps:is_key(Pid, Subs) of
        true -> {reply, ok, S};
        false -> {reply, ok, S#state{subscribers = Subs#{Pid => monitor(process, Pid)}}}
    end;
handle_call(_, _, S) -> {reply, error, S}.

handle_cast({use, Index, Name}, S) ->
    {noreply, schedule(S#state{select = select_args(Index, Name)}, 0)};
handle_cast(_, S) -> {noreply, S}.

handle_info(listen, S = #state{listener = undefined}) ->
    Owner = self(),
    Listener = spawn_monitor(fun() -> listen(Owner) end),
    {noreply, schedule(S#state{listener = Listener}, ?FRAME_MS)};
handle_info({event, Pid, refresh}, S = #state{listener = {Pid, _}}) ->
    {noreply, schedule(S, ?FRAME_MS)};
handle_info({event, Pid, background}, S = #state{listener = {Pid, _}}) ->
    {noreply, schedule(S, ?BACKGROUND_MS)};
handle_info({event, Pid, Hook}, S = #state{listener = {Pid, _}}) ->
    broadcast({panel_hook, Hook}, S),
    {noreply, S};
handle_info({'DOWN', Ref, process, Pid, Reason}, S = #state{listener = {Pid, Ref}}) ->
    %% The panel may have started before the WM accepted IPC connections.
    case {Reason, S#state.desktop} of
        {wm_exit, [_ | _]} -> broadcast({panel_hook, quit}, S);
        _ -> erlang:send_after(1000, self(), listen)
    end,
    {noreply, S#state{listener = undefined}};
handle_info(repair, S) ->
    erlang:send_after(?REPAIR_MS, self(), repair),
    {noreply, schedule(S, ?BACKGROUND_MS)};
handle_info({timeout, Timer, refresh}, S = #state{pending = {Timer, _}}) ->
    handle_info(refresh, S);
handle_info(refresh, S = #state{worker = undefined, select = Selection, command = Command}) ->
    Worker = spawn_monitor(fun() ->
        case Selection of undefined -> ok; Args -> Command(Args) end,
        exit({desktop, snapshot(Command)})
    end),
    {noreply, S#state{worker = Worker, pending = false, select = undefined}};
handle_info({'DOWN', Ref, process, Pid, Reason}, S = #state{worker = {Pid, Ref}}) ->
    Idle = S#state{worker = undefined, pending = false},
    %% Don't paint the old selection after the user has requested a new
    %% one. Ordinary title traffic must still allow snapshots to publish.
    case S#state.select of
        undefined ->
            Next = publish(Reason, Idle),
            case S#state.pending of
                false -> {noreply, Next};
                true -> {noreply, schedule(Next, ?FRAME_MS)};
                Delay -> {noreply, schedule(Next, Delay)}
            end;
        _ -> handle_info(refresh, Idle)
    end;
handle_info({'DOWN', Ref, process, Pid, _}, S = #state{subscribers = Subs}) ->
    case maps:get(Pid, Subs, undefined) of
        Ref -> {noreply, S#state{subscribers = maps:remove(Pid, Subs)}};
        _ -> {noreply, S}
    end;
handle_info(_, S) -> {noreply, S}.

terminate(_, #state{listener = {Pid, Ref}}) ->
    Pid ! stop,
    receive {'DOWN', Ref, process, Pid, _} -> ok after 4500 -> ok end;
terminate(_, _) -> ok.

%% Coalesce monitor and tag hooks for one frame. A click takes priority
%% over a queued background update. Ignore old timeouts using their refs.
schedule(S = #state{worker = undefined, pending = false}, Delay) ->
    S#state{pending = {erlang:start_timer(Delay, self(), refresh), Delay}};
schedule(S = #state{pending = {Timer, Wait}}, Delay) when Delay < Wait ->
    erlang:cancel_timer(Timer),
    schedule(S#state{pending = false}, Delay);
schedule(S = #state{worker = undefined}, _) -> S;
schedule(S = #state{pending = Pending}, Delay) ->
    %% Only one follow-up can be waiting while a query is in flight.
    case Pending of
        N when is_integer(N), N =< Delay -> S;
        _ -> S#state{pending = Delay}
    end.

publish({desktop, Desktop}, S) when is_list(Desktop), Desktop =/= S#state.desktop ->
    broadcast({panel_desktop, Desktop}, S),
    S#state{desktop = Desktop};
publish(_, S = #state{desktop = undefined}) -> publish({desktop, []}, S);
publish(_, S) -> S.

broadcast(Message, #state{subscribers = Subs}) ->
    maps:foreach(fun(Pid, _) -> Pid ! Message end, Subs).

%% Use the application's existing event source in the same VM. A standalone
%% panel needs its own port. Its owner watches the server even on a brutal kill.
listen(Owner) ->
    case whereis(hlwm_events) of
        Source when is_pid(Source) ->
            monitor(process, Owner),
            monitor(process, Source),
            ok = hlwm_events:subscribe(Source),
            shared(Owner, Source);
        undefined ->
            case os:find_executable("herbstclient") of
                false -> exit(unavailable);
                Path -> idle(Owner, Path, ["--idle", "--print0"])
            end
    end.

shared(Owner, Source) ->
    receive
        {hlwm_event, Source, #{raw := Raw}} ->
            forward(Owner, iolist_to_binary(Raw)),
            shared(Owner, Source);
        {'DOWN', _, process, _, _} -> ok;
        stop -> ok
    end.

idle(Owner, Path, Args) ->
    monitor(process, Owner),
    %% On Linux, cover abrupt VM death as well. setpriv execs in-place, so
    %% the port and the PID identity below still belong to herbstclient.
    {Exec, Argv} = case os:find_executable("setpriv") of
        false -> {Path, Args};
        Guard -> {Guard, ["--pdeathsig", "KILL", "--", Path | Args]}
    end,
    Port = open_port({spawn_executable, Exec}, [binary, exit_status, {args, Argv}]),
    Identity = erm_dm_ops:port_identity(Port),
    erlang:send_after(?REPAIR_MS, self(), check_owner),
    try idle_loop(Owner, Port, <<>>)
    after erm_dm_ops:stop_port(Port, Identity) end.

idle_loop(Owner, Port, Buffer) ->
    receive
        {Port, {data, Data}} ->
            {Lines, Next} = frames(Data, Buffer),
            lists:foreach(fun(Line) -> forward(Owner, Line) end, Lines),
            idle_loop(Owner, Port, Next);
        {Port, {exit_status, _}} -> exit(wm_exit);
        {'DOWN', _, process, Owner, _} -> ok;
        check_owner ->
            case whereis(hlwm_events) of
                undefined ->
                    erlang:send_after(?REPAIR_MS, self(), check_owner),
                    idle_loop(Owner, Port, Buffer);
                _ -> ok
            end;
        stop -> ok
    end.

%% --print0 keeps embedded tabs and newlines in window titles inside one
%% record. Drop a whole oversized record, including any hook-looking suffix.
frames(Data, Buffer) -> frames(Data, Buffer, []).
frames(Data, Buffer, Acc) ->
    case binary:split(Data, <<0>>) of
        [_] when Buffer =:= drop; byte_size(Buffer) + byte_size(Data) > ?MAX_HOOK ->
            {lists:reverse(Acc), drop};
        [_] -> {lists:reverse(Acc), <<Buffer/binary, Data/binary>>};
        [Part, Rest] when Buffer =:= drop; byte_size(Buffer) + byte_size(Part) > ?MAX_HOOK ->
            frames(Rest, <<>>, Acc);
        [Part, Rest] -> frames(Rest, <<>>, [<<Buffer/binary, Part/binary>> | Acc])
    end.

forward(Owner, Line) ->
    case event(Line) of
        ignore -> ok;
        Action -> Owner ! {event, self(), Action}
    end.

event(<<"erm_panel\tclock">>) -> clock;
event(<<"erm_panel\tactivity">>) -> activity;
event(<<"quit_panel">>) -> quit;
event(<<"reload">>) -> reload;
event(<<"tag_", _/binary>>) -> refresh;
event(<<"monitor", _/binary>>) -> refresh;
event(Line) ->
    case hd(binary:split(Line, <<"\t">>)) of
        <<"focus_changed">> -> refresh;
        <<"window_title_changed">> -> background;
        <<"urgent">> -> refresh;
        <<"geometry_changed">> -> background;
        _ -> ignore
    end.

%% Use argv throughout. The separator is interpreted by hlwm's 'and'
%% command, so even a tag named "," has to be passed as literal data.
select_args(Index, Name) ->
    Sep = case Name of <<",">> -> "."; _ -> "," end,
    ["and", Sep, "focus_monitor", integer_to_list(Index), Sep, "use", Name].

snapshot(Command) ->
    case Command(["list_monitors"]) of
        {ok, Lines} ->
            case monitors(Lines) of
                [] -> error;
                Screens -> details(Command, Screens)
            end;
        error -> error
    end.

monitors(Lines) ->
    Pattern = <<"^([0-9]{1,6}):\\s+([0-9]{1,6})x([0-9]{1,6})"
                "([+-][0-9]{1,6})([+-][0-9]{1,6})(?:\\s|$)">>,
    [#{index => Index, rect => {X, Y, W, H}} ||
        Line <- binary:split(Lines, <<"\n">>, [global]),
        {match, Fields} <- [re:run(Line, Pattern, [{capture, all_but_first, binary}])],
        [Index, W, H, X, Y] <- [lists:map(fun binary_to_integer/1, Fields)],
        W > 0, H > 0, X >= 0, Y >= 0].

%% Query every monitor and the focused title in one roundtrip. A unique
%% boundary separates replies without assuming anything about title text.
details(Command, Screens) ->
    Boundary = binary:encode_hex(term_to_binary(make_ref())),
    Tags = lists:append([[",", "tag_status", integer_to_list(I), ",", "echo", Boundary]
                         || #{index := I} <- Screens]),
    case Command(["chain" | Tags] ++ [",", "try", "get_attr", "clients.focus.title"]) of
        {ok, Bytes} ->
            case binary:split(Bytes, Boundary, [global]) of
                Parts when length(Parts) =:= length(Screens) + 1 ->
                    {Rows, [Raw]} = lists:split(length(Screens), Parts),
                    Title = title(Raw),
                    Desktops = [desktop(Screen, Row, Title) || {Screen, Row} <- lists:zip(Screens, Rows)],
                    %% A monitor can disappear between list_monitors and
                    %% tag_status. Keep the last complete row until retry.
                    case lists:any(fun(#{tags := Ts}) -> Ts =:= [] end, Desktops) of
                        true -> error;
                        false -> Desktops
                    end;
                _ -> error
            end;
        error -> error
    end.

desktop(Screen, Row, Title) ->
    Tags = [{Mark, Name} || <<Mark, Name/binary>> <-
                binary:split(string:trim(Row, both, "\r\n"), <<"\t">>, [global]),
                Name =/= <<>>, lists:member(Mark, "#+:!.-%")],
    Focused = lists:keymember($#, 1, Tags),
    Screen#{tags => Tags, focused => Focused,
            title => case Focused of true -> Title; false -> <<>> end}.

title(Raw) ->
    Text = case unicode:characters_to_binary(Raw) of
        {_, Valid, _} -> Valid;
        Valid -> Valid
    end,
    Words = binary:split(Text, [<<"\t">>, <<"\r">>, <<"\n">>, <<" ">>], [global, trim_all]),
    string:slice(iolist_to_binary(lists:join(<<" ">>, Words)), 0, 512).
