%% Desktop state for all the bars on one display. Keep process I/O off the
%% drawing path, with at most one snapshot and one queued refresh.
-module(erm_panel_hlwm).
-behaviour(gen_server).

-export([start_link/0, subscribe/0, use/2, getenv/1, command/1, frames/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([snapshot/1, select_args/2, event/1, run/3, idle/3]).
-endif.

-record(state, {command, subscribers = #{}, desktop, listener, worker, pending = false, select,
                recent = []}).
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
    try client_port(Path, Args, [stderr_to_stdout]) of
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
        {'EXIT', Port, _} -> error;
        stop_panel_command -> erm_dm_ops:stop_port(Port), exit(cancelled);
        {panel_command_owner_down, _, process, _, _} -> erm_dm_ops:stop_port(Port), exit(cancelled)
    after max(0, Left) -> erm_dm_ops:stop_port(Port), error
    end.

init(Command) ->
    process_flag(trap_exit, true),
    self() ! listen,
    erlang:send_after(?REPAIR_MS, self(), repair),
    {ok, #state{command = Command}}.

%% A direct live reload can leave the previous record in the server.
upgrade(S = #state{}) -> S;
upgrade(S) when is_record(S, state, 8) -> erlang:append_element(S, []).

handle_call(subscribe, {Pid, _}, State) ->
    S = #state{subscribers = Subs, desktop = Desktop} = upgrade(State),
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
    {noreply, select_tag(select_args(Index, Name), upgrade(S))};
handle_cast(_, S) -> {noreply, S}.

%% Before a live code load a click could be stored directly as argv, waiting
%% behind an in-flight desktop read. Dispatch it through the new path.
handle_info(Message, S) when not is_record(S, state) ->
    handle_info(Message, upgrade(S));
handle_info(Message, S = #state{select = Args}) when is_list(Args) ->
    handle_info(Message, select_tag(Args, S#state{select = undefined}));
handle_info(listen, S = #state{listener = undefined}) ->
    Owner = self(),
    Listener = spawn_monitor(fun() -> listen(Owner) end),
    {noreply, schedule(S#state{listener = Listener}, ?FRAME_MS)};
handle_info({event, Pid, refresh}, S = #state{listener = {Pid, _}}) ->
    {noreply, schedule(S, ?FRAME_MS)};
handle_info({event, Pid, {focus, Id}}, S = #state{listener = {Pid, _}, recent = Recent}) ->
    %% Keep every switch, including intermediate ones in a single frame.
    {noreply, schedule(S#state{recent = [Id | lists:delete(Id, Recent)]}, ?FRAME_MS)};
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
handle_info(refresh, S = #state{worker = undefined, select = undefined, command = Command,
                                recent = Recent}) ->
    Worker = command_worker(fun() -> exit({desktop, snapshot(Command, Recent)}) end),
    {noreply, S#state{worker = Worker, pending = false}};
handle_info({'DOWN', Ref, process, Pid, _}, S = #state{select = {Pid, Ref, Next}}) ->
    Idle = S#state{select = undefined},
    case Next of
        undefined -> {noreply, schedule(Idle, 0)};
        Args -> {noreply, select_tag(Args, Idle)}
    end;
handle_info({'DOWN', Ref, process, Pid, _}, S = #state{worker = {Pid, Ref, stale}}) ->
    {noreply, schedule(S#state{worker = undefined, pending = false}, 0)};
handle_info({'DOWN', Ref, process, Pid, Reason}, S = #state{worker = {Pid, Ref}}) ->
    %% A queued refresh can carry focus changes newer than this read.
    %% Only the last successful read in a burst may prune the history.
    Recent = case {S#state.pending, Reason} of
        {false, {desktop, [#{windows := Rows}|_]}} -> [Id || #{id := Id} <- Rows];
        _ -> S#state.recent
    end,
    Next = publish(Reason, S#state{worker = undefined, pending = false, recent = Recent}),
    case S#state.pending of
        false -> {noreply, Next};
        Delay -> {noreply, schedule(Next, Delay)}
    end;
handle_info({'DOWN', Ref, process, Pid, _}, S = #state{subscribers = Subs}) ->
    case maps:get(Pid, Subs, undefined) of
        Ref -> {noreply, S#state{subscribers = maps:remove(Pid, Subs)}};
        _ -> {noreply, S}
    end;
handle_info(_, S) -> {noreply, S}.

terminate(_, State) ->
    #state{listener = Listener, worker = Reader, select = Selection} = upgrade(State),
    %% Signal every port owner first, then wait within one shutdown budget.
    Children = [{element(1,Task), element(2,Task), Stop} || {Task,Stop} <-
                [{Listener,stop},{Reader,stop_panel_command},{Selection,stop_panel_command}],
                is_tuple(Task)],
    lists:foreach(fun({Pid,_,Stop}) -> Pid ! Stop end, Children),
    Deadline = erlang:monotonic_time(millisecond) + 4500,
    lists:foreach(fun({Child,Ref,_}) ->
        receive {'DOWN',Ref,process,Child,_} -> ok
        after max(0,Deadline-erlang:monotonic_time(millisecond)) -> ok end
    end, Children).

command_worker(Fun) ->
    Owner = self(),
    spawn_monitor(fun() ->
        monitor(process, Owner, [{tag, panel_command_owner_down}]),
        case is_process_alive(Owner) of true -> Fun(); false -> ok end
    end).

%% Send the user's action even if a desktop read is blocked. Serialize
%% commands so a slow earlier selection cannot undo the most recent click.
select_tag(Args, S = #state{select = {Pid, Ref, _}}) ->
    S#state{select = {Pid, Ref, Args}};
select_tag(Args, S = #state{command = Command, worker = Worker, pending = Pending}) ->
    {Pid, Ref} = command_worker(fun() -> Command(Args) end),
    case Pending of {Timer, _} -> erlang:cancel_timer(Timer); _ -> ok end,
    Previous = case Worker of
        {Reader, Monitor} ->
            Reader ! stop_panel_command,
            {Reader, Monitor, stale};
        _ -> Worker
    end,
    S#state{select = {Pid, Ref, undefined}, worker = Previous, pending = false}.

%% Selection completion requests a fresh snapshot. Discard superseded
%% timers and coalesce subsequent monitor and tag hooks for one frame.
schedule(S = #state{select = {_, _, _}}, _) -> S;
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
    Port = client_port(Path, Args, []),
    Identity = erm_dm_ops:port_identity(Port),
    erlang:send_after(?REPAIR_MS, self(), check_owner),
    try idle_loop(Owner, Port, <<>>)
    after erm_dm_ops:stop_port(Port, Identity) end.

client_port(Path, Args, Options) ->
    %% On Linux, cover abrupt VM death as well. setpriv execs in-place, so
    %% the port and the PID identity below still belong to herbstclient.
    {Exec, Argv} = case os:find_executable("setpriv") of
        false -> {Path, Args};
        Guard -> {Guard, ["--pdeathsig", "KILL", "--", Path | Args]}
    end,
    open_port({spawn_executable, Exec}, [binary, exit_status, {args, Argv} | Options]).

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
event(<<"erm_panel\tkdeconnect">>) -> kdeconnect;
event(<<"erm_panel\twifi">>) -> wifi;
event(<<"quit_panel">>) -> quit;
event(<<"reload">>) -> reload;
event(<<"tag_", _/binary>>) -> refresh;
event(<<"monitor", _/binary>>) -> refresh;
event(<<"focus_changed\t", Fields/binary>>) ->
    [Id | _] = binary:split(Fields, <<"\t">>),
    case valid_id(Id) of
        true -> {focus, binary:copy(Id)};
        false -> refresh
    end;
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

-ifdef(TEST).
snapshot(Command) -> snapshot(Command, []).
-endif.

snapshot(Command, Recent) ->
    case Command(["list_monitors"]) of
        {ok, Lines} ->
            case monitors(Lines) of
                [] -> error;
                Screens -> details(Command, Screens, Recent)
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

%% The same WM transaction supplies all bars, tags and managed clients.
%% Filter out the "focus" alias and put the actual focused XID first below.
%% A fresh delimiter lets titles contain tabs, newlines and em dashes.
details(Command, Screens, Recent) ->
    Boundary = binary:encode_hex(crypto:strong_rand_bytes(12)),
    Tags = lists:append([[",", "tag_status", integer_to_list(I), ",", "echo", Boundary]
                         || #{index := I} <- Screens]),
    Format = iolist_to_binary([["%{%c.",Field,"}",Boundary] ||
                                  Field <- ["winid","class","instance","tag","title"]]),
    %% An empty tag has no focus alias. Only read its ID when it exists.
    Clients = [",","foreach","C","clients.","--filter-name=focus",
               "get_attr","clients.focus.winid",",","echo",Boundary,
               ",","foreach","C","clients.","--filter-name=0x[0-9a-fA-F]+",
               "sprintf","ROW",Format,"C","C","C","C","C","echo","ROW"],
    case Command(["chain" | Tags] ++ Clients) of
        {ok, Bytes} ->
            case binary:split(Bytes, Boundary, [global]) of
                Parts when length(Parts) >= length(Screens) + 2 ->
                    {Rows, [Focus|Fields]} = lists:split(length(Screens), Parts),
                    desktops(Screens, Rows, windows(Fields, string:trim(Focus), Recent, []));
                _ -> error
            end;
        error -> error
    end.

%% Discard incomplete replies. Never display a partial count or retarget
%% an action when the identity at a record boundary is invalid.
valid_id(Id) ->
    re:run(Id, <<"^0x[0-9a-fA-F]{1,8}\\z">>, [{capture, none}]) =:= match.

%% Resolve history against the live snapshot once for all monitors. Closed
%% clients disappear and live labels remain independent of focus order.
windows([End], Focus, Recent, Acc) when End =:= <<"\n">>; End =:= <<>> ->
    Rows = lists:reverse(Acc),
    Live = maps:from_list([{Id, Row} || #{id := Id} = Row <- Rows]),
    Ids = lists:uniq([Focus | Recent] ++ [Id || #{id := Id} <- Rows]),
    [maps:get(Id, Live) || Id <- Ids, maps:is_key(Id, Live)];
windows([RawId, Class, Instance, Tag, Name | Tail], Focus, Recent, Acc) ->
    Id = string:trim(RawId),
    case valid_id(Id) of
        true ->
            App = case title(Class) of <<>> -> title(Instance); C -> C end,
            case lists:member(string:casefold(App),
                              [<<"erm_menu">>, <<"erm_panel">>, <<"rofi">>, <<"herbstluftwm">>]) of
                true -> windows(Tail, Focus, Recent, Acc);
                false ->
                    Label = case title(Name) of <<>> -> <<"Untitled">>; T -> T end,
                    Window = #{id => Id, title => Label, app => App,
                               tag => Tag, focused => Id =:= Focus},
                    windows(Tail, Focus, Recent, [Window | Acc])
            end;
        false -> error
    end;
windows(_, _, _, _) -> error.

desktops(_, _, error) -> error;
desktops(Screens, Rows, Windows) ->
    Title = case Windows of [#{focused := true, title := T}|_] -> T; _ -> <<>> end,
    Desktops = [(desktop(Screen, Row, Title))#{windows => Windows} ||
                   {Screen, Row} <- lists:zip(Screens, Rows)],
    %% A monitor can disappear between list_monitors and tag_status.
    case lists:any(fun(#{tags := Ts}) -> Ts =:= [] end, Desktops) of
        true -> error;
        false -> Desktops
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
