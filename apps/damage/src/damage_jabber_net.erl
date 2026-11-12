%% Narrow JSON transport, with server-controlled endpoints and binary JSON keys.
-module(damage_jabber_net).
-export([request/4, endpoint/1]).
request(Config, Method, Suffix, Json) ->
    try
        {Host, Port, Prefix, Transport} = endpoint(maps:get(base_url, Config)),
        Path = <<Prefix/binary, Suffix/binary>>,
        Headers0 = [{<<"content-type">>, <<"application/json">>},
                    {<<"accept">>, <<"application/json">>}],
        Headers = case maps:get(token_secret, Config, undefined) of
            undefined -> Headers0;
            Name ->
                {ok, Token} = secrets:retrieve_decrypt(Name),
                [{<<"authorization">>, <<"Bearer ", (damage_jabber:bin(Token))/binary>>} | Headers0]
        end,
        Body = case Json of undefined -> <<>>; _ -> jsx:encode(Json) end,
        Opts = #{transport => Transport, proxy => direct, decode => raw,
                 connect_timeout => 5000, timeout => maps:get(timeout, Config, 10000),
                 protocols => [http], close => true},
        case damage_gun:request(Method, Host, Port, Path, Headers, Body, Opts) of
            {ok, #{status := Status, body := Raw}} when byte_size(Raw) =< 2097152 ->
                Parsed = case Raw of <<>> -> <<>>; _ -> jsx:decode(Raw, [return_maps]) end,
                {ok, Status, Parsed};
            {ok, _} -> {error, response_too_large};
            {error, _} -> {error, transport_unknown}
        end
    catch _:_ -> {error, transport_unknown}
    end.
endpoint(URL) ->
    P = uri_string:parse(damage_jabber:bin(URL)),
    false = maps:is_key(userinfo, P),
    false = maps:is_key(query, P),
    false = maps:is_key(fragment, P),
    Host = maps:get(host, P),
    {Transport, DefaultPort} = case maps:get(scheme, P) of
        <<"https">> -> {tls, 443};
        <<"http">> when Host =:= <<"127.0.0.1">>; Host =:= <<"::1">> -> {tcp, 80}
    end,
    Prefix = string:trim(maps:get(path, P, <<>>), trailing, "/"),
    {Host, maps:get(port, P, DefaultPort), Prefix, Transport}.
