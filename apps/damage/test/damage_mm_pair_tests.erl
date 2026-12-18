-module(damage_mm_pair_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,cost/3,mul/2]).

config() -> (damage_mm_config:defaults())#{max_order_usdt=>1,reserve_usdt=>"0.25",
    buy_budget_usdt=>2,sell_budget_base=>20,levels=>2,max_spread_bps=>20000}.
market() ->
    B=dec("0.00428"),A=dec("0.046"),
    #{symbol=><<"DAMAGEUSDT">>,bid=>B,ask=>A,bids=>[{B,dec(1)}],asks=>[{A,dec(1)}],
      fetched_mono=>erlang:monotonic_time(millisecond),
      rules=>#{base=><<"DAMAGE">>,quote=><<"USDT">>,tick=>dec("0.00001"),
               lot=>dec("0.01"),min_qty=>dec(1),min_price=>dec("0.00001"),fee=>dec("0.002")}}.
snapshot(U,B,F) ->
    #{balances=>#{<<"USDT">>=>#{available=>dec(U),frozen=>dec(100)},
                  <<"DAMAGE">>=>#{available=>dec(B),frozen=>dec(F)}}}.
account() -> snapshot("21.54102177240268","773798.4",0).
plan(M) -> damage_mm_pair:plan(config(),M,account()).

snapshot_test() ->
    M=market(),
    #{quotes:=[Buy,Sell],fee:=Fee,market_rules:=R,display:=D}=plan(M),
    ?assertEqual(maps:get(rules,M),R),
    ?assertEqual(dec("0.004"),Fee),
    ?assertMatch(#{book_bid:= <<"0.00428">>,book_ask:= <<"0.046">>,spread:= <<"0.0417">>,
        buy:=#{price:= <<"0.00429">>,quantity_damage:= <<"232.17">>,
               maximum_debit_usdt:= <<"0.9999933372">>},
        sell:=#{price:= <<"0.04599">>,quantity_damage:= <<"20">>,
                maximum_debit_damage:= <<"20.08">>},
        maximum_turnover_usdt:= <<"1.9234725372">>},D),
    ?assertEqual(<<"BUY">>,maps:get(side,Buy)),
    ?assertEqual(<<"SELL">>,maps:get(side,Sell)),
    ?assert(cost(maps:get(price,Buy),maps:get(quantity,Buy)+maps:get(lot,R),Fee)>dec(1)).

stricter_limits_test() ->
    C=(config())#{sell_budget_base=>4,buy_budget_usdt=>"0.2",reserve_usdt=>1,
                  reserve_base=>1,max_base_inventory=>100},
    #{quotes:=[#{quantity:=B},#{quantity:=A}]}=
        damage_mm_pair:plan(C,market(),snapshot("1.1",90,7)),
    ?assertEqual(dec(3),B),?assertEqual(dec(4),A),
    #{quotes:=[Buy,Sell],fee:=F}=damage_mm_pair:plan(C,market(),snapshot("1.05",4,0)),
    ?assert(cost(maps:get(price,Buy),maps:get(quantity,Buy),F)=<dec("0.05")),
    Q=maps:get(quantity,Sell),
    ?assert(Q+mul(Q,F)=<dec(3)),
    ?assertError(pair_buy_unfunded,damage_mm_pair:plan(C,market(),snapshot(1,4,0))),
    ?assertError(pair_sell_unfunded,damage_mm_pair:plan(C,market(),snapshot(2,1,0))),
    ?assertError(pair_buy_unfunded,damage_mm_pair:plan(C,market(),snapshot(2,4,96))).

per_order_caps_test() ->
    lists:foreach(fun({Limit,Ask}) ->
        C=(config())#{max_order_usdt=>Limit,sell_budget_base=>1000},
        #{quotes:=[Buy,Sell],fee:=F}=damage_mm_pair:plan(C,(market())#{ask=>dec(Ask)},account()),
        Cap=min(dec(1),dec(Limit)),
        [?assert(cost(P,Q,F)=<Cap)||#{price:=P,quantity:=Q}<-[Buy,Sell]],
        S=maps:get(quantity,Sell),
        ?assert(S=<dec(20)),
        ?assert(mul(maps:get(price,Sell),S+mul(S,F))=<Cap)
    end,[{L,A} || L<-["0.2",1,100],A<-["0.007","0.046","0.15"]]).

invalid_market_test() ->
    M=market(),R=maps:get(rules,M),
    ?assertError(stale_market,plan(M#{fetched_mono=>maps:get(fetched_mono,M)-30000})),
    ?assertError(invalid_pair_inputs,plan(M#{symbol=><<"BTCUSDT">>})),
    ?assertError(invalid_pair_inputs,plan(M#{rules=>R#{base=><<"BTC">>}})),
    ?assertError(invalid_pair_tick,plan(M#{ask=>dec("0.046001")})),
    ?assertError(pair_spread_too_narrow,plan(M#{ask=>dec("0.00430")})),
    ?assertError(pair_spread_below_fees,plan(M#{ask=>dec("0.00431")})),
    ?assertError(pair_buy_outside_limits,plan(M#{rules=>R#{min_notional=>dec(1)}})),
    ?assertError(pair_sell_outside_limits,plan(M#{rules=>R#{min_qty=>dec(21)}})).

policy_test() ->
    C=config(),M=market(),S=account(),
    ?assertError(invalid_pair_inputs,damage_mm_pair:plan(C#{enabled=>true},M,S)),
    ?assertError(incompatible_pair_policy,damage_mm_pair:plan(C#{native_policy=>#{}},M,S)),
    ?assertError(daily_submission_limit,damage_mm_pair:plan(C#{max_daily_submitted_usdt=>1},M,S)),
    ?assertError(pair_sell_outside_limits,damage_mm_pair:plan(C#{min_notional_usdt=>"0.95"},M,S)).
