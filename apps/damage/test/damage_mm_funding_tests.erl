-module(damage_mm_funding_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,mul/2]).

policy()->#{low_usdt=><<"3">>,target_usdt=><<"5">>,chunk_usdt=><<"1">>,
    reserve_btc=><<"0.0001">>,daily_btc_cap=><<"0.0001">>,lifetime_btc_cap=><<"0.001">>,
    max_daily_usdt=><<"10">>,cooldown_ms=>300000,refresh_ms=>30000,
    quote_lifetime_ms=>300000,max_spread_bps=>100,fee_buffer_bps=>20}.
config()->T=policy(),(damage_mm_config:defaults())#{strategy=>replenish_usdt,treasury=>T,
    refresh_ms=>30000,quote_lifetime_ms=>300000,max_spread_bps=>100,
    levels=>1,expected_uid=><<"123">>,enabled=>true,buy_budget_usdt=><<"0">>,
    sell_budget_base=>maps:get(lifetime_btc_cap,T),reserve_base=>maps:get(reserve_btc,T),
    max_order_usdt=>maps:get(chunk_usdt,T),max_daily_submitted_usdt=>maps:get(max_daily_usdt,T)}.
market()->#{symbol=><<"BTCUSDT">>,bid=>dec(99999),ask=>dec(100000),
    bids=>[{dec(99999),dec(2)}],asks=>[{dec(100000),dec(2)}],
    fetched_mono=>erlang:monotonic_time(millisecond),
    rules=>#{base=><<"BTC">>,quote=><<"USDT">>,fee=>dec(<<"0.002">>),
       tick=>dec(<<"0.01">>),lot=>dec(<<"0.00000001">>),min_qty=>dec(<<"0.00000001">>),
       min_price=>dec(<<"0.01">>),min_notional=>0}}.
snap(U,F,B)->#{balances=>#{<<"USDT">>=>#{available=>dec(U),frozen=>dec(F)},
    <<"BTC">>=>#{available=>dec(B),frozen=>0}}}.
plan(S)->damage_mm_plan:quotes(<<"BTCUSDT">>,market(),S,[],config()).
reason(P)->maps:get(reason,maps:get(funding,P)).

funding_validation_test()->
    ?assertMatch({ok,_},damage_mm_config:validate(config())),
    ?assertMatch({error,_},damage_mm_config:validate((config())#{buy_budget_usdt=><<"1">>})),
    ?assertMatch({error,_},damage_mm_config:validate((config())#{levels=>2})),
    T=(policy())#{daily_btc_cap=><<"0">>},
    ?assertMatch({error,_},damage_mm_config:validate((config())#{treasury=>T})).
only_sell_one_chunk_test()->
    P=plan(snap(<<"2.55">>,0,<<"0.01">>)),[Q]=maps:get(quotes,P),
    ?assertEqual(<<"SELL">>,maps:get(side,Q)),
    ?assert(mul(maps:get(price,Q),maps:get(quantity,Q))=<dec(1)),
    ?assert(maps:get(price,Q)>maps:get(bid,market())).
locked_usdt_not_spent_test()->
    P=plan(snap(<<"0.5">>,<<"4.5">>,<<"0.01">>)),
    ?assertEqual([],maps:get(quotes,P)),?assertEqual(usdt_within_band,reason(P)).
no_false_trigger_above_low_test()->
    ?assertEqual(usdt_within_band,reason(plan(snap(<<"3.5">>,0,<<"0.01">>)))).
hysteresis_continues_to_target_test()->
    C=config(),J0=#{orders=>#{}},
    J=damage_mm_funding:observe(C,snap(2,0,<<"0.01">>),J0),
    S=damage_mm_funding:context(C,snap(<<"3.5">>,0,<<"0.01">>),J),
    ?assertEqual(1,length(maps:get(quotes,plan(S)))),
    S2=damage_mm_funding:context(C,snap(5,0,<<"0.01">>),J),
    ?assertEqual(usdt_within_band,reason(plan(S2))).
zero_btc_never_calls_wallet_test()->
    ?assertEqual(exchange_btc_reserve_reached,reason(plan(snap(0,0,0)))).
reserve_counts_fees_test()->
    P=plan(snap(0,0,<<"0.000105">>)),[Q]=maps:get(quotes,P),
    Fee=maps:get(fee,P),Qty=maps:get(quantity,Q),
    ?assert(Qty+mul(Qty,Fee)+dec(<<"0.0001">>)=<dec(<<"0.000105">>)).
minimum_not_bypassed_test()->
    M=market(),R=maps:get(rules,M),
    M2=M#{rules=>R#{min_qty=>dec(<<"0.0001">>)}},
    P=damage_mm_plan:quotes(<<"BTCUSDT">>,M2,snap(0,0,1),[],config()),
    ?assertEqual(below_minimum_quantity,reason(P)),?assertEqual([],maps:get(quotes,P)).
cooldown_survives_context_test()->
    S=snap(0,0,1),C=config(),[Q]=maps:get(quotes,plan(S)),
    J=damage_mm_funding:record_submit(Q,C,market(),#{orders=>#{}}),
    P=plan(damage_mm_funding:context(C,S,J)),
    ?assertEqual(refill_cooldown,reason(P)).
daily_and_lifetime_caps_test()->
    C=config(),S=snap(0,0,1),
    J=damage_mm_funding:observe(C,S,#{}),T=maps:get(treasury_state,J),
    SJ=J#{treasury_state=>T#{daily_btc=>dec(<<"0.0001">>)}},
    ?assertEqual(daily_btc_cap,reason(plan(damage_mm_funding:context(C,S,SJ)))),
    SJ2=J#{treasury_state=>T#{lifetime_btc=>dec(<<"0.001">>)}},
    ?assertEqual(lifetime_btc_cap,reason(plan(damage_mm_funding:context(C,S,SJ2)))).
reached_target_blocks_final_post_test()->
    [Q]=maps:get(quotes,plan(snap(0,0,1))),
    ?assertError(treasury_plan_no_longer_funded,
        damage_mm_funding:before_submit(Q,config(),#{orders=>#{}},snap(5,0,1),market())).
unknown_order_blocks_final_post_test()->
    [Q]=maps:get(quotes,plan(snap(0,0,1))),
    ?assertError(treasury_order_already_pending,
        damage_mm_funding:before_submit(Q,config(),#{orders=>#{<<"pending">>=>Q}},snap(0,0,1),market())).
net_proceeds_never_exceed_shortfall_test()->
    C=config(),S0=snap(0,0,1),J=damage_mm_funding:observe(C,S0,#{}),
    S=damage_mm_funding:context(C,snap(<<"4.99">>,0,1),J),
    P=plan(S),[Q]=maps:get(quotes,P),Scale=damage_mm_math:scale(),
    Net=maps:get(price,Q)*maps:get(quantity,Q)*(Scale-maps:get(fee,P)) div (Scale*Scale),
    ?assert(Net=<dec(<<"0.01">>)).
funding_properties_test()->
    C=config(),M=market(),
    lists:foreach(fun(N)->
        S=snap(<<"0.25">>,0,damage_mm_math:fmt(dec(<<"0.0001">>)+N*dec(<<"0.00000001">>))),
        P=damage_mm_plan:quotes(<<"BTCUSDT">>,M,S,[],C),
        lists:foreach(fun(Q)->
            Qty=maps:get(quantity,Q),Price=maps:get(price,Q),Fee=maps:get(fee,P),
            ?assertEqual(0,Qty rem maps:get(lot,maps:get(rules,M))),
            ?assert(Qty+mul(Qty,Fee)=<N*dec(<<"0.00000001">>)),
            ?assert(mul(Price,Qty)=<dec(1)),?assertEqual(<<"SELL">>,maps:get(side,Q))
        end,maps:get(quotes,P))
    end,lists:seq(0,1000)).

%% End-to-end journal execution using the existing fake exchange (no secrets,
%% HTTP, CLN or Bitcoin wallet). Re-running reads the persisted journal.
cycle_test_()->{foreach,fun setup_cycle/0,fun cleanup_cycle/1,[
    fun(P)->?_test(begin
        C=config(),{ok,#{state:=refilling,active_orders:=1}}=run_cycle(P,C),
        ?assertEqual(1,cycle_posts()),
        J=damage_mm_cycle:journal(P,C),T=maps:get(treasury_state,J),
        ?assert(maps:get(lifetime_btc,T)>0),
        {ok,#{state:=refilling,active_orders:=1}}=run_cycle(P,C),
        ?assertEqual(1,cycle_posts()),
        ?assertEqual(T,maps:get(treasury_state,damage_mm_cycle:journal(P,C)))
    end) end,
    fun(P)->?_test(begin
        C=config(),{ok,_}=run_cycle(P,C),
        {ok,#{state:=paused,active_orders:=0}}=run_cycle(P,C#{enabled=>false}),
        T=maps:get(treasury_state,damage_mm_cycle:journal(P,C)),
        ?assert(maps:get(lifetime_btc,T)>0),
        {ok,#{state:=refill_waiting,active_orders:=0}}=run_cycle(P,C),
        ?assertEqual(1,cycle_posts())
    end) end,
    fun(P)->?_test(begin
        C=config(),damage_mm_fake_exchange:set(mode,invisible_timeout),
        ?assertMatch({error,_},run_cycle(P,C)),
        ?assertMatch({error,_},run_cycle(P,C)),?assertEqual(1,cycle_posts()),
        ?assert(maps:get(lifetime_btc,maps:get(treasury_state,damage_mm_cycle:journal(P,C)))>0)
    end) end,
    fun(P)->?_test(begin
        C=config(),{ok,_}=run_cycle(P,C),
        damage_mm_fake_exchange:set(quote,dec(5)),
        {ok,#{state:=treasury_ready,active_orders:=0}}=run_cycle(P,C),
        ?assertEqual(1,cycle_posts())
    end) end,
    fun(P)->?_test(begin
        C=config(),{ok,_}=run_cycle(P,C),
        J=damage_mm_cycle:journal(P,C),T=maps:get(treasury_state,J),
        Cap=(policy())#{daily_btc_cap=>damage_mm_math:fmt(maps:get(daily_btc,T))},
        Capped=C#{treasury=>Cap},
        %% Policy change may cancel; it must NOT exceed the new daily budget.
        {ok,_}=run_cycle(P,Capped),?assertEqual(1,cycle_posts())
    end) end
]}.
setup_cycle()->
    {ok,_}=application:ensure_all_started(crypto),
    {ok,_}=damage_mm_fake_exchange:start_link(),
    damage_mm_fake_exchange:set(uid,<<"123">>),
    damage_mm_fake_exchange:set(base_currency,<<"BTC">>),
    damage_mm_fake_exchange:set(base,dec(<<"0.01">>)),
    damage_mm_fake_exchange:set(quote,dec(<<"2.55">>)),
    damage_mm_fake_exchange:set(market,market()),
    filename:join("/tmp","dmm-funding-"++integer_to_list(erlang:unique_integer([positive]))++".journal").
cleanup_cycle(P)->damage_mm_fake_exchange:stop(),file:delete(P).
run_cycle(P,C)->damage_mm_cycle:run(<<"BTCUSDT">>,C,damage_mm_fake_exchange,P,fun()->ok end).
cycle_posts()->length([ok||{place,_}<-damage_mm_fake_exchange:events()]).
