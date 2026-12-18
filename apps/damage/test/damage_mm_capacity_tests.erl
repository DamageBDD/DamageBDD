-module(damage_mm_capacity_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,mul/2]).

market() -> #{rules=>#{base=><<"DAMAGE">>,quote=><<"USDT">>,fee=>dec("0.002")}}.
snapshot(Amount) ->
    #{balances=>#{<<"USDT">>=>#{available=>dec(Amount),frozen=>dec(5000)}}}.
config() ->
    (damage_mm_config:defaults())#{reserve_usdt=><<"0.25">>,buy_budget_usdt=>2,
        levels=>2,max_order_usdt=>1,max_daily_submitted_usdt=>1000}.
report(C,Amount,T)->damage_mm_capacity:report(C,market(),snapshot(Amount),T).
starter(J)->damage_mm_capacity:report(damage_mm_risk:starter_limits(),market(),
                                      snapshot("21.54102177240268"),"1.95",J).

current_account_test()->
    #{status:=blocked,minimum_available_usdt:= <<"202.054">>,
      shortfall_usdt:= <<"180.51297822759732">>,blockers:=Why,
      bid_wallet_upper_usdt:=Bound,minimum_two_sided_submission_usdt:= <<"402">>}=R=
        report(config(),"21.54102177240268",201),
    ?assertEqual([available_usdt,buy_budget_usdt,levels_times_max_order],Why),
    ?assert(dec(maps:get(bid_upper_usdt,R))<dec(2)),
    Capacity=dec(Bound),Free=dec("21.54102177240268")-dec("0.25"),Fee=dec("0.004"),
    ?assert(Capacity+mul(Capacity,Fee)=<Free),
    ?assert(Capacity+1+mul(Capacity+1,Fee)>Free).

minimum_cash_test()->
    ?assertMatch(#{status:=requires_price_checks,blockers:=[],shortfall_usdt:= <<"0">>},
                 report(config(),"1.254",1)),
    ?assertMatch(#{status:=blocked,blockers:=[available_usdt],bid_wallet_upper_usdt:= <<"0">>},
                 report(config(),"0.2",1)),
    ?assertMatch(#{shortfall_usdt:= <<"0.000000000000000001">>},
                 report(config(),"1.253999999999999999",1)).

caps_test()->
    C=(config())#{max_daily_submitted_usdt=><<"1.99">>,
       native_policy=>#{risk=>#{daily_buy_usdt=>1},inventory=>#{sell_budget_usdt=><<"0.95">>}}},
    ?assertMatch(#{blockers:=[max_daily_submitted_usdt,daily_buy_usdt,sell_budget_usdt],
                   two_sided_upper_per_side_usdt:= <<"0.95">>,shortfall_usdt:= <<"0">>},
                 report(C,100,1)),
    ?assertMatch(#{blockers:=[max_daily_submitted_usdt],
                   two_sided_upper_per_side_usdt:= <<"0.995">>},
                 report(maps:remove(native_policy,C),100,1)).

two_unfilled_trials_test()->
    %% Each canceled pair submitted 232.17 * 0.00429 + 20 * 0.04599.
    Submitted=2*(mul(dec("232.17"),dec("0.00429"))+mul(dec(20),dec("0.04599"))),
    #{assumptions:=Assumptions,blockers:=[max_daily_submitted_usdt],
      limits_usdt:=#{daily_submission:= <<"4">>},
      daily_submitted_usdt:= <<"3.8316186">>,daily_remaining_usdt:= <<"0.1683814">>,
      bid_upper_usdt:= <<"0.1683814">>,two_sided_upper_per_side_usdt:= <<"0.0841907">>,
      native_limits:=#{buy_debit_usdt:= <<"0">>,sell_debit_base:= <<"0">>}}=
        starter(#{submitted=>Submitted}),
    ?assertNot(lists:member(unused_daily_caps,Assumptions)),
    ?assert(lists:member(unused_daily_caps,maps:get(assumptions,report(config(),100,1)))),
    ?assertMatch(#{daily_remaining_usdt:= <<"0">>,bid_upper_usdt:= <<"0">>,
                   two_sided_upper_per_side_usdt:= <<"0">>},starter(#{submitted=>dec(5)})).

native_daily_debits_test()->
    J=#{submitted=>dec("0.01"),native_buy_debit=>dec("1.498"),native_sell_debit=>dec(300)},
    ?assertMatch(#{status:=blocked,blockers:=[daily_buy_usdt],
                   native_limits:=#{buy_debit_usdt:= <<"1.498">>,sell_debit_base:= <<"300">>,
                                    buy_left_usdt:= <<"0.502">>,sell_left_base:= <<"200">>},
                   bid_upper_usdt:= <<"0.5">>,two_sided_upper_per_side_usdt:= <<"0.5">>},
                 starter(J)),
    ?assertMatch(#{blockers:=[daily_buy_usdt,daily_sell_base],
                   native_limits:=#{buy_left_usdt:= <<"0">>,sell_left_base:= <<"0">>},
                   two_sided_upper_per_side_usdt:= <<"0">>},
                 starter(J#{native_buy_debit=>dec(3),native_sell_debit=>dec(501)})),
    ?assertMatch(#{blockers:=[daily_sell_base],two_sided_upper_per_side_usdt:= <<"0">>},
                 starter(#{submitted=>0,native_sell_debit=>dec(500)})).

gross_remaining_test()->
    J=damage_mm_cycle:roll_day(#{submitted=>dec(199),day=>0}),
    #{daily_remaining_usdt:= <<"4">>,blockers:=[gross_budget],
      gross_budget:=#{remaining_usdt:= <<"0.204">>},
      two_sided_upper_per_side_usdt:=Max}=starter(J),
    ?assert(dec(Max)<dec("0.102")).

malformed_test()->
    ?assertError(invalid_capacity_snapshot,damage_mm_capacity:report(config(),market(),#{},201)),
    ?assertError(invalid_capacity_journal,starter(#{})),
    ?assertError(invalid_capacity_journal,starter(#{submitted=>-1})),
    ?assertError(invalid_native_debit,starter(#{submitted=>0,native_buy_debit=>-1})),
    ?assertError(invalid_capacity_target,report(config(),1,0)).
