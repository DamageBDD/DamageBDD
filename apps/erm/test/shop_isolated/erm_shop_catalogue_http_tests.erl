-module(erm_shop_catalogue_http_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(TARGET, <<"/api/v2/search?stores_tags=woolworths&page=1">>).

origin_test() ->
    lists:foreach(fun(Url) ->
        ?assertEqual({error, invalid_catalogue_url}, erm_shop_catalogue_http:get(Url))
    end, [<<"http://world.openfoodfacts.org/">>, <<"https://world.openfoodfacts.org.evil.test/path">>,
          <<"https://world.openfoodfacts.org@localhost/path">>,
          <<"https://world.openfoodfacts.org:444/feed">>, <<"https://world.openfoodfacts.org/path\r\nX: 0">>]).

-ifdef(ERM_SHOP_TEST_NODE).
transport_test_() ->
    {timeout, 20, fun() ->
        {ok, _} = application:ensure_all_started(ssl),
        Chain = certificate("localhost"),
        Fixed = <<"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}">>,
        ?assertEqual({ok, <<"{}">>}, exchange(Chain, Fixed)),
        ?assertEqual({error, catalogue_http_failed}, exchange(certificate("other.test"), Fixed)),
        Chunks = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        ?assertEqual({ok, <<"{\"ok\":true}">>},
            exchange(Chain, [Chunks,"6\r\n{\"ok\":\r\n5\r\ntrue}\r\n0\r\n\r\n"])),
        Large = binary:copy(<<"a">>, 65536),
        ?assertEqual({ok, Large},
            exchange(Chain, [Chunks, "10000\r\n", Large, "\r\n0\r\n\r\n"])),
        ?assertEqual({error, {retry_after, 77}},
            exchange(Chain, "HTTP/1.1 429 Slow down\r\nRetry-After: 77\r\n\r\n")),
        ?assertEqual({error, {http_status, 302}},
            exchange(Chain, "HTTP/1.1 302 Found\r\nLocation: /other\r\n\r\n")),
        lists:foreach(fun(Bad) ->
            ?assertEqual({error, catalogue_http_failed}, exchange(Chain, Bad))
        end, ["HTTP/1.1 200 OK\r\nContent-Length: 4194305\r\n\r\n",
              "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}",
              "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n{}",
              "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n{}",
              [Chunks,"400001\r\n"], [Chunks,"2\r\n{}\r\n"]])
    end}.

certificate(Name) ->
    SAN = #'Extension'{extnID = ?'id-ce-subjectAltName', critical = false,
                       extnValue = [{dNSName, Name}]},
    Opts = [{key, {namedCurve, secp256r1}}, {digest, sha256}],
    public_key:pkix_test_data(#{root => Opts, intermediates => [],
                                peer => [{extensions, [SAN]} | Opts]}).

exchange(Chain, Response) ->
    {ok, Listener} = ssl:listen(0, [{ip, {127,0,0,1}}, {active, false}, binary,
                                    {packet, http_bin}, {log_level, none} | Chain]),
    {ok, {_, Port}} = ssl:sockname(Listener),
    Pid = spawn_link(fun() ->
        {ok, Transport} = ssl:transport_accept(Listener, 3000),
        case ssl:handshake(Transport, 3000) of
            {ok, S} ->
                {ok, {http_request, 'GET', {abs_path, ?TARGET}, _}} = ssl:recv(S, 0, 2000),
                #{<<"User-Agent">> := <<"ERMShop/1.0 (https://damagebdd.com)">>,
                  <<"Accept-Encoding">> := <<"identity">>} = headers(S, #{}),
                ok = ssl:send(S, Response),
                ssl:close(S);
            {error, _} -> ok
        end
    end),
    try
        erm_shop_catalogue_http:request("localhost", Port, ?TARGET,
            fun() -> proplists:get_value(cacerts, Chain) end)
    after
        unlink(Pid), exit(Pid, kill), ssl:close(Listener)
    end.

headers(S, Acc) ->
    case ssl:recv(S, 0, 2000) of
        {ok, http_eoh} -> Acc;
        {ok, {http_header, _, _, Name, Value}} -> headers(S, Acc#{Name => Value})
    end.
-endif.
