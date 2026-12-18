-module(damage_mm_depth_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(A,damage_mm_fake_exchange).
-define(S,<<"DAMAGEUSDT">>).

market() ->
    B=damage_mm_coinstore:decode_book(#{symbol=>?S,
        b=>[[<<"0.00428">>,<<"464.28">>,1],[<<"0.00349">>,1690,1],
            [<<"0.00347">>,5400,1],[<<"0.00161">>,4340,1],[<<"0.00152">>,3590,1],
            [<<"0.00010">>,40000,1],[<<"0.00003">>,200000,1],[<<"0.00001">>,350000,1]],
        a=>[[<<"0.04529">>,<<"657.67">>,1],[<<"0.04531">>,<<"725.98">>,1]]},?S),
    maps:merge(?A:fixture_market(),B).
config() ->
    {ok,C}=damage_mm_config:validate(#{enabled=>true,expected_uid=><<"42">>,
        reference_price=><<"0.00428">>,depth_policy=>#{target_usdt=>201,
        expires_at_s=>erlang:system_time(second)+600},
        buy_budget_usdt=>210,sell_budget_base=>50000,max_order_usdt=>70}),
    C.

fixture(F) ->
    Path=filename:join("/tmp","depth-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    {ok,_}=?A:start_link(),
    try
        ?A:set(market,market()), ?A:set(base,dec(100000)), ?A:set(quote,dec(500)),
        F(Path)
    after ?A:stop(),file:delete(Path) end.
cycle(P,C) -> damage_mm_cycle:run(?S,C,?A,P,fun()->ok end).
preview(P,C) ->
    damage_mm_cycle:depth_preview(?S,C,?A:market(none,?S),?A:snapshot(none),
        ?A:active(none,?S),damage_mm_cycle:journal(P,C)).

screenshot_test() -> fixture(fun(P) ->
    ?assertMatch(#{blocked:=spread_requires_explicit_reference,
        public_mid_band:=#{spread_bps_ceiling:=16547,bid_usdt:= <<"0">>,
            ask_usdt:= <<"0">>,total_bid_usdt:= <<"52.5674184">>}},
        preview(P,damage_mm_config:defaults())),
    ?assertMatch(#{depth_check:=ok,blocked:=budget_exhausted},preview(P,config())),
    ?assertEqual([],?A:events()),?assertNot(filelib:is_file(P))
end).
guard_test() ->
    ?assertEqual({ok,damage_mm_config:defaults()},damage_mm_config:validate(#{depth_policy=>off})),
    C=config(),
    ?assertMatch({error,_},damage_mm_config:validate(C#{depth_policy=>#{target_usdt=>1}})),
    ?assertError(depth_reference_expired,damage_mm_depth:check_time(
        C#{depth_policy=>#{target_usdt=>1,expires_at_s=>1}})),
    ?assertError(depth_reference_too_long,damage_mm_depth:check_time(
        C#{depth_policy=>#{target_usdt=>1,expires_at_s=>erlang:system_time(second)+7200}})).
no_post_test() -> fixture(fun(P) ->
    C=config(),
    ?assertMatch({error,#{reason:=daily_submission_limit}},cycle(P,C#{max_daily_submitted_usdt=>400})),
    ?assertMatch({error,#{reason:=quote_spread_too_wide}},cycle(P,C#{half_spread_bps=>80})),
    ?assertMatch({error,#{reason:=insufficient_bid_depth}},cycle(P,C#{buy_budget_usdt=>25})),
    ?A:set(quote,0),
    ?assertMatch({error,#{reason:=missing_quote_side}},cycle(P,C)),
    ?assertEqual([],?A:events())
end).
partial_fill_test() -> fixture(fun(P) ->
    %% Keep two complete ladders within the cumulative 200 USDT limit.
    Big=config(),
    C=Big#{depth_policy=>(maps:get(depth_policy,Big))#{target_usdt=><<"20.1">>},
           buy_budget_usdt=>21,max_order_usdt=>7,sell_budget_base=>5000},
    ?assertMatch({ok,#{active_orders:=6,owned_depth:=#{spread_bps_ceiling:=141}}},cycle(P,C)),
    [B,A|_]=[?A:order(none,I)||{place,I}<-?A:events()],
    ?assertEqual({<<"BUY">>,<<"SELL">>},{maps:get(side,B),maps:get(side,A)}),
    ?assertMatch({ok,#{active_orders:=6,owned_depth:=#{spread_bps_ceiling:=141}}},cycle(P,C)),
    ?assertEqual(6,length(?A:events())),
    ?A:inject(B#{status=><<"PARTIAL_FILLED">>,remaining=>dec(1),filled=>maps:get(quantity,B)-dec(1)}),
    ?assertMatch({ok,#{active_orders:=6,owned_depth:=#{spread_bps_ceiling:=141}}},cycle(P,C)),
    ?assertEqual(12,length([I||{place,I}<-?A:events()])),
    ?assertMatch({error,#{reason:=depth_reference_expired}},
        cycle(P,C#{depth_policy=>#{target_usdt=><<"20.1">>,expires_at_s=>1}})),
    ?assertEqual([],?A:active(none,?S))
end).
