%% Optional CLNRest transport for the separate erm_user VM. The merchant
%% supplies a dedicated, restricted rune. Never expose a general RPC entry.
-module(erm_shop_rest).
-include_lib("kernel/include/file.hrl").
-export([getinfo/0, list_invoices_by_label/1, decode_invoice/1, create_invoice/4]).

-define(LOOPBACK, {127,0,0,1}).

getinfo() ->
    post("getinfo", #{}).

list_invoices_by_label(<<"erm-shop-", _/binary>> = Label) ->
    post("listinvoices", #{label => Label});
list_invoices_by_label(_) -> {error, invalid_label}.

decode_invoice(Bolt) when is_binary(Bolt), byte_size(Bolt) =< 8192 ->
    post("decode", #{string => Bolt});
decode_invoice(_) -> {error, invalid_invoice}.

create_invoice(Amount, Memo, Expiry, <<"erm-shop-", _/binary>> = Label)
        when is_integer(Amount), Amount > 0, is_binary(Memo),
             is_integer(Expiry), Expiry > 0 ->
    post("invoice", #{amount_msat => Amount, description => Memo,
                      expiry => Expiry, label => Label});
create_invoice(_, _, _, _) -> {error, invalid_invoice}.

post(Method, Params) ->
    Previous = process_flag(sensitive, true),
    try
        #{rest := C} = application:get_env(erm, shop, #{}),
        Port = maps:get(port, C, 3010),
        true = is_integer(Port) andalso Port >= 1 andalso Port =< 65535,
        Host = unicode:characters_to_list(maps:get(host, C, "localhost")),
        %% Always connect by IP. OTP checks the configured DNS name if SNI
        %% is set, or the IP SAN against the address tuple otherwise.
        SNI = case Host of
            "localhost" -> [{server_name_indication, Host}];
            "127.0.0.1" -> []
        end,
        {ok, #file_info{uid = Uid}} = file:read_file_info("/proc/self"),
        CA = checked_file(maps:get(ca_file, C), ca, Uid),
        RuneFile = checked_file(maps:get(rune_file, C), rune, Uid),
        {ok, Raw} = file:read_file(RuneFile),
        Rune = string:trim(Raw),
        true = byte_size(Rune) >= 40 andalso byte_size(Rune) =< 8192,
        match = re:run(Rune, <<"^[A-Za-z0-9_-]+={0,2}$">>, [{capture, none}]),
        TLS = [{verify, verify_peer}, {cacertfile, CA}, {log_level, none},
               {active, false}, binary, {packet, http_bin}, {packet_size, 8192},
               {send_timeout, 1500}, {send_timeout_close, true} | SNI],
        {ok, _} = application:ensure_all_started(ssl),
        {ok, Socket} = ssl:connect(?LOOPBACK, Port, TLS, 2000),
        try
            Body = json:encode(Params),
            ok = ssl:send(Socket, ["POST /v1/", Method, " HTTP/1.0\r\nHost: ",
                Host, ":", integer_to_list(Port), "\r\nRune: ", Rune,
                "\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: ",
                integer_to_list(iolist_size(Body)), "\r\n\r\n", Body]),
            Deadline = erlang:monotonic_time(millisecond) + 5000,
            {http_response, _, 200, _} = recv(Socket, 0, Deadline),
            Size = headers(Socket, Deadline, 64, undefined),
            ok = ssl:setopts(Socket, [{packet, raw}]),
            select(Method, json:decode(recv(Socket, Size, Deadline)))
        after
            ssl:close(Socket)
        end
    catch
        %% Transport errors can include headers, server bodies and filenames.
        _:_ -> {error, rest_unavailable}
    after
        process_flag(sensitive, Previous)
    end.

%% One fixed-size JSON response. No proxy, redirect, retry or credential-bearing
%% HTTP session shared with unrelated ERM apps. Reject ambiguous framing.
headers(S, Deadline, Left, Size) when Left > 0 ->
    case recv(S, 0, Deadline) of
        {http_header, _, 'Content-Length', _, Len} when Size =:= undefined ->
            true = byte_size(Len) =< 6,
            headers(S, Deadline, Left - 1, binary_to_integer(Len));
        {http_header, _, Name, _, _} when Name =/= 'Content-Length',
                                          Name =/= 'Transfer-Encoding' ->
            headers(S, Deadline, Left - 1, Size);
        http_eoh when is_integer(Size), Size > 0, Size =< 65536 -> Size
    end.

recv(Socket, Size, Deadline) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    true = Remaining > 0,
    {ok, Data} = ssl:recv(Socket, Size, Remaining),
    Data.

%% In particular, paid listinvoices replies can include a preimage.
select("getinfo", M) -> maps:with([<<"id">>, <<"network">>], M);
select("decode", M) ->
    maps:with([<<"type">>, <<"valid">>, <<"currency">>, <<"payee">>, <<"amount_msat">>,
               <<"payment_hash">>, <<"created_at">>, <<"expiry">>, <<"description">>], M);
select("listinvoices", #{<<"invoices">> := List}) when is_list(List) ->
    #{<<"invoices">> => [select("invoice", I) || I <- List]};
select("invoice", M) ->
    maps:with([<<"label">>, <<"bolt11">>, <<"payment_hash">>, <<"expires_at">>,
               <<"amount_msat">>, <<"amount_received_msat">>, <<"status">>, <<"paid_at">>], M).

checked_file(Path0, Kind, Uid) ->
    Path = unicode:characters_to_list(Path0),
    absolute = filename:pathtype(Path),
    false = lists:member("..", filename:split(Path)),
    ok = trusted_dir(filename:dirname(Path), Uid),
    {ok, #file_info{type = regular, uid = Owner, mode = Mode, size = Size}} =
        file:read_link_info(Path),
    case Kind of
        ca when (Owner =:= 0 orelse Owner =:= Uid), Mode band 8#022 =:= 0 -> Path;
        rune when Owner =:= Uid, Mode band 8#077 =:= 0, Size =< 8194 -> Path
    end.

trusted_dir("/", _) -> ok;
trusted_dir(Dir, Uid) ->
    ok = trusted_dir(filename:dirname(Dir), Uid),
    {ok, #file_info{type = directory, uid = Owner, mode = Mode}} = file:read_link_info(Dir),
    true = (Owner =:= Uid orelse Owner =:= 0) andalso
           (Mode band 8#022 =:= 0 orelse Mode band 8#1000 =/= 0),
    ok.
