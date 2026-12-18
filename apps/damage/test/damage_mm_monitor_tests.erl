%% Apache-2.0. Offline observations only.
-module(damage_mm_monitor_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(M,damage_mm_monitor).

policy() ->
    (damage_mm_config:defaults())#{native_policy=>#{},depth_policy=>#{target_usdt=>1}}.
book() ->
    #{bids=>[{dec("0.00995"),dec(200)}],asks=>[{dec("0.01005"),dec(200)}],
      fetched_mono=>erlang:monotonic_time(millisecond)}.
owned() ->
    [#{side=><<"BUY">>,status=><<"SUBMITTED">>,price=>dec("0.00995"),
       quantity=>dec(150),remaining=>dec(150)},
     #{side=><<"SELL">>,status=><<"PARTIAL_FILLED">>,price=>dec("0.01005"),
       quantity=>dec(200),remaining=>dec(100)}].
observe(B,Os,J) -> ?M:observe(policy(),B,Os,dec("0.01"),J).

legacy_unchanged_test() ->
    J=#{orders=>#{},version=>1},
    ?assertEqual(J,?M:observe(#{},book(),owned(),dec(1),J)),
    ?assertEqual(J,?M:failure(#{native_policy=>off},stale_market,J)),
    ?assertEqual(#{},?M:summary(J)),
    ?assertEqual([],?M:history(J)).

partial_liquidity_test() ->
    [Buy,Sell]=owned(),
    Good=observe(book(),owned(),#{}),
    [#{owned:=D,public:=P}]=?M:history(Good),
    ?assertMatch(#{check:=ok,bid_usdt:= <<"1.4925">>,ask_usdt:= <<"1.005">>,
                   spread_bps_ceiling:=100,mid_drift_bps:=0},D),
    ?assertMatch(#{check:=ok,bid_usdt:= <<"1.99">>,ask_usdt:= <<"2.01">>},P),
    Small=observe(book(),[Buy,Sell#{remaining=>dec(1)}],Good),
    ?assertMatch(#{monitor:=#{latest_event:=#{owned:=#{check:=insufficient_ask_depth}},
       observed_samples:=2,owned_sample_pass_bps:=5000,public_sample_pass_bps:=10000,
       last_sample_fresh:=true}},?M:summary(Small)).

no_phantom_depth_test() ->
    [Buy,Sell]=owned(),
    Os=[Buy,Sell#{status=><<"SUBMITTING">>},Sell#{status=><<"CANCELED">>},
        maps:without([remaining,status],Sell)],
    [E]=?M:history(observe(book(),Os,#{})),
    ?assertMatch(#{owned:=#{check:=missing_quote_side,spread_bps_ceiling:=undefined,
                            ask_usdt:= <<"0">>,mid_drift_bps:=undefined}},E).

wide_book_test() ->
    B=(book())#{bids=>[{dec("0.00428"),dec(10000)}],asks=>[{dec("0.046"),dec(2000)}]},
    [E]=?M:history(observe(B,[],#{})),
    ?assertMatch(#{public:=#{spread_bps_ceiling:=16596,mid_drift_bps:=15140,
                   bid_usdt:= <<"0">>,ask_usdt:= <<"0">>,check:=insufficient_both_sides}},E).

strict_spread_and_inclusive_band_test() ->
    B=(book())#{bids=>[{dec("0.009925"),dec(200)},{dec("0.0098"),dec(100)},
                       {dec("0.009799"),dec(10000)}],
                asks=>[{dec("0.010075"),dec(200)}]},
    [#{public:=P}]=?M:history(observe(B,[],#{})),
    ?assertMatch(#{spread_bps_ceiling:=150,check:=quote_spread_too_wide,
                   bid_usdt:= <<"2.965">>},P),
    B2=B#{asks=>[{dec("0.0100749"),dec(200)}]},
    [#{public:=P2}]=?M:history(observe(B2,[],#{})),
    ?assertMatch(#{spread_bps_ceiling:=150,check:=ok,mid_drift_bps:= -1},P2).

stale_and_failed_test() ->
    Old=observe((book())#{fetched_mono=>erlang:monotonic_time(millisecond)-60000},[],#{}),
    Future=observe((book())#{fetched_mono=>erlang:monotonic_time(millisecond)+60000},[],Old),
    Expired=observe((book())#{reference_expires_at_ms=>0},[],Future),
    Bad=observe(#{},[],Expired),
    J=?M:failure(policy(),{mm_stage,market,{exchange_rejected,<<"400">>,
                #{message=><<"credential_should_never_appear">>}}},Bad),
    ?assertMatch(#{monitor:=#{latest_event:=#{kind:=failure,reason:=exchange_rejected},
                   failure_events:=2,stale_events:=3,observed_samples:=0,
                   last_sample_fresh:=false,owned_sample_pass_bps:=undefined}},?M:summary(J)),
    ?assertEqual(nomatch,binary:match(term_to_binary(J),<<"credential_should_never_appear">>)),
    [F|_]=?M:history(?M:failure(policy(),never_persist_raw_atom,J)),
    ?assertEqual(cycle_failed,maps:get(reason,F)).

bounded_history_test() ->
    J=lists:foldl(fun(_,Acc)->observe(book(),owned(),Acc) end,
                  ?M:failure(policy(),stale_reference,#{}),lists:seq(1,110)),
    ?assertEqual(96,length(?M:history(J))),
    ?assert(erlang:external_size(J)<131072),
    ?assertEqual(J,binary_to_term(term_to_binary(J),[safe])),
    ?assertMatch(#{monitor:=#{observed_samples:=96,stale_events:=0}},?M:summary(J)).
