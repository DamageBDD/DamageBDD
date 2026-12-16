%% Single-purpose HTTPS client for the Open Food Facts catalogue.
%% One GET, no redirects, cookies, credentials or shared connection state.
-module(erm_shop_catalogue_http).
-export([get/1, delta/1]).
-ifdef(ERM_SHOP_TEST_NODE).
-export([request/4]).
-endif.

get(<<"https://world.openfoodfacts.org/", Rest/binary>>) when byte_size(Rest) =< 16384 ->
    case re:run(Rest, <<"^[!-~]+\\z">>, [{capture, none}]) of
        match -> request("world.openfoodfacts.org", 443, <<"/", Rest/binary>>, fun public_key:cacerts_get/0);
        nomatch -> {error, invalid_catalogue_url}
    end;
get(_) -> {error, invalid_catalogue_url}.

%% Never interpret an index entry as a URL or an arbitrary path. The larger
%% response budget only applies to a pinned daily archive on the static host.
delta(Name) ->
    request("static.openfoodfacts.org", 443, {delta,Name}, fun public_key:cacerts_get/0).

request(Host, Port, Resource, Trust) ->
    case resource(Resource) of
        invalid -> {error,invalid_catalogue_url};
        Spec -> https(Host,Port,Spec,Trust)
    end.

resource({delta,<<"index.txt">>}) ->
    {<<"/data/delta/index.txt">>, "*/*", 65536, 25000};
resource({delta,<<"openfoodfacts_products_",Start:10/binary,"_",End:10/binary,".json.gz">> = Name})
        when Start < End ->
    case re:run(<<Start/binary,End/binary>>, <<"^[0-9]{20}\\z">>, [{capture,none}]) of
        match -> {<<"/data/delta/",Name/binary>>, "*/*", 67108864, 600000};
        nomatch -> invalid
    end;
resource(Target) when is_binary(Target) -> {Target, "application/json", 4194304, 25000};
resource(_) -> invalid.

https(Host, Port, {Target,Accept,Limit,Timeout}, Trust) ->
    try
        {ok, _} = application:ensure_all_started(ssl),
        TLS = [binary, {active, false}, {packet, http_bin}, {packet_size, 16384},
               {send_timeout, 3000}, {send_timeout_close, true}, {log_level, none},
               {verify, verify_peer}, {cacerts, Trust()}, {server_name_indication, Host},
               {customize_hostname_check,
                [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
        {ok, S} = ssl:connect(Host, Port, TLS, 8000),
        try
            Authority = case Port of 443 -> Host; _ -> [Host, ":", integer_to_list(Port)] end,
            ok = ssl:send(S, ["GET ", Target, " HTTP/1.1\r\nHost: ", Authority,
                 "\r\nAccept: ", Accept, "\r\nAccept-Encoding: identity\r\n",
                 "User-Agent: ERMShop/1.0 (https://damagebdd.com)\r\n",
                 "Connection: close\r\n\r\n"]),
            Deadline = erlang:monotonic_time(millisecond) + Timeout,
            {http_response, _, Code, _} = recv(S, 0, Deadline),
            response(S, Deadline, Code, headers(S, Deadline, 100, #{}), Limit)
        after
            ssl:close(S, 1000)
        end
    catch
        %% Never include exception details, URLs, headers or bodies in errors.
        _:_ -> {error, catalogue_http_failed}
    end.

recv(S, Length, Deadline) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    true = Left > 0,
    {ok, Data} = ssl:recv(S, Length, Left),
    Data.

headers(S, D, Left, Acc) when Left > 0 ->
    case recv(S, 0, D) of
        http_eoh -> Acc;
        {http_header, _, _, Name, Value} ->
            Key = string:lowercase(Name),
            Next = case lists:member(Key, [<<"content-length">>, <<"transfer-encoding">>,
                    <<"content-encoding">>, <<"retry-after">>]) of
                true ->
                    false = maps:is_key(Key, Acc),
                    Acc#{Key => string:trim(Value)};
                false -> Acc
            end,
            headers(S, D, Left - 1, Next)
    end.

response(S, D, 200, H, Limit) ->
    <<"identity">> = string:lowercase(maps:get(<<"content-encoding">>, H, <<"identity">>)),
    Body = case {maps:find(<<"content-length">>, H), maps:find(<<"transfer-encoding">>, H)} of
        {{ok, Len}, error} when byte_size(Len) =< 8 ->
            match = re:run(Len, <<"^[0-9]+\\z">>, [{capture, none}]),
            N = binary_to_integer(Len),
            true = N > 0 andalso N =< Limit,
            ok = ssl:setopts(S, [{packet, raw}]),
            recv(S, N, D);
        {error, {ok, Encoding}} ->
            <<"chunked">> = string:lowercase(Encoding),
            chunks(S, D, Limit, 32768, [])
    end,
    {ok, Body};
response(_, _, Code, #{<<"retry-after">> := Seconds}, _) when Code =:= 429; Code =:= 503 ->
    case re:run(Seconds, <<"^[0-9]{1,9}\\z">>, [{capture, none}]) of
        match -> {error, {retry_after, binary_to_integer(Seconds)}};
        _ -> {error, {http_status, Code}}
    end;
response(_, _, Code, _, _) -> {error, {http_status, Code}}.

%% Limit both total payload and framing work. Require a complete final chunk.
chunks(S, D, Remaining, Count, Acc) when Count > 0 ->
    ok = ssl:setopts(S, [{packet, line}, {packet_size, 1024}]),
    Line = recv(S, 0, D),
    {match, [Hex]} = re:run(Line, <<"^([0-9a-fA-F]{1,8})(;[^\\r\\n]*)?\\r\\n\\z">>,
                            [{capture, [1], binary}]),
    case binary_to_integer(Hex, 16) of
        0 ->
            <<"\r\n">> = recv(S, 0, D),
            iolist_to_binary(lists:reverse(Acc));
        N when N =< Remaining ->
            ok = ssl:setopts(S, [{packet, raw}]),
            <<Data:N/binary, "\r\n">> = recv(S, N + 2, D),
            chunks(S, D, Remaining - N, Count - 1, [Data | Acc])
    end.
