%% PinePhone client. Authorize the peer before sending a password.
%% No cookies, credentials file, caller-supplied identity or TCP fallback.
-module(erm_phone_bridge).
-export([role/0, request/1, main/0, connect/0, exchange/3]).
-ifdef(TEST).
-export([peer_matches/2]).
-endif.

-define(SOCKET, "/run/damage-erm/bridge.sock").
-define(MAX_FRAME, 65536).
-define(MAX_PASSWORD, 4096).

-spec role() -> owner | session.
role() ->
    case request(role) of
        {ok, #{<<"role">> := <<"owner">>}} -> owner;
        _ -> session
    end.

%% This is also the transport for the existing masked GTKGS unlock widget.
request(Operation) ->
    Previous = process_flag(sensitive, true),
    try
        case Operation of
            role -> call(#{<<"op">> => <<"role">>}, 1000);
            node_unlock_status -> call(#{<<"op">> => <<"node_unlock">>}, 5000);
            {node_unlock, Password} -> submit(<<"node_unlock">>, Password);
            {node_init, Password} -> submit(<<"node_init">>, Password);
            _ -> {error, unsupported_operation}
        end
    catch _:_ -> {error, unavailable}
    after process_flag(sensitive, Previous)
    end.

submit(_, <<>>) -> {error, password_required};
submit(Op, Pw) when is_binary(Pw), byte_size(Pw) =< ?MAX_PASSWORD ->
    call(#{<<"op">> => Op, <<"password">> => Pw}, 65000);
submit(_, _) -> {error, invalid_password}.

call(Request, Timeout) ->
    case connect() of
        {ok, Socket} ->
            try exchange(Socket, Request, Timeout)
            after gen_tcp:close(Socket)
            end;
        Error -> Error
    end.

-ifdef(TEST).
destination() -> application:get_env(erm, test_phone_peer, {?SOCKET, <<"damage">>}).
-else.
destination() -> {?SOCKET, <<"damage">>}.
-endif.

connect() ->
    {Path, Name} = destination(),
    Options = [{inet_backend, inet}, binary, {active, false}, {packet, 4},
               {packet_size, ?MAX_FRAME}, {send_timeout, 1000}, {send_timeout_close, true}],
    case gen_tcp:connect({local, Path}, 0, Options, 1000) of
        {ok, Socket} ->
            case peer_matches(Socket, Name) of
                true -> {ok, Socket};
                false -> gen_tcp:close(Socket), {error, untrusted_socket}
            end;
        _ -> {error, unavailable}
    end.

%% Linux SO_PEERCRED, struct ucred {pid_t pid, uid_t uid, gid_t gid}.
%% Check the connected socket, independent of path lookup or login environment.
peer_matches(Socket, ServerName) ->
    case inet:getopts(Socket, [{raw, 1, 17, 12}]) of
        {ok, [{raw, 1, 17, <<Pid:32/native-signed, Uid:32/native, _:32>>}]}
                when Pid > 0, Uid > 0 ->
            case file:read_file("/etc/passwd") of
                {ok, Data} ->
                    Id = integer_to_binary(Uid),
                    Matches = [{Name, Number} ||
                        Line <- binary:split(Data, <<"\n">>, [global]),
                        [Name, _, Number, _, _, _, _] <- [binary:split(Line, <<":">>, [global])],
                        Name =:= ServerName orelse Number =:= Id],
                    Matches =:= [{ServerName, Id}];
                _ -> false
            end;
        _ -> false
    end.

exchange(Socket, Request, Timeout) ->
    ok = gen_tcp:send(Socket, jsx:encode(Request#{<<"v">> => 1})),
    case gen_tcp:recv(Socket, 0, Timeout) of
        {ok, Frame} ->
            case jsx:decode(Frame, [return_maps]) of
                #{<<"v">> := 1, <<"ok">> := true, <<"result">> := Result}
                        when is_map(Result) -> {ok, Result};
                #{<<"v">> := 1, <<"ok">> := false, <<"error">> := Code} ->
                    {error, public_error(Code)};
                _ -> {error, invalid_response}
            end;
        {error, timeout} -> {error, timeout};
        _ -> {error, unavailable}
    end.

public_error(<<"uninitialized">>) -> uninitialized;
public_error(<<"already_initialized">>) -> already_initialized;
public_error(<<"invalid_password">>) -> invalid_password;
public_error(<<"password_required">>) -> password_required;
public_error(<<"forbidden">>) -> forbidden;
public_error(<<"busy">>) -> busy;
public_error(<<"rate_limited">>) -> rate_limited;
public_error(_) -> unavailable.

%% The wrapper confirms the password twice on a non-echoing terminal and
%% pipes one UTF-8 line. Do not strip intentional spaces or print raw errors.
main() ->
    process_flag(sensitive, true),
    Result = try
        ok = io:setopts(standard_io, [binary, {encoding, utf8}]),
        case io:get_line(standard_io, "") of
            Line when is_binary(Line), byte_size(Line) =< ?MAX_PASSWORD + 1 ->
                request({node_init, string:trim(Line, trailing, "\n")});
            eof -> {error, password_required};
            _ -> {error, invalid_password}
        end
    catch _:_ -> {error, unavailable}
    end,
    case Result of
        {ok, #{<<"state">> := <<"unlocked">>}} ->
            io:put_chars("Damage wallet initialized and unlocked.\n"),
            halt(0);
        _ ->
            io:put_chars(standard_error, [message(Result), "\n"]),
            halt(1)
    end.

message({error, forbidden}) -> "Only the configured phone owner can initialize the wallet.";
message({error, already_initialized}) -> "Wallet already exists. Use Unlock node in ERM.";
message({error, invalid_password}) ->
    "Use at least 8 characters with uppercase, lowercase, a digit and a special character.";
message({error, password_required}) -> "Enter a wallet password.";
message({error, untrusted_socket}) -> "The local service identity does not match the damage account.";
message({error, busy}) -> "Wallet setup is already in progress. Check the status in ERM.";
message({error, timeout}) -> "Setup timed out. Check the wallet status in ERM before retrying.";
message(_) -> "Could not confirm setup. Check the local Damage service and wallet status in ERM.".
