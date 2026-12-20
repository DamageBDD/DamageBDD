%% A private worker owns a single connected socket for the GTKGS dashboard.
%% Closing this process drops the connection. There is no bearer to persist.
-module(erm_phone_session).
-export([unlock/1, login/2, attach/1, refresh/1, close/1]).

unlock(Password) when is_binary(Password), byte_size(Password) > 0, byte_size(Password) =< 4096 ->
    start(#{<<"op">> => <<"dashboard_unlock">>, <<"password">> => Password});
unlock(_) -> {error, invalid_password}.

login(Email, Password) when is_binary(Email), byte_size(Email) > 0, byte_size(Email) =< 254,
                            is_binary(Password), byte_size(Password) > 0, byte_size(Password) =< 1024 ->
    start(#{<<"op">> => <<"dashboard_login">>, <<"email">> => Email, <<"password">> => Password});
login(_, _) -> {error, invalid_password}.

attach(Pid) -> call(Pid, attach, 2500).
refresh(Pid) -> call(Pid, refresh, 11000).
close(Pid) -> Pid ! logout, ok.

start(Request) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Result = try authenticate(Request) catch _:_ -> {error, unavailable} end,
        ready(Parent, Ref, Result)
    end),
    receive
        {Ref, Reply} -> demonitor(Mon, [flush]), Reply;
        {'DOWN', Mon, process, Pid, _} -> {error, unavailable}
    after 68000 ->
        exit(Pid, kill), demonitor(Mon, [flush]), {error, unavailable}
    end.

authenticate(Request) ->
    case erm_phone_bridge:connect() of
        {ok, S} ->
            case erm_phone_bridge:exchange(S, Request, 65000) of
                {ok, #{<<"role">> := Role, <<"address">> := <<"ak_", _/binary>>} = View}
                        when Role =:= <<"user">>; Role =:= <<"admin">> -> {connected, S, View};
                {ok, #{<<"state">> := <<"unlocked">>}} -> {ok, unlocked};
                {error, _} = Error -> Error;
                _ -> {error, unavailable}
            end;
        Error -> Error
    end.

ready(Parent, Ref, {connected, S, Snapshot}) ->
    case is_process_alive(Parent) andalso inet:setopts(S, [{active, once}]) =:= ok of
        true -> ok;
        false -> exit(normal)
    end,
    erlang:garbage_collect(),
    Parent ! {Ref, {ok, self(), Snapshot}},
    receive
        {attach, Owner, Id} ->
            Mon = monitor(process, Owner),
            Owner ! {Id, ok},
            loop(S, Mon);
        _ -> ok
    after 10000 -> ok
    end;
ready(Parent, Ref, Other) -> Parent ! {Ref, Other}, ok.

loop(S, Mon) ->
    receive
        {refresh, From, Id} ->
            Reply = try
                ok = inet:setopts(S, [{active, false}]),
                {ok, _} = Result = erm_phone_bridge:exchange(S, #{<<"op">> => <<"refresh">>}, 9500),
                ok = inet:setopts(S, [{active, once}]),
                Result
            catch _:_ -> {error, expired}
            end,
            From ! {Id, Reply},
            case Reply of {ok, _} -> loop(S, Mon); _ -> ok end;
        {'DOWN', Mon, process, _, _} -> ok;
        %% A closed link, unsolicited frame, logout or second attachment
        %% invalidates the session. Only an explicit password opens another.
        _ -> ok
    end.

call(Pid, Op, Timeout) ->
    Id = monitor(process, Pid),
    Pid ! {Op, self(), Id},
    receive
        {Id, Reply} -> demonitor(Id, [flush]), Reply;
        {'DOWN', Id, process, Pid, _} -> {error, expired}
    after Timeout ->
        demonitor(Id, [flush]), close(Pid), {error, unavailable}
    end.
