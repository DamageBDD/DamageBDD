-module(erm_shop_catalogue_http_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(TARGET, <<"/api/v2/search?stores_tags=woolworths&page=1">>).
-define(ARCHIVE, <<"openfoodfacts_products_1797317257_1797403872.json.gz">>).

delta_name_test() ->
    Bad = [undefined, "index.txt", <<"../index.txt">>, <<"index.txt\r\nX: 0">>,
           <<"https://evil.test/index.txt">>, <<?ARCHIVE/binary,"?q=1">>,
           <<"openfoodfacts_products_179731725/_1797403872.json.gz">>,
           <<"openfoodfacts_products_1797317257_179740387x.json.gz">>,
           <<"openfoodfacts_products_1797403872_1797317257.json.gz">>,
           <<"openfoodfacts_products_1797317257_1797403872.json.gz\n">>],
    [?assertEqual({error,invalid_catalogue_url},erm_shop_catalogue_http:delta(Name)) || Name <- Bad].

origin_test() ->
    lists:foreach(fun(Url) ->
        ?assertEqual({error, invalid_catalogue_url}, erm_shop_catalogue_http:get(Url))
    end, [<<"http://world.openfoodfacts.org/">>, <<"https://world.openfoodfacts.org.evil.test/path">>,
          <<"https://world.openfoodfacts.org@localhost/path">>,
          <<"https://world.openfoodfacts.org:444/feed">>, <<"https://world.openfoodfacts.org/path\r\nX: 0">>]).

-ifdef(ERM_SHOP_TEST_NODE).
public_address_test() ->
    Blocked = ["0.0.0.0","10.1.2.3","100.64.0.1","100.127.255.255","127.1.2.3",
               "168.63.129.16","169.254.169.254","172.16.0.1","172.31.255.255",
               "192.0.0.4","192.0.2.1","192.88.99.1","192.168.0.1","198.18.1.1",
               "198.19.1.1","198.51.100.2","203.0.113.2","224.0.0.1","255.255.255.255",
               "::","::1","::ffff:127.0.0.1","fc00::1","fd00:ec2::254","fe80::1","ff02::1",
               "64:ff9b::a9fe:a9fe","2001::1","2001:db8::1","2002:7f00:1::1","3fff::1"],
    Public = ["1.1.1.1","100.128.0.1","172.15.255.255","172.32.0.1","2606:4700:4700::1111"],
    [begin
        {ok,IP} = inet:parse_address(Address),
        ?assertEqual(Expected,erm_shop_catalogue_http:public_address(IP))
    end || {Expected,Addresses} <- [{false,Blocked},{true,Public}], Address <- Addresses].

woocommerce_transport_test_() ->
    {timeout,20,fun() ->
        {ok,_} = application:ensure_all_started(ssl),
        Chain = certificate("shop.example"),
        Target = <<"/wp-json/wc/store/v1/products?per_page=100&page=1">>,
        Send = fun(C,Response) ->
            exchange(C,Response,{woocommerce,Target},Target,<<"application/json">>)
        end,
        Body = <<"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nX-WP-Total: 120\r\n"
                 "x-wp-totalPages: 2\r\nSet-Cookie: key=hidden\r\n"
                 "Link: <https://other.example/>; rel=\"next\"\r\n\r\n[]">>,
        ?assertEqual({ok,<<"[]">>,#{<<"x-wp-total">> => <<"120">>,
                                    <<"x-wp-totalpages">> => <<"2">>}},Send(Chain,Body)),
        ?assertEqual({error,catalogue_http_failed},Send(certificate("other.example"),Body)),
        ?assertEqual({ok,<<"[]">>,#{}},Send(Chain,
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n[]\r\n0\r\n\r\n")),
        ?assertEqual({error,{http_status,301}},Send(Chain,
            "HTTP/1.1 301 Redirect\r\nLocation: https://other.example/\r\n\r\n")),
        ?assertEqual({error,{retry_after,80}},Send(Chain,
            "HTTP/1.1 503 Unavailable\r\nRetry-After: 80\r\n\r\n")),
        ?assertEqual({error,catalogue_http_failed},Send(Chain,
            "HTTP/1.1 200 OK\r\nContent-Length: 4194305\r\n\r\n")),
        ?assertEqual({error,catalogue_http_failed},Send(Chain,
            "HTTP/1.1 200 OK\r\nX-WP-Total: 1\r\nX-WP-Total: 2\r\nContent-Length: 2\r\n\r\n[]"))
    end}.

woocommerce_proxy_test_() ->
    {timeout,20,fun() ->
        {ok,_} = application:ensure_all_started(ssl),
        ?assertEqual({ok,<<"[]">>,#{<<"x-wp-total">> => <<"0">>}},proxy_exchange(accept)),
        ?assertEqual({error,catalogue_proxy_failed},proxy_exchange(reject)),
        ?assertEqual({error,catalogue_proxy_failed},proxy_exchange(wrong_hostname))
    end}.

proxy_exchange(Mode) ->
    Host = case Mode of wrong_hostname -> "other.example"; _ -> "shop.example" end,
    Chain = certificate(Host),
    Target = <<"/wp-json/wc/store/v1/products?per_page=100&page=1">>,
    {ok,L} = gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{active,false},{packet,line}]),
    {ok,{_,Port}} = inet:sockname(L),
    {Pid,Ref} = spawn_monitor(fun() ->
        {ok,Tcp} = gen_tcp:accept(L,3000),
        {ok,<<"CONNECT shop.example:443 HTTP/1.1\r\n">>} = gen_tcp:recv(Tcp,0,2000),
        proxy_headers(Tcp),
        case Mode of
            reject ->
                ok = gen_tcp:send(Tcp,"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"),
                gen_tcp:close(Tcp);
            _ ->
                ok = inet:setopts(Tcp,[{packet,raw}]),
                ok = gen_tcp:send(Tcp,"HTTP/1.1 200 Connection established\r\n\r\n"),
                TLS = [binary,{active,false},{packet,http_bin},{log_level,none}|Chain],
                case ssl:handshake(Tcp,TLS,3000) of
                    {ok,S} when Mode =:= accept ->
                        {ok,{http_request,'GET',{abs_path,Target},_}} = ssl:recv(S,0,2000),
                        #{<<"Host">> := <<"shop.example">>} = headers(S,#{}),
                        ok = ssl:send(S,"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nX-WP-Total: 0\r\n\r\n[]"),
                        ssl:close(S);
                    {error,_} when Mode =:= wrong_hostname -> ok
                end
        end
    end),
    try
        ok = application:set_env(erm,shop_catalogue_proxy,"http://127.0.0.1:" ++ integer_to_list(Port)),
        Trust = fun() -> proplists:get_value(cacerts,Chain) end,
        Result = erm_shop_catalogue_http:https("shop.example",443,
            erm_shop_catalogue_http:resource(Target),Trust,woocommerce),
        receive
            {'DOWN',Ref,process,Pid,normal} -> Result;
            {'DOWN',Ref,process,Pid,Why} -> error({proxy_failed,Why})
        after 4000 -> error(proxy_timeout)
        end
    after
        application:unset_env(erm,shop_catalogue_proxy),
        erlang:demonitor(Ref,[flush]), exit(Pid,kill), gen_tcp:close(L)
    end.

proxy_headers(S) ->
    case gen_tcp:recv(S,0,2000) of
        {ok,<<"\r\n">>} -> ok;
        {ok,Line} ->
            ?assertEqual(nomatch,binary:match(string:lowercase(Line),[<<"authorization:">>,<<"cookie:">>])),
            proxy_headers(S)
    end.

delta_transport_test_() ->
    {timeout,20,fun() ->
        {ok,_} = application:ensure_all_started(ssl),
        Chain = certificate("localhost"),
        Index = fun(Response) ->
            exchange(Chain,Response,{delta,<<"index.txt">>},<<"/data/delta/index.txt">>,<<"*/*">>)
        end,
        Archive = fun(Response) ->
            exchange(Chain,Response,{delta,?ARCHIVE},<<"/data/delta/",?ARCHIVE/binary>>,<<"*/*">>)
        end,
        OK = "HTTP/1.1 200 OK\r\nContent-Length: ",
        ?assertEqual({ok,?ARCHIVE},Index([OK,integer_to_list(byte_size(?ARCHIVE)),"\r\n\r\n",?ARCHIVE])),
        ?assertEqual({error,catalogue_http_failed},Index([OK,"65537\r\n\r\n"])),
        ?assertEqual({error,catalogue_http_failed},Index(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n10001\r\n")),
        ?assertEqual({error,{http_status,302}},Archive("HTTP/1.1 302 Found\r\nLocation: /other\r\n\r\n")),
        ?assertEqual({error,catalogue_http_failed},Archive([OK,"67108865\r\n\r\n"])),
        Large = binary:copy(<<"a">>,4194305),
        ?assertEqual({ok,Large},Archive([OK,"4194305\r\n\r\n",Large]))
    end}.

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
    exchange(Chain, Response, ?TARGET, ?TARGET, <<"application/json">>).

exchange(Chain, Response, Resource, ExpectedPath, Accept) ->
    {ok, Listener} = ssl:listen(0, [{ip, {127,0,0,1}}, {active, false}, binary,
                                    {packet, http_bin}, {log_level, none} | Chain]),
    {ok, {_, Port}} = ssl:sockname(Listener),
    Pid = spawn_link(fun() ->
        {ok, Transport} = ssl:transport_accept(Listener, 3000),
        case ssl:handshake(Transport, 3000) of
            {ok, S} ->
                {ok, {http_request, 'GET', {abs_path, ExpectedPath}, _}} = ssl:recv(S, 0, 2000),
                H = headers(S, #{}),
                #{<<"User-Agent">> := <<"ERMShop/1.0 (https://damagebdd.com)">>,
                  <<"Accept">> := Accept,
                  <<"Accept-Encoding">> := <<"identity">>} = H,
                case Resource of
                    {woocommerce,_} ->
                        <<"shop.example:",_/binary>> = maps:get(<<"Host">>,H),
                        ?assertEqual(#{},maps:with([<<"Cookie">>,<<"Authorization">>],H));
                    _ -> ok
                end,
                ok = ssl:send(S, Response),
                ssl:close(S);
            {error, _} -> ok
        end
    end),
    try
        Trust = fun() -> proplists:get_value(cacerts, Chain) end,
        case Resource of
            {woocommerce,Target} ->
                erm_shop_catalogue_http:https("shop.example",Port,
                    erm_shop_catalogue_http:resource(Target),Trust,[{127,0,0,1}]);
            _ -> erm_shop_catalogue_http:request("localhost",Port,Resource,Trust)
        end
    after
        unlink(Pid), exit(Pid, kill), ssl:close(Listener)
    end.

headers(S, Acc) ->
    case ssl:recv(S, 0, 2000) of
        {ok, http_eoh} -> Acc;
        {ok, {http_header, _, _, Name, Value}} -> headers(S, Acc#{Name => Value})
    end.
-endif.
