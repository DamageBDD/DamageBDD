%% Read-only HTTPS for Open Food Facts and a configured WooCommerce store.
%% One GET, no redirects, cookies, credentials or shared connection state.
-module(erm_shop_catalogue_http).
-export([get/1, delta/1, woocommerce/2]).
-ifdef(ERM_SHOP_TEST_NODE).
-export([request/4, public_address/1, https/5, resource/1]).
-endif.

-define(PAGINATION,[<<"x-wp-total">>, <<"x-wp-totalpages">>]).

woocommerce(URL, Page) ->
    case erm_shop_woocommerce:endpoint(URL, Page) of
        {ok, Host, Target} ->
            https(Host, 443, resource(Target), fun public_key:cacerts_get/0, woocommerce);
        Error -> Error
    end.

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
        Spec -> https(Host,Port,Spec,Trust,off)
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

https(Host, Port, {Target,Accept,Limit,Timeout}, Trust, Route) ->
    try
        {ok, _} = application:ensure_all_started(ssl),
        TLS = [binary, {active, false}, {packet, http_bin}, {packet_size, 16384},
               {send_timeout, 3000}, {send_timeout_close, true}, {log_level, none},
               {verify, verify_peer}, {cacerts, Trust()}, {server_name_indication, Host},
               {customize_hostname_check,
                [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
        {ok, S} = case application:get_env(erm,shop_catalogue_proxy,direct) of
            direct -> connect(Route,Host,Port,TLS);
            Proxy -> tunnel(Proxy,Host,Port,TLS)
        end,
        try
            Authority = case Port of 443 -> Host; _ -> [Host, ":", integer_to_list(Port)] end,
            ok = ssl:send(S, ["GET ", Target, " HTTP/1.1\r\nHost: ", Authority,
                 "\r\nAccept: ", Accept, "\r\nAccept-Encoding: identity\r\n",
                 "User-Agent: ERMShop/1.0 (https://damagebdd.com)\r\n",
                 "Connection: close\r\n\r\n"]),
            Deadline = erlang:monotonic_time(millisecond) + Timeout,
            {http_response, _, Code, _} = recv(S, 0, Deadline),
            Headers = headers(S, Deadline, 100, #{}),
            case response(S, Deadline, Code, Headers, Limit) of
                {ok, Body} when Route =/= off -> {ok, Body, maps:with(?PAGINATION,Headers)};
                Reply -> Reply
            end
        after
            ssl:close(S, 1000)
        end
    catch
        %% Never include exception details, URLs, headers or bodies in errors.
        throw:proxy_failed -> {error, catalogue_proxy_failed};
        throw:unresolved -> {error, catalogue_dns_failed};
        _:_ -> {error, catalogue_http_failed}
    end.

%% An operator may opt into a trusted HTTP CONNECT proxy on networks
%% where public addresses cannot be resolved locally. Only the proxy
%% handles DNS in this case. TLS still authenticates the store itself.
tunnel(Proxy,Host,443,TLS) ->
    try
        #{scheme := <<"http">>,host := H,path := Path} = U =
            uri_string:parse(unicode:characters_to_binary(Proxy)),
        true = (Path =:= <<>> orelse Path =:= <<"/">>) andalso byte_size(H) > 0,
        0 = map_size(maps:without([scheme,host,path,port],U)),
        P = maps:get(port,U,80),
        true = is_integer(P) andalso P > 0 andalso P =< 65535,
        {ok,S} = gen_tcp:connect(binary_to_list(H),P,
            [binary,{packet,http_bin},{packet_size,8192},{active,false},{send_timeout,3000}],5000),
        try
            ok = gen_tcp:send(S,["CONNECT ",Host,":443 HTTP/1.1\r\nHost: ",Host,":443\r\n\r\n"]),
            {ok,{http_response,_,200,_}} = gen_tcp:recv(S,0,8000),
            ok = tunnel_headers(S,erlang:monotonic_time(millisecond)+3000,32),
            ok = inet:setopts(S,[{packet,raw}]),
            {ok,Secure} = ssl:connect(S,TLS,8000),
            %% A TLS upgrade inherits the raw TCP packet mode on OTP 27.
            ok = ssl:setopts(Secure,[binary,{active,false},{packet,http_bin},{packet_size,16384}]),
            {ok,Secure}
        catch _:_ -> gen_tcp:close(S),throw(proxy_failed) end
    catch _:_ -> throw(proxy_failed) end.

tunnel_headers(S,Deadline,N) when N > 0 ->
    Left = Deadline-erlang:monotonic_time(millisecond),
    true = Left > 0,
    case gen_tcp:recv(S,0,Left) of
        {ok,http_eoh} -> ok;
        {ok,{http_header,_,_,_,_}} -> tunnel_headers(S,Deadline,N-1)
    end.

%% Resolve each family once, then connect to the vetted address tuple. The
%% original DNS name is still used for SNI, peer verification and HTTP Host.
connect(off,Host,Port,TLS) -> ssl:connect(Host,Port,TLS,8000);
connect(woocommerce,Host,Port,TLS) ->
    Addresses = lists:flatmap(fun(Family) ->
        case inet:getaddrs(Host,Family,3000) of
            {ok,IPs} -> lists:sublist(lists:filter(fun public_address/1,IPs),1);
            _ -> []
        end
    end,[inet,inet6]),
    case Addresses of
        [] -> throw(unresolved);
        _ -> connect(Addresses,Host,Port,TLS)
    end;
connect([],_,_,_) -> {error,unavailable};
connect([IP|Rest],Host,Port,TLS) ->
    Family = case tuple_size(IP) of 4 -> inet; 8 -> inet6 end,
    case ssl:connect(IP,Port,[Family|TLS],4000) of
        {ok,_} = Result -> Result;
        {error,_} -> connect(Rest,Host,Port,TLS)
    end.

%% Exclude special-purpose IPv4 networks and allow native IPv6 global
%% unicast only, excluding transition protocols and documentation ranges.
public_address({A,_,_,_}) when A =:= 0; A =:= 10; A =:= 127; A >= 224 -> false;
public_address({100,B,_,_}) when B >= 64, B =< 127 -> false;
public_address({168,63,129,16}) -> false;
public_address({169,254,_,_}) -> false;
public_address({172,B,_,_}) when B >= 16, B =< 31 -> false;
public_address({192,0,C,_}) when C =:= 0; C =:= 2 -> false;
public_address({192,88,99,_}) -> false;
public_address({192,168,_,_}) -> false;
public_address({198,B,_,_}) when B =:= 18; B =:= 19 -> false;
public_address({198,51,100,_}) -> false;
public_address({203,0,113,_}) -> false;
public_address({_,_,_,_}) -> true;
public_address({16#2001,B,_,_,_,_,_,_}) when B < 16#200; B =:= 16#db8 -> false;
public_address({16#2002,_,_,_,_,_,_,_}) -> false;
public_address({16#3fff,B,_,_,_,_,_,_}) when B < 16#1000 -> false;
public_address({A,_,_,_,_,_,_,_}) -> A >= 16#2000 andalso A < 16#4000;
public_address(_) -> false.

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
                    <<"content-encoding">>, <<"retry-after">> | ?PAGINATION]) of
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
