%% One bus connection for the panel. Only this process performs socket I/O.
%% It owns one authenticated connection and exits when the owner or bus goes
%% away. The owner chooses whether to reconnect and re-register its objects.
-module(erm_panel_dbus).
-behaviour(gen_server).

-export([open_link/1, open_system_link/1, call/8, reply/4, error_reply/4, signal/6]).
-export([init/1, handle_continue/2, handle_cast/2, handle_call/3, handle_info/2, terminate/2]).

-define(BUS, <<"org.freedesktop.DBus">>).
-define(TIMEOUT, 3000).
-record(state, {owner, ref, socket, ready = false, serial = 1, buffer = <<>>, pending = #{}}).

open_link(Owner) -> gen_server:start_link(?MODULE, Owner, []).
open_system_link(Owner) -> gen_server:start_link(?MODULE, {system,Owner}, []).

%% The bus sends {dbus_reply, Tag, {ok, Args} | {error, Reason}} to Owner.
call(Pid, Dest, Path, Interface, Member, Sig, Args, Tag) ->
    gen_server:cast(Pid, {send, method(Dest, Path, Interface, Member, Sig, Args), {request, Tag}}).

method(Dest, Path, Interface, Member, Sig, Args) ->
    %% NO_AUTO_START prevents stale notifier entries from launching services.
    #{type => call, flags => 2, destination => iolist_to_binary(Dest), path => Path,
      interface => Interface, member => Member, signature => Sig, args => Args}.

reply(Pid, Msg, Sig, Args) ->
    respond(Pid, Msg, #{type => return, signature => Sig, args => Args}).

error_reply(Pid, Msg, Name, Text) ->
    respond(Pid, Msg, #{type => error, error_name => Name, signature => <<"s">>, args => [Text]}).

respond(_, #{flags := F}, _) when F band 1 =:= 1 -> ok;
respond(Pid, #{sender := Sender, serial := Serial}, Response) ->
    gen_server:cast(Pid, {send, Response#{destination => Sender, reply_serial => Serial, flags => 1}, none}).

signal(Pid, Path, Interface, Member, Sig, Args) ->
    gen_server:cast(Pid, {send, #{type => signal, flags => 1, path => Path,
                                 interface => Interface, member => Member,
                                 signature => Sig, args => Args}, none}).

init({system,Owner}) ->
    process_flag(sensitive,true),
    {ok, #state{owner = Owner, ref = monitor(process, Owner)}, {continue, system}};
init(Owner) ->
    {ok, #state{owner = Owner, ref = monitor(process, Owner)}, {continue, session}}.

handle_continue(Bus, S) ->
    %% The NetworkManager connection must never follow a session bus address.
    Result = case Bus of
        system -> unix("/run/dbus/system_bus_socket");
        session -> connect()
    end,
    case Result of
        {ok, Socket} ->
            Hello = method(?BUS, <<"/org/freedesktop/DBus">>, ?BUS, <<"Hello">>, <<>>, []),
            send(Hello, hello, S#state{socket = Socket});
        error -> {stop, normal, S}
    end.

handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast({send, Msg, Tag}, S = #state{ready = true}) -> send(Msg, Tag, S);
handle_cast({send, _, Tag}, S) -> fail(Tag, unavailable, S);
handle_cast(_, S) -> {noreply, S}.

send(_, Tag = {request, _}, S) when map_size(S#state.pending) >= 256 -> fail(Tag, busy, S);
send(Msg, Tag, S = #state{serial = Serial, socket = Socket, pending = Pending}) ->
    try erm_panel_dbus_wire:encode(Msg#{serial => Serial}) of
        Bytes ->
            case gen_tcp:send(Socket, Bytes) of
                ok ->
                    P = case Tag of
                        none -> Pending;
                        _ ->
                            Timer = erlang:start_timer(?TIMEOUT, self(), Serial),
                            Pending#{Serial => {Timer, Tag, maps:get(destination, Msg)}}
                    end,
                    {noreply, S#state{serial = (Serial rem 16#ffffffff) + 1, pending = P}};
                {error, _} -> {stop, normal, S}
            end
    catch error:_ -> fail(Tag, bad_call, S)
    end.

fail(hello, _, S) -> {stop, normal, S};
fail(none, _, S) -> {noreply, S};
fail({request, Tag}, Why, S) ->
    S#state.owner ! {dbus_reply, Tag, {error, Why}},
    {noreply, S}.

handle_info({tcp, Socket, Chunk}, S = #state{socket = Socket, buffer = Old}) ->
    case drain(<<Old/binary, Chunk/binary>>, S) of
        {noreply, _} = Result ->
            case inet:setopts(Socket, [{active, once}]) of
                ok -> Result;
                _ -> {stop, normal, S}
            end;
        Stop -> Stop
    end;
handle_info({timeout, Ref, Serial}, S = #state{pending = Pending}) ->
    case maps:get(Serial, Pending, none) of
        {Ref, Tag, _} -> fail(Tag, timeout, S#state{pending = maps:remove(Serial, Pending)});
        _ -> {noreply, S}
    end;
handle_info({tcp_closed, Socket}, S = #state{socket = Socket}) -> {stop, normal, S};
handle_info({tcp_error, Socket, _}, S = #state{socket = Socket}) -> {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, S = #state{ref = Ref}) -> {stop, normal, S};
handle_info(_, S) -> {noreply, S}.

drain(Bytes, S) ->
    case erm_panel_dbus_wire:next(Bytes) of
        more -> {noreply, S#state{buffer = Bytes}};
        invalid -> {stop, normal, S};
        {skip, Tail} -> drain(Tail, S);
        {ok, Msg, Tail} ->
            case dispatch(Msg, S) of
                {noreply, S1} -> drain(Tail, S1);
                Stop -> Stop
            end
    end.

dispatch(#{type := K, sender := From, reply_serial := N, args := Args} = Msg,
         S = #state{pending = Pending}) when K =:= return; K =:= error ->
    case maps:get(N, Pending, none) of
        {Timer, Tag, Dest} ->
            case expected_sender(From, Dest) of
                false -> {noreply, S};
                true ->
                    erlang:cancel_timer(Timer),
                    S1 = S#state{pending = maps:remove(N, Pending)},
                    case {K, Tag, Args} of
                        {return, hello, [<<$:, _/binary>> = Name]} ->
                            S#state.owner ! {dbus_ready, self(), Name},
                            {noreply, S1#state{ready = true}};
                        {return, {request, Token}, _} ->
                            S#state.owner ! {dbus_reply, Token, {ok, Args}},
                            {noreply, S1};
                        _ -> fail(Tag, {maps:get(error_name, Msg, <<>>), Args}, S1)
                    end
            end;
        none -> {noreply, S}
    end;
dispatch(#{type := K, sender := _, path := _, member := _} = Msg, S = #state{ready = true})
  when K =:= call; K =:= signal ->
    S#state.owner ! {dbus, self(), maps:merge(#{interface => <<>>}, Msg)},
    {noreply, S};
dispatch(_, S) -> {noreply, S}.

expected_sender(?BUS, _) -> true;
expected_sender(From, <<$:, _/binary>> = Dest) -> From =:= Dest;
expected_sender(_, ?BUS) -> false;
expected_sender(_, _) -> true.

terminate(_, #state{socket = undefined}) -> ok;
terminate(_, #state{socket = Socket}) -> gen_tcp:close(Socket).

%% Use the exact session bus address. No autolaunch, shell or system bus fallback.
connect() ->
    case os:getenv("DBUS_SESSION_BUS_ADDRESS") of
        false ->
            case os:getenv("XDG_RUNTIME_DIR") of
                [$/|_] = Runtime -> unix(filename:join(Runtime, "bus"));
                _ -> error
            end;
        Value ->
            Addresses = binary:split(list_to_binary(Value), <<";">>, [global]),
            connect(lists:sublist(Addresses, 4))
    end.

connect([]) -> error;
connect([Address|Rest]) ->
    Result = try
        [Type, Data] = binary:split(Address, <<":">>),
        Options = maps:from_list([list_to_tuple(binary:split(Pair, <<"=">>)) ||
                                  Pair <- binary:split(Data, <<",">>, [global])]),
        endpoint(Type, Options)
    catch error:_ -> error
    end,
    case Result of error -> connect(Rest); _ -> Result end.

endpoint(<<"unix">>, #{<<"path">> := Path}) ->
    case uri_string:percent_decode(Path) of <<$/, _/binary>> = P -> unix(P); _ -> error end;
endpoint(<<"unix">>, #{<<"abstract">> := Path}) ->
    unix(<<0, (uri_string:percent_decode(Path))/binary>>);
endpoint(Type, Options) -> other_endpoint(Type, Options).

unix(Path) ->
    open({local, Path}, 0, fun(Socket) ->
        ok = gen_tcp:send(Socket, [0, "AUTH EXTERNAL ", hex(uid()), "\r\n"])
    end).

uid() ->
    {ok, Status} = file:read_file("/proc/self/status"),
    {match, [Id]} = re:run(Status, <<"(?m)^Uid:[ \t]+[0-9]+[ \t]+([0-9]+)">>, [{capture, [1], binary}]),
    Id.

hex(Bin) -> binary:encode_hex(Bin, lowercase).

open(Host, Port, Auth) ->
    Opts = [binary, {active, false}, {packet, line}, {packet_size, 8192},
            {send_timeout, ?TIMEOUT}, {send_timeout_close, true}],
    case gen_tcp:connect(Host, Port, Opts, ?TIMEOUT) of
        {ok, Socket} ->
            try
                ok = Auth(Socket),
                {ok, <<"OK ", _/binary>>} = gen_tcp:recv(Socket, 0, ?TIMEOUT),
                ok = gen_tcp:send(Socket, "BEGIN\r\n"),
                ok = inet:setopts(Socket, [{packet, raw}, {packet_size, 0},
                                           {buffer, 65536}, {active, once}]),
                {ok, Socket}
            catch
                _:_ -> gen_tcp:close(Socket), error
            end;
        _ -> error
    end.

-ifdef(TEST).
%% The isolated integration rig may disallow AF_UNIX. Only TEST builds on a
%% private loopback test bus can use the cookie mechanism.
-include_lib("kernel/include/file.hrl").
other_endpoint(<<"tcp">>, #{<<"host">> := <<"127.0.0.1">>, <<"port">> := Port}) ->
    "1" = os:getenv("ERM_PANEL_TEST_SESSION"),
    open({127,0,0,1}, binary_to_integer(Port), fun cookie_auth/1);
other_endpoint(_, _) -> error.

cookie_auth(Socket) ->
    Id = uid(),
    {ok, Accounts} = file:read_file("/etc/passwd"),
    [User|_] = [U || Line <- binary:split(Accounts, <<"\n">>, [global]),
                    [U, _, N|_] <- [binary:split(Line, <<":">>, [global])], N =:= Id],
    ok = gen_tcp:send(Socket, [0, "AUTH DBUS_COOKIE_SHA1 ", hex(User), "\r\n"]),
    {ok, <<"DATA ", Data/binary>>} = gen_tcp:recv(Socket, 0, ?TIMEOUT),
    [Context, Index, Challenge] = binary:split(binary:decode_hex(string:trim(Data)), <<" ">>, [global]),
    match = re:run(Context, <<"^[A-Za-z0-9_-]+$">>, [{capture,none}]),
    Dir = filename:join(os:getenv("HOME"), ".dbus-keyrings"),
    UID = binary_to_integer(Id),
    {ok, #file_info{type = directory, uid = UID, mode = Mode}} = file:read_link_info(Dir),
    0 = Mode band 8#077,
    File = filename:join(Dir, Context),
    {ok, #file_info{type = regular, uid = UID}} = file:read_link_info(File),
    {ok, Rows} = file:read_file(File),
    [Cookie] = [C || Row <- binary:split(Rows, <<"\n">>, [global]),
                     [I, _, C] <- [binary:split(Row, <<" ">>, [global])], I =:= Index],
    Random = hex(crypto:strong_rand_bytes(16)),
    Sum = hex(crypto:hash(sha, [Challenge, ":", Random, ":", Cookie])),
    gen_tcp:send(Socket, ["DATA ", hex(<<Random/binary, " ", Sum/binary>>), "\r\n"]).
-else.
other_endpoint(_, _) -> error.
-endif.
