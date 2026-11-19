-module(damage_inventory_policy).
-license("Apache-2.0").
-export([default/0,validate/2,validate_config/1,order/7,budget/5,usage/1]).
-import(damage_inventory_util,[need/2,g/2,g/3,keys/2,dec/1,fmt/1,uint/1,int/3,
                              ceil_div/2,mul_up/2,day/0]).

default() -> #{
    <<"mode">> => <<"observe">>, <<"symbols">> => [<<"BTCUSDT">>],
    <<"single_quote">> => <<"0">>, <<"daily_quote">> => <<"0">>, <<"lifetime_quote">> => <<"0">>,
    <<"max_spread_bps">> => 150, <<"max_deviation_bps">> => 100,
    <<"reserves">> => #{<<"BTC">> => <<"0">>,<<"USDT">> => <<"0">>,<<"DAMAGE">> => <<"0">>},
    <<"target_usdt_low">> => <<"0">>, <<"target_usdt">> => <<"0">>,
    <<"funding_single_msat">> => <<"0">>, <<"funding_daily_msat">> => <<"0">>,
    <<"funding_lifetime_msat">> => <<"0">>, <<"nwc_reserve_msat">> => <<"0">>,
    <<"fee_reserve_msat">> => <<"0">>, <<"wallet_fee_limit_acknowledged">> => false}.
validate(Input,C) ->
    D = default(), keys(Input,maps:keys(D)), P0 = maps:merge(D,Input),
    need(lists:member(g(mode,P0),[<<"observe">>,<<"gated">>,<<"auto">>]),invalid_mode),
    Symbols = g(symbols,P0),
    need(is_list(Symbols) andalso Symbols =/= [] andalso length(Symbols) =< 8 andalso
         length(Symbols) =:= length(lists:usort(Symbols)),invalid_symbols),
    lists:foreach(fun(S) -> need(maps:is_key(S,g(symbols,C)),symbol_not_allowed) end,Symbols),
    Limits = g(limits,C),
    lists:foreach(fun(K) -> need(dec(g(K,P0)) =< dec(g(K,Limits)),operator_limit_exceeded) end,
                  [single_quote,daily_quote,lifetime_quote]),
    need(dec(g(single_quote,P0)) =< dec(g(daily_quote,P0)) andalso
         dec(g(daily_quote,P0)) =< dec(g(lifetime_quote,P0)),invalid_trade_limits),
    lists:foreach(fun(K) -> need(uint(g(K,P0)) =< uint(g(K,Limits)),operator_limit_exceeded) end,
                  [funding_single_msat,funding_daily_msat,funding_lifetime_msat]),
    need(uint(g(funding_single_msat,P0)) =< uint(g(funding_daily_msat,P0)) andalso
         uint(g(funding_daily_msat,P0)) =< uint(g(funding_lifetime_msat,P0)),invalid_funding_limits),
    _ = uint(g(nwc_reserve_msat,P0)), _ = uint(g(fee_reserve_msat,P0)),
    need(is_boolean(g(wallet_fee_limit_acknowledged,P0)),invalid_fee_acknowledgement),
    _ = int(g(max_spread_bps,P0),1,g(maxSpreadBps,C)),
    _ = int(g(max_deviation_bps,P0),1,g(maxDeviationBps,C)),
    Res = g(reserves,P0), keys(Res,[<<"BTC">>,<<"USDT">>,<<"DAMAGE">>]),
    R = maps:merge(g(reserves,D),Res),
    lists:foreach(fun damage_inventory_util:dec/1,maps:values(R)),
    need(dec(g(target_usdt,P0)) >= dec(g(target_usdt_low,P0)) andalso
         dec(g(target_usdt,P0)) =< dec(g(lifetime_quote,Limits)),invalid_target_band),
    P0#{<<"reserves">> := R}.

validate_config(C) ->
    keys(C,[<<"live">>,<<"liveOwners">>,<<"autoOwners">>,<<"nwcPayOwners">>,<<"allowedRelays">>,
      <<"makerSymbols">>,<<"symbols">>,<<"limits">>,<<"maxAccounts">>,<<"maxConcurrentAccounts">>,
      <<"pollMs">>,<<"proposalTtlMs">>,<<"maxSnapshotMs">>,<<"maxOrderAgeMs">>,<<"feeBufferBps">>,
      <<"maxSpreadBps">>,<<"maxDeviationBps">>,<<"acceptRestFreshness">>,<<"fundingRoutes">>]),
    need(is_boolean(g(live,C)) andalso is_boolean(g(acceptRestFreshness,C)),invalid_operator_switch),
    lists:foreach(fun(K) ->
        L = g(K,C), need(is_list(L),invalid_allowlist),
        lists:foreach(fun damage_inventory_util:owner/1,L)
    end,[liveOwners,autoOwners,nwcPayOwners]),
    lists:foreach(fun(U) ->
        _ = damage_inventory_util:text(U,1024),
        R = uri_string:parse(U),
        need(g(scheme,R) =:= <<"wss">> andalso g(host,R) =/= undefined andalso
             g(userinfo,R) =:= undefined andalso g(fragment,R) =:= undefined,invalid_relay_allowlist)
    end,g(allowedRelays,C)),
    _ = int(g(maxAccounts,C),1,10000), _ = int(g(maxConcurrentAccounts,C),1,8),
    _ = int(g(pollMs,C),30000,3600000), _ = int(g(proposalTtlMs,C),30000,300000),
    _ = int(g(maxSnapshotMs,C),1000,30000), _ = int(g(maxOrderAgeMs,C),30000,3600000),
    _ = int(g(feeBufferBps,C),0,1000), _ = int(g(maxSpreadBps,C),1,1000),
    _ = int(g(maxDeviationBps,C),1,500),
    L = g(limits,C), keys(L,[<<"single_quote">>,<<"daily_quote">>,<<"lifetime_quote">>,
        <<"funding_single_msat">>,<<"funding_daily_msat">>,<<"funding_lifetime_msat">>]),
    lists:foreach(fun(K)-> _ = dec(g(K,L)) end,[single_quote,daily_quote,lifetime_quote]),
    lists:foreach(fun(K)-> _ = uint(g(K,L)) end,[funding_single_msat,funding_daily_msat,funding_lifetime_msat]),
    Symbols = g(symbols,C), need(is_map(Symbols) andalso map_size(Symbols) =< 2,invalid_symbols),
    maps:foreach(fun(S,R) ->
        keys(R,[<<"base">>,<<"quote">>,<<"priceStep">>,<<"quantityStep">>,<<"minQuantity">>,<<"minNotional">>,<<"confirmed">>]),
        Base = g(base,R),
        need(lists:member(Base,[<<"BTC">>,<<"DAMAGE">>]) andalso g(quote,R) =:= <<"USDT">> andalso
             S =:= <<Base/binary,"USDT">>,invalid_symbol_config),
        need(is_boolean(g(confirmed,R)),invalid_symbol_config),
        need(dec(g(priceStep,R)) > 0 andalso dec(g(quantityStep,R)) > 0,invalid_symbol_config),
        _ = dec(g(minQuantity,R)), _ = dec(g(minNotional,R))
    end,Symbols),
    need(is_list(g(makerSymbols,C)),invalid_maker_symbols),
    lists:foreach(fun(S)->need(maps:is_key(S,Symbols),invalid_maker_symbols) end,g(makerSymbols,C)),
    Routes = g(fundingRoutes,C), need(is_map(Routes) andalso map_size(Routes) =< 10000,invalid_routes),
    maps:foreach(fun(Id,R) ->
        _ = damage_inventory_util:text(Id,80),
        keys(R,[<<"owner">>,<<"venue_uid">>,<<"enabled">>,<<"chain">>,<<"address">>,<<"tag">>,<<"payee_pubkey">>,<<"max_btc">>]),
        _ = damage_inventory_util:owner(g(owner,R)),
        Uid = damage_inventory_util:text(g(venue_uid,R),30),
        need(re:run(Uid,<<"^[0-9]+$">>,[{capture,none}]) =:= match,invalid_route_uid),
        need(is_boolean(g(enabled,R)),invalid_route_switch),
        _ = damage_inventory_util:text(g(chain,R),32), _ = damage_inventory_util:text(g(address,R),128),
        need(is_binary(g(tag,R)),invalid_route_tag),
        Pub = damage_inventory_util:unhex(g(payee_pubkey,R)),
        need(byte_size(Pub) =:= 33 andalso (binary:first(Pub) =:= 2 orelse binary:first(Pub) =:= 3),invalid_route_payee),
        need(dec(g(max_btc,R)) > 0,invalid_route_amount)
    end,Routes), C.

order(O,P,C,S,M,Open,Now) ->
    Symbol = g(symbol,O), R = maps:get(Symbol,g(symbols,C),#{}),
    need(g(confirmed,R) =:= true andalso lists:member(Symbol,g(symbols,P)),symbol_rules_unconfirmed),
    need(not lists:member(Symbol,g(makerSymbols,C)),managed_maker_owns_symbol),
    need(g(symbol,M) =:= Symbol andalso g(base,M) =:= g(base,R) andalso
         g(quote,M) =:= <<"USDT">>,symbol_metadata_mismatch),
    need(g(acceptRestFreshness,C) =:= true,rest_freshness_not_approved),
    need(Now >= g(fetched_at,M) andalso Now >= g(request_started_at,M) andalso
         Now-g(request_started_at,M) =< g(maxSnapshotMs,C),stale_market),
    need(Open =:= [],symbol_has_existing_orders),
    Price = dec(g(price,O)), Qty = dec(g(quantity,O)),
    PS = dec(g(priceStep,R)), QS = dec(g(quantityStep,R)),
    need(Price > 0 andalso Qty > 0,invalid_order_amount),
    need(Price rem PS =:= 0 andalso Qty rem QS =:= 0,order_precision),
    need(Price >= dec(g(min_price,M)) andalso Qty >= dec(g(min_quantity,M)) andalso
         Qty >= dec(g(minQuantity,R)),order_below_minimum),
    Bid = dec(g(bid,M)), Ask = dec(g(ask,M)), Mid = (Bid+Ask) div 2,
    need(Bid > 0 andalso Ask > Bid,crossed_orderbook),
    need((Ask-Bid)*10000 =< Mid*g(max_spread_bps,P),spread_too_wide),
    need(abs(Price-Mid)*10000 =< Mid*g(max_deviation_bps,P),price_outside_band),
    Side = g(side,O), need(lists:member(Side,[<<"BUY">>,<<"SELL">>]),invalid_side),
    need(case Side of <<"BUY">> -> Price < Ask; <<"SELL">> -> Price > Bid end,order_would_take_liquidity),
    N = mul_up(Price,Qty), need(N >= dec(g(minNotional,R)) andalso N =< dec(g(single_quote,P)),order_notional_limit),
    Fee = g(feeBufferBps,C),
    need(dec(g(maker_fee,M))*10000 =< Fee*damage_inventory_util:scale(),fee_exceeds_buffer),
    {Currency,Principal} = case Side of <<"BUY">> -> {<<"USDT">>,N}; _ -> {g(base,R),Qty} end,
    Available = dec(g(available,maps:get(Currency,g(balances,S),#{}),<<"0">>)),
    Reserve = dec(g(Currency,g(reserves,P))), Spend = Principal+ceil_div(Principal*Fee,10000),
    need(Available >= Reserve+Spend,insufficient_unreserved_balance),
    #{notional => N,charge => N+ceil_div(N*Fee,10000),spend => Spend,currency => Currency}.

budget(A,Unit,Charge,Daily,Lifetime) ->
    need(Charge > 0,zero_budget_action),
    Charges = maps:get(charges,A,[]), Today = day(),
    Total = lists:sum([maps:get(amount,R) || R <- Charges, maps:get(unit,R) =:= Unit]),
    Used = lists:sum([maps:get(amount,R) || R <- Charges,maps:get(unit,R) =:= Unit,maps:get(day,R) =:= Today]),
    need(Used+Charge =< Daily,daily_budget_exceeded),
    need(Total+Charge =< Lifetime,lifetime_budget_exceeded), ok.
usage(A) ->
    Rs = maps:get(charges,A,[]), D = day(),
    Sum = fun(Unit,Which) -> lists:sum([maps:get(amount,R) || R <- Rs,
        maps:get(unit,R) =:= Unit, (Which =:= all orelse maps:get(day,R) =:= D)]) end,
    #{trade_quote_today => fmt(Sum(quote,today)),trade_quote_lifetime => fmt(Sum(quote,all)),
      funding_msat_today => integer_to_binary(Sum(msat,today)),funding_msat_lifetime => integer_to_binary(Sum(msat,all)),
      accounting => <<"conservative_submitted_gross_with_fee_reserve_not_profit">>}.
