-module(damage_mm_stress_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-import(damage_mm_stress,[report/4]).

quote(Side,P,Q) -> #{side=>Side,price=>dec(P),quantity=>dec(Q)}.

one_sided_stress_test() ->
    B=quote(<<"BUY">>,"9.9",100),S=quote(<<"SELL">>,"10.1",100),
    R=report([B,S],dec(10),dec("0.004"),2000),
    ?assertMatch(#{scope:=single_ladder,mode:=hypothetical,shock_bps:=2000,
        all_buys:=#{debit_usdt:= <<"993.96">>,received_damage:= <<"100">>,
                    down_price_usdt:= <<"8">>,vs_hold_usdt:= <<"-193.96">>,
                    at_zero_vs_hold_usdt:= <<"-993.96">>},
        all_sells:=#{debit_damage:= <<"100.4">>,received_usdt:= <<"1010">>,
                     up_price_usdt:= <<"12">>,vs_hold_usdt:= <<"-194.8">>}},R),
    ?assertEqual(maps:get(all_buys,R),maps:get(all_buys,report([B],dec(10),dec("0.004"),2000))),
    ?assertEqual(maps:get(all_sells,R),maps:get(all_sells,report([S],dec(10),dec("0.004"),2000))).

small_shock_and_full_drop_test() ->
    Qs=[quote(<<"BUY">>,8,2),quote(<<"BUY">>,9,1),quote(<<"SELL">>,12,1)],
    ?assertMatch(#{all_buys:=#{vs_hold_usdt:= <<"4.997">>},
                   all_sells:=#{vs_hold_usdt:= <<"1.999">>}},report(Qs,dec(10),0,1)),
    ?assertMatch(#{all_buys:=#{down_price_usdt:= <<"0">>,vs_hold_usdt:= <<"-25">>,
                               at_zero_vs_hold_usdt:= <<"-25">>},
                   all_sells:=#{up_price_usdt:= <<"20">>,vs_hold_usdt:= <<"-8">>}},
                 report(Qs,dec(10),0,10000)),
    ?assertMatch(#{all_buys:=#{debit_usdt:= <<"0">>,vs_hold_usdt:= <<"0">>},
                   all_sells:=#{debit_damage:= <<"0">>,vs_hold_usdt:= <<"0">>}},
                 report([],dec(10),0,10000)).

per_order_rounding_test() ->
    B=#{side=><<"BUY">>,price=>1,quantity=>1}, S=B#{side=><<"SELL">>},
    ?assertMatch(#{all_buys:=#{debit_usdt:= <<"0.000000000000000004">>,
                               down_price_usdt:= <<"0">>},
                   all_sells:=#{debit_damage:= <<"0.000000000000000004">>,
                                received_usdt:= <<"0">>,
                                up_price_usdt:= <<"0.000000000000000002">>}},
                 report([B,S,B,S],1,dec("0.004"),500)).

invalid_inputs_test_() ->
    [?_assertError(invalid_stress_input,report([],R,F,S)) ||
       {R,F,S}<-[{1,0,0},{1,0,10001},{1,0,1.5},{0,0,100},{1,-1,100},{1,0.1,100}]] ++
    [?_assertError(invalid_stress_quote,report([Q],dec(1),0,100)) ||
       Q<-[#{},quote(<<"BAD">>,1,1),quote(<<"BUY">>,1,0),quote(<<"SELL">>,0,1),
           #{side=><<"BUY">>,price=>1.0,quantity=>1}]].
