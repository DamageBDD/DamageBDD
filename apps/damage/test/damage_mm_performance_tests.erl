-module(damage_mm_performance_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(M,damage_mm_performance).
-define(S,<<"DAMAGEUSDT">>).
-define(U,<<"42">>).
-define(C,#{native_policy=>#{}}).
-define(B,<<"DAMAGE">>).
-define(Q,<<"USDT">>).

balances(B,F,Q,G) ->
    #{uid=>?U,balances=>#{?B=>#{available=>dec(B),frozen=>dec(F)},
                         ?Q=>#{available=>dec(Q),frozen=>dec(G)}}}.
initial() -> ?M:observe(?C,balances(100,0,50,0),#{uid=>?U,orders=>#{}}).
report(J) -> maps:get(performance,?M:summary(J)).
order(Side) ->
    #{symbol=>?S,client_id=>damage_mm_plan:new_id(?S),order_id=><<"12345">>,
      side=>Side,quantity=>dec(10),price=>dec("2.50"),status=><<"SUBMITTED">>,filled=>0}.
fill(Old,Q,N) ->
    Old#{filled=>dec(Q),cum_amount=>dec(N),status=><<"PARTIAL_FILLED">>}.
record(Old,New,J) -> ?M:fill(?C,Old,New,J).

snapshot_test() ->
    J=initial(),
    Moved=?M:observe(?C,balances(90,10,35,15),J),
    ?assertEqual(J,Moved),
    New=?M:observe(?C,balances("109.9",0,"25.5",0),J),
    ?assertMatch(#{baseline:=#{?B:= <<"100">>,?Q:= <<"50">>},
        change:=#{?B:= <<"9.9">>,?Q:= <<"-24.5">>},
        fees:=unavailable,realized_pnl_usdt:=unavailable},report(New)),
    ?assertMatch(#{change:=unavailable,latest:=unavailable},
        report(?M:observe(?C,#{uid=>?U,balances=>#{}},J))),
    ?assertError(exchange_account_identity_changed,
        ?M:observe(?C,#{uid=><<"wrong">>,balances=>#{}},J)).

legacy_test() ->
    Bare=#{uid=>?U},
    ?assertEqual(Bare,?M:observe(#{},balances(1,2,3,4),Bare)),
    ?assertEqual(#{},?M:summary(Bare)),
    O=order(<<"BUY">>),New=fill(O,2,5),
    J=initial(),
    ?assertEqual(J,?M:fill(#{},O,New,J)),
    Disabled=?M:observe(#{},balances(1,2,3,4),J),
    ?assertEqual(Disabled,record(O,New,Disabled)),
    ?assertEqual(J,record(O,New#{symbol=><<"BTCUSDT">>},J)),
    Foreign=O#{client_id=><<"outside">>},
    ?assertEqual(J,record(Foreign,fill(Foreign,1,2),J)).

repeated_partial_and_terminal_test() ->
    J=initial(), O=order(<<"BUY">>), A=fill(O,2,"4.85"), B=fill(O,3,"7.24"),
    T=B#{status=><<"CANCELED">>,remaining=>dec(7)},
    J1=record(O,A,J), J2=record(A,B,J1),
    ?assertEqual(J1,record(O,A,J1)),
    ?assertEqual(J2,record(B,T,J2)),
    ?assertEqual(J2,record(O,A,J2)),
    ?assertMatch(#{buy:=#{quantity_damage:= <<"3">>,priced_damage:= <<"3">>,
                   gross_usdt:= <<"7.24">>}},report(J2)),
    S=order(<<"SELL">>), F=(fill(S,10,26))#{status=><<"FILLED">>},
    J3=record(S,F,J2),
    ?assertMatch(#{sell:=#{quantity_damage:= <<"10">>,gross_usdt:= <<"26">>}},report(J3)),
    ?assertEqual(J3,record(S,F,J3)).

absent_amount_and_late_catchup_test() ->
    O=order(<<"BUY">>),
    A=O#{filled=>dec(2),remaining=>dec(8)},
    J1=record(O,A,initial()),
    ?assertMatch(#{buy:=#{gross_usdt:=unavailable,known_usdt:= <<"0">>}},report(J1)),
    B=fill(O,2,"4.9"),
    J2=record(A,B,J1),
    ?assertMatch(#{buy:=#{gross_usdt:= <<"4.9">>,quantity_damage:= <<"2">>}},report(J2)),
    J3=record(B,fill(O,4,"4.9"),J2),
    ?assertMatch(#{buy:=#{gross_usdt:=unavailable,known_usdt:= <<"4.9">>}},report(J3)),
    J4=record(B,fill(O,4,"9.8"),J3),
    ?assertMatch(#{buy:=#{gross_usdt:= <<"9.8">>,quantity_damage:= <<"4">>}},report(J4)).

preexisting_order_test() ->
    O=order(<<"SELL">>), A=fill(O,2,5), B=fill(O,3,"7.6"),
    ?assertMatch(#{sell:=#{gross_usdt:= <<"2.6">>,quantity_damage:= <<"1">>}},
                 report(record(A,B,initial()))),
    NoAmount=maps:remove(cum_amount,A),
    J=record(NoAmount,B,initial()),
    ?assertMatch(#{sell:=#{gross_usdt:=unavailable,quantity_damage:= <<"1">>}},report(J)),
    ?assertMatch(#{sell:=#{gross_usdt:=unavailable,known_usdt:= <<"2.5">>,
                           quantity_damage:= <<"2">>}},report(record(B,fill(O,4,"10.1"),J))).

restart_test() ->
    Path=filename:join("/tmp","performance-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(10)))),
    try
        O=order(<<"BUY">>), A=fill(O,5,12),
        J=record(O,A,initial()),
        ok=damage_mm_disk:write(Path,J),
        Reloaded=damage_mm_disk:read(Path,#{}),
        ?assertEqual(J,record(O,A,Reloaded))
    after file:delete(Path) end.

marks_bounded_test() ->
    O=order(<<"BUY">>),A=fill(O,2,5),
    J=(record(O,A,initial()))#{orders=>#{maps:get(client_id,O)=>A}},
    Final=lists:foldl(fun(_,Acc)->
        S=order(<<"SELL">>),record(S,fill(S,1,3),Acc)
    end,J,lists:seq(1,300)),
    ?assertEqual(256,map_size(maps:get(marks,maps:get(performance,Final)))),
    ?assertEqual(Final,record(O,A,Final)),
    ?assertMatch(#{sell:=#{gross_usdt:= <<"900">>}},report(Final)).

opening() -> #{uid=>?U,quantity=>0,cost_usdt=>0}.
buy() -> #{uid=>?U,symbol=>?S,trade_id=><<"1">>,ts_ms=>10,side=><<"BUY">>,
           quantity=>10,notional_usdt=>20,fee_currency=>?B,fee=>1}.
sell() -> (buy())#{trade_id=><<"2">>,ts_ms=>20,side=><<"SELL">>,
                    quantity=>9,notional_usdt=>30,fee_currency=>?Q,fee=>"0.5"}.
settled_net_test() ->
    ?assertMatch({ok,#{closing_damage:= <<"0">>,closing_cost_usdt:= <<"0">>,
        fees:=#{?B:= <<"1">>,?Q:= <<"0.5">>},realized_pnl_usdt:= <<"9.5">>}},
        ?M:settled(opening(),[buy(),sell()])),
    B=(buy())#{fee_currency=>?Q,fee=>1},
    S=(sell())#{fee_currency=>?B,fee=>1,notional_usdt=>18},
    ?assertMatch({ok,#{closing_damage:= <<"0">>,realized_pnl_usdt:= <<"-3">>}},
                 ?M:settled(opening(),[B,S])),
    ?assertMatch({ok,#{closing_damage:= <<"9">>,closing_cost_usdt:= <<"15">>,
                        realized_pnl_usdt:= <<"14.5">>}},
        ?M:settled(#{uid=>?U,quantity=>9,cost_usdt=>10},[buy(),sell()])).

invalid_history_test_() ->
    [?_assertEqual({error,invalid_execution_history},?M:settled(Opening,Rows))
     ||{Opening,Rows}<-[{#{},[buy()]},{opening(),[]},{opening(),[buy(),buy()]},
        {opening(),[sell()]},{opening(),[buy(),(sell())#{ts_ms=>1}]},
        {opening(),[(buy())#{uid=><<"other">>}]},{opening(),[maps:remove(fee,buy())]},
        {opening(),[(buy())#{fee_currency=><<"BTC">>}]},
        {opening(),[(buy())#{symbol=><<"BTCUSDT">>}]},
        {opening(),[(buy())#{fee=>10}]},{opening(),[(buy())#{fee=>0.1}]}]].
