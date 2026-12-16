-module(erm_shop_rest_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-define(RUNE, <<"synthetic_rune_for_loopback_test_only_00000000000">>).
-define(LABEL, <<"erm-shop-cb7f08485c7db709ce710740a132a30d">>).

transport_test_() ->
    {timeout, 15, fun() ->
        {ok, _} = application:ensure_all_started(ssl),
        Prev = application:get_env(erm, shop),
        Dir = filename:join("/tmp", "erm-shop-tls-" ++
                            binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
        ok = file:make_dir(Dir),
        try
            ok = file:change_mode(Dir, 8#700),
            CA = filename:join(Dir, "ca.pem"),
            Rune = filename:join(Dir, "shop.rune"),
            ok = file:write_file(Rune, [?RUNE, "\n"]),
            ok = file:change_mode(Rune, 8#600),
            SAN = #'Extension'{extnID = ?'id-ce-subjectAltName', critical = false,
                               extnValue = [{dNSName, "localhost"}]},
            Opts = [{key, {namedCurve, secp256r1}}, {digest, sha256}],
            Chain = public_key:pkix_test_data(#{root => Opts, intermediates => [],
                          peer => [{extensions, [SAN]} | Opts]}),
            ok = file:write_file(CA, public_key:pem_encode(
                [{'Certificate', Der, not_encrypted} || Der <- proplists:get_value(cacerts, Chain)])),
            C = #{rune_file => Rune, ca_file => CA},
            exercise(C, Chain),
            reject_before_connect(C),
            ?assertEqual({error, invalid_label}, erm_shop_rest:list_invoices_by_label(<<"other">>))
        after
            case Prev of
                undefined -> application:unset_env(erm, shop);
                {ok, Value} -> application:set_env(erm, shop, Value)
            end,
            ok = file:del_dir_r(Dir)
        end
    end}.

%% An unsafe configuration must fail before any network operation.
reject_before_connect(#{rune_file := Rune} = C) ->
    {ok, Listener} = gen_tcp:listen(0, [{ip, {127,0,0,1}}, {active, false}]),
    try
        {ok, {_, Port}} = inet:sockname(Listener),
        configure(C#{host => "127.0.0.2", port => Port}),
        ?assertEqual({error, rest_unavailable}, erm_shop_rest:getinfo()),
        configure(C#{port => Port}),
        ok = file:change_mode(Rune, 8#644),
        ?assertEqual({error, rest_unavailable}, erm_shop_rest:getinfo()),
        ok = file:change_mode(Rune, 8#600),
        ok = file:write_file(Rune, [?RUNE, "\r\nOther: header\n"]),
        ?assertEqual({error, rest_unavailable}, erm_shop_rest:getinfo()),
        ?assertEqual({error, timeout}, gen_tcp:accept(Listener, 10))
    after
        gen_tcp:close(Listener)
    end.

exercise(C, Chain) ->
    Info = #{<<"id">> => <<"node">>, <<"network">> => <<"regtest">>},
    List = #{<<"invoices">> => [#{<<"label">> => ?LABEL, <<"payment_preimage">> => <<"never">>}]},
    {Info, {<<"/v1/getinfo">>, #{}}} =
        exchange(C, Chain, ok_reply(Info), fun erm_shop_rest:getinfo/0),
    {Invoices, {<<"/v1/listinvoices">>, #{<<"label">> := ?LABEL}}} =
        exchange(C, Chain, ok_reply(List), fun() -> erm_shop_rest:list_invoices_by_label(?LABEL) end),
    ?assertEqual(#{<<"invoices">> => [#{<<"label">> => ?LABEL}]}, Invoices),
    {#{<<"bolt11">> := <<"ln">>}, {<<"/v1/invoice">>, Body}} =
        exchange(C, Chain, ok_reply(#{bolt11 => <<"ln">>}),
                 fun() -> erm_shop_rest:create_invoice(23000, <<"Order">>, 300, ?LABEL) end),
    ?assertEqual(#{<<"label">> => ?LABEL, <<"description">> => <<"Order">>,
                   <<"expiry">> => 300, <<"amount_msat">> => 23000}, Body),
    {#{<<"description">> := <<"Order">>}, {<<"/v1/decode">>, #{<<"string">> := <<"ln">>}}} =
        exchange(C, Chain, ok_reply(#{description => <<"Order">>}),
                 fun() -> erm_shop_rest:decode_invoice(<<"ln">>) end),
    %% A DNS-only certificate cannot authenticate an IP SAN.
    {{error, rest_unavailable}, rejected} =
        exchange(C#{host => <<"127.0.0.1">>}, Chain, ok_reply(Info), fun erm_shop_rest:getinfo/0),
    lists:foreach(fun(Bad) ->
        {{error, rest_unavailable}, {<<"/v1/getinfo">>, _}} =
            exchange(C, Chain, Bad, fun erm_shop_rest:getinfo/0)
    end, ["HTTP/1.1 307 Temporary Redirect\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n",
          "HTTP/1.1 200 OK\r\nContent-Length: 999999\r\n\r\n",
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n{}",
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}",
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n!!"]).

configure(C) -> application:set_env(erm, shop, #{rest => C}).

ok_reply(Map) ->
    Data = json:encode(Map),
    ["HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ",
     integer_to_list(iolist_size(Data)), "\r\n\r\n", Data].

exchange(C, Chain, Response, Request) ->
    {ok, Listener} = ssl:listen(0, [{ip, {127,0,0,1}}, {active, false}, binary,
                                    {packet, http_bin}, {log_level, none} | Chain]),
    {ok, {_, Port}} = ssl:sockname(Listener),
    configure(C#{port => Port}),
    Parent = self(), Ref = make_ref(),
    Pid = spawn_link(fun() ->
        {ok, Transport} = ssl:transport_accept(Listener, 3000),
        case ssl:handshake(Transport, 3000) of
            {ok, S} ->
                {ok, {http_request, 'POST', {abs_path, Path}, _}} = ssl:recv(S, 0, 2000),
                #{<<"Rune">> := ?RUNE, <<"Content-Length">> := Length} = headers(S, #{}),
                ok = ssl:setopts(S, [{packet, raw}]),
                {ok, Data} = ssl:recv(S, binary_to_integer(Length), 2000),
                ok = ssl:send(S, Response),
                Parent ! {Ref, {Path, json:decode(Data)}},
                ssl:close(S);
            {error, _} ->
                Parent ! {Ref, rejected}
        end
    end),
    try
        Result = Request(),
        receive {Ref, Received} -> {Result, Received}
        after 3000 -> error(listener_timeout) end
    after
        unlink(Pid), exit(Pid, kill), ssl:close(Listener)
    end.

headers(S, Acc) ->
    case ssl:recv(S, 0, 2000) of
        {ok, http_eoh} -> Acc;
        {ok, {http_header, _, _, Name, Value}} -> headers(S, Acc#{Name => Value})
    end.
