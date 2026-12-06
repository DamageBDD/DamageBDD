%% Fixed-origin Coinstore adapter. Uses existing damage_gun/JSX dependencies.
-module(damage_inventory_coinstore).
-license("Apache-2.0").
-export([sign/3,snapshot/1,market/2,active/2,place/2,order/2,cancel/2,
         deposit_address/2,deposits/1,balances/1]).
-import(damage_inventory_util,[need/2,g/2,g/3,dec/1,fmt/1,hex/1,ms/0]).

sign(Secret, Expires, Payload) ->
    Slot = integer_to_binary(Expires div 30000),
    Key = hex(crypto:mac(hmac, sha256, Secret, Slot)),
    hex(crypto:mac(hmac, sha256, Key, Payload)).
request(Creds, Method, Path, Params, Auth) ->
    {Query, Body} = case Method of
        get -> {iolist_to_binary(uri_string:compose_query(Params)), <<>>};
        post -> {<<>>, jsx:encode(Params)}
    end,
    Headers0 = [{<<"content-type">>, <<"application/json">>}, {<<"accept">>, <<"application/json">>}],
    Headers = case Auth of
        true ->
            need(is_map(Creds), coinstore_not_connected),
            Now = ms(),
            [{<<"x-cs-apikey">>, maps:get(api_key, Creds)},
             {<<"x-cs-expires">>, integer_to_binary(Now)},
             {<<"x-cs-sign">>, sign(maps:get(api_secret, Creds), Now, <<Query/binary,Body/binary>>)}|Headers0];
        false -> Headers0
    end,
    Target = case Query of <<>> -> Path; _ -> <<Path/binary,"?",Query/binary>> end,
    Opts = #{timeout => 10000, connect_timeout => 5000, close => true, decode => raw,
             transport => tls, protocols => [http], tls_opts => damage_gun:tls_opts("api.coinstore.com")},
    Result = case Method of
        get -> damage_gun:get("api.coinstore.com",443,Target,Headers,Opts);
        post -> damage_gun:post("api.coinstore.com",443,Target,Headers,Body,Opts)
    end,
    case Result of
        {ok, #{status := 200, body := Raw}} when byte_size(Raw) =< 2000000 ->
            J = damage_inventory_util:decode_exchange(Raw),
            need(g(code,J) =:= <<"0">>, exchange_rejected),
            need(maps:is_key(<<"data">>,J), invalid_exchange_response), g(data,J);
        {ok, #{status := 429}} -> need(false, exchange_rate_limited);
        _ -> need(false, exchange_transport_error)
    end.
snapshot(C) -> balances(request(C,post,<<"/api/spot/accountList">>,#{},true)).
balances(Rows) ->
    need(is_list(Rows) andalso Rows =/= [], invalid_balance_response),
    {Ids,Bals} = lists:foldl(fun(R,{Is,Bs}) ->
        U = num_id(g(uid,R,g(userId,R))),
        Currency = currency(g(currency,R)),
        need(is_binary(Currency) andalso re:run(Currency, <<"^[A-Z0-9]{1,20}$">>, [{capture,none}]) =:= match,
             invalid_balance_currency),
        Amount = dec(g(balance,R)),
        Field = case g(type,R) of <<"1">> -> available; <<"4">> -> frozen;
            _ -> need(false, unknown_balance_type) end,
        Old = maps:get(Currency,Bs,#{available => <<"0">>, frozen => <<"0">>}),
        New = Old#{Field := fmt(dec(maps:get(Field,Old))+Amount)},
        {[U|Is], Bs#{Currency => New}}
    end,{[],#{}},Rows),
    Unique = lists:usort(Ids), need(length(Unique) =:= 1, exchange_identity_unverified),
    #{uid => hd(Unique), balances => Bals}.
market(C, Symbol) ->
    need(lists:member(Symbol,[<<"BTCUSDT">>,<<"DAMAGEUSDT">>]), symbol_not_allowed),
    Started = ms(),
    Meta = request(C,post,<<"/api/v2/public/config/spot/symbols">>,#{symbolCodes => [Symbol]},true),
    need(is_list(Meta), invalid_symbol_metadata),
    Rules = [R || R <- Meta, g(symbolCode,R) =:= Symbol],
    need(length(Rules) =:= 1, invalid_symbol_metadata), R = hd(Rules),
    need(g(openTrade,R) =:= true, symbol_not_trading),
    Book = request(null,get,<<"/api/v1/market/depth/",Symbol/binary>>,[{<<"depth">>,<<"20">>}],false),
    need(g(symbol,Book) =:= Symbol, invalid_orderbook),
    As = prices(g(a,Book)), Bs = prices(g(b,Book)),
    need(As =/= [] andalso Bs =/= [], empty_orderbook),
    Bid = lists:max(Bs), Ask = lists:min(As),
    need(Bid > 0 andalso Ask > Bid, crossed_orderbook),
    #{symbol => Symbol, bid => fmt(Bid), ask => fmt(Ask), fetched_at => ms(), request_started_at => Started,
      base => currency(g(tradeCurrencyCode,R)), quote => currency(g(quoteCurrencyCode,R)),
      maker_fee => g(makerFee,R), min_quantity => g(minLmtSz,R), min_price => g(minLmtPr,R),
      exchange_timestamp_verified => false}.
prices(Rows) when is_list(Rows), length(Rows) =< 1000 ->
    [begin need(is_list(Row) andalso length(Row) >= 2, invalid_orderbook), dec(hd(Row)) end || Row <- Rows];
prices(_) -> need(false, invalid_orderbook).
active(C, S) ->
    R = request(C,get,<<"/api/v2/trade/order/active">>,[{<<"symbol">>,S}],true),
    need(is_list(R),invalid_active_orders), R.
place(C, O) ->
    R = request(C,post,<<"/api/trade/order/place">>,
        #{clOrdId => g(client_id,O), symbol => g(symbol,O), side => g(side,O), ordType => <<"POST_ONLY">>,
          timeInForce => <<"GTC">>, ordPrice => g(price,O), ordQty => g(quantity,O), timestamp => ms()},true),
    #{order_id => num_id(g(ordId,R,g(order_id,R)))}.
order(C, Id) ->
    R = request(C,get,<<"/api/v2/trade/order/orderInfo">>,[{<<"clOrdId">>,Id}],true),
    Rows = case is_list(R) of true -> R; false -> [R] end,
    case [X || X <- Rows, is_map(X), g(clOrdId,X) =:= Id] of [X] -> X; _ -> null end.
cancel(C,O) -> request(C,post,<<"/api/trade/order/cancelBatchByClOrdId">>,
    #{symbol => g(symbol,O), clientOrderIds => [g(client_id,O)]},true).
deposit_address(C,Chain) -> request(C,post,<<"/api/fi/v3/asset/deposit/do">>,
    #{currencyCode => <<"BTC">>, chain => Chain},true).
deposits(C) ->
    R = request(C,post,<<"/api/fi/v3/asset/deposit/record/list">>,#{currencyCode => <<"BTC">>,limit => 1000},true),
    Rows = g(depositList,R), need(is_list(Rows),invalid_deposit_history), Rows.

num_id(B) when is_binary(B) ->
    need(byte_size(B) =< 30 andalso re:run(B,<<"^[0-9]+$">>,[{capture,none}]) =:= match,invalid_exchange_id), B;
num_id(_) -> need(false,invalid_exchange_id).

currency(B) when is_binary(B) ->
    U = string:uppercase(B),
    need(re:run(U,<<"^[A-Z0-9]{1,20}$">>,[{capture,none}]) =:= match,invalid_balance_currency), U;
currency(_) -> need(false,invalid_balance_currency).
