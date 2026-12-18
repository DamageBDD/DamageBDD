-module(damage_mm_inventory_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,scale/0,mul/2]).
-define(I,damage_mm_inventory).
-define(B,<<"DAMAGE">>).
-define(Q,<<"USDT">>).

policy() -> #{target_base_bps=>5000,max_skew_bps=>100,sell_budget_usdt=><<"2">>}.
config(P) ->
    (damage_mm_config:defaults())#{
        native_policy=>#{inventory=>P},levels=>2,max_order_usdt=>1,
        buy_budget_usdt=>2,sell_budget_base=>500,reserve_usdt=><<"0.25">>}.
market() -> #{rules=>#{base=>?B,quote=>?Q,fee=>dec("0.002")}}.
snapshot(B,Q) ->
    #{balances=>#{?B=>#{available=>dec(B),frozen=>0},
                 ?Q=>#{available=>dec(Q),frozen=>0}}}.
frozen(S,Asset,N) ->
    #{balances:=Bs}=S,
    #{available:=A}=B=maps:get(Asset,Bs),
    S#{balances=>Bs#{Asset=>B#{available=>A-dec(N),frozen=>dec(N)}}}.
sample() -> snapshot("773798.4","21.54102177240268").
size_for(C,S,R) -> ?I:size(C,market(),S,[],dec(R)).

policy_test() ->
    P=policy(),
    ?assertEqual(ok,?I:validate(P)),
    ?assertEqual(ok,?I:validate(P#{max_skew_bps=>0,target_base_bps=>9999})),
    lists:foreach(fun(X)->?assertError(invalid_inventory_policy,?I:validate(X)) end,
      [off,#{},P#{extra=>0},P#{target_base_bps=>0},P#{target_base_bps=>10000},
       P#{max_skew_bps=>9001},P#{max_skew_bps=>-1},P#{max_skew_bps=>10.1},
       P#{sell_budget_usdt=>0},P#{sell_budget_usdt=>0.1},P#{sell_budget_usdt=><<"-2">>}]).

reported_wallet_test() ->
    C=config(policy()),
    lists:foreach(fun(R)->
        {Sized,I}=size_for(C,sample(),R),
        ?assert(maps:get(base_value_bps,I)>9900),
        ?assert(maps:get(buy_cut_bps,I)>0),
        ?assertEqual(0,maps:get(sell_cut_bps,I)),
        ?assert(maps:get(buy_order_cap,Sized)*2>=dec("1.95")),
        ?assert(maps:get(buy_order_cap,Sized)<dec(1)),
        ?assertEqual(dec(1),maps:get(sell_order_cap,Sized)),
        ?assert(dec(maps:get(sell_budget_base,Sized))=<dec(500)),
        ?assert(dec(maps:get(buy_budget_usdt,Sized))=<dec(2)),
        ?assertEqual(maps:get(reserve_usdt,C),maps:get(reserve_usdt,Sized))
    end,["0.00428","0.02514","0.046"]).

direction_test() ->
    C=config((policy())#{max_skew_bps=>4000}),
    {_,Balanced}=size_for(C,snapshot(100,100),1),
    ?assertMatch(#{base_value_bps:=5000,buy_cut_bps:=0,sell_cut_bps:=0},Balanced),
    {_,Heavy}=size_for(C,snapshot(90,10),1),
    ?assertMatch(#{base_value_bps:=9000,buy_cut_bps:=3200,sell_cut_bps:=0},Heavy),
    {_,Light}=size_for(C,snapshot(10,90),1),
    ?assertMatch(#{base_value_bps:=1000,buy_cut_bps:=0,sell_cut_bps:=3200},Light),
    {_,Shifted}=size_for(config((policy())#{target_base_bps=>9000}),snapshot(90,10),1),
    ?assertMatch(#{buy_cut_bps:=0,sell_cut_bps:=0},Shifted).

frozen_and_capacity_test() ->
    C=config(policy()), S=snapshot(90,10),
    {_,I}=size_for(C,S,1),
    Restricted=frozen(frozen(S,?B,89),?Q,9),
    {Sized,I2}=size_for(C,Restricted,1),
    ?assertEqual(maps:get(buy_cut_bps,I),maps:get(buy_cut_bps,I2)),
    ?assert(dec(maps:get(buy_budget_usdt,Sized))=<dec("0.75")),
    ?assert(dec(maps:get(sell_budget_base,Sized))<dec(1)),
    O=#{client_id=><<"A">>,status=><<"SUBMITTED">>,side=><<"BUY">>,remaining=>dec(10)},
    Limited=C#{max_base_inventory=>100},
    ?assertError(inventory_two_sided_unfunded,?I:size(Limited,market(),S,[O],dec(1))),
    ?assertMatch({_,_},?I:size(Limited,market(),S#{virtual_own_ids=>[<<"A">>]},[O],dec(1))).

empty_and_invalid_test() ->
    C=config(policy()),S=snapshot(5,5),
    lists:foreach(fun(X)->?assertError(inventory_two_sided_unfunded,size_for(C,X,1)) end,
        [snapshot(0,0),snapshot(0,5),snapshot(5,"0.25"),frozen(S,?Q,5),frozen(S,?B,5)]),
    ?assertError(invalid_inventory_snapshot,size_for(C,#{balances=>#{}},1)),
    ?assertError(invalid_inventory_snapshot,size_for(C,S,0)),
    ?assertError(invalid_inventory_snapshot,?I:size(C,market(),S,[],1.1)).

cap_grid_test() ->
    Fee=dec("0.004"),
    lists:foreach(fun({N,Cut,D,U,R})->
        C=(config((policy())#{max_skew_bps=>Cut,sell_budget_usdt=><<"1.5">>}))#{
            levels=>N,reserve_base=>1,buy_budget_usdt=><<"1.8">>,sell_budget_base=>30},
        {Sized,I}=size_for(C,snapshot(D,U),R),
        #{buy_order_cap:=Buy,sell_order_cap:=Sell}=Sized,
        BuyBudget=dec(maps:get(buy_budget_usdt,Sized)),
        SellBudget=dec(maps:get(sell_budget_base,Sized)),
        ?assert(Buy>0 andalso Buy=<dec(1) andalso Sell>0 andalso Sell=<dec(1)),
        ?assert(maps:get(buy_cut_bps,I)=<Cut andalso maps:get(sell_cut_bps,I)=<Cut),
        ?assert(N*(Buy+mul(Buy,Fee))=<BuyBudget),
        ?assert(BuyBudget=<min(dec("1.8"),dec(U)-dec("0.25"))),
        ?assert(SellBudget=<dec(30)),
        ?assert(SellBudget+mul(SellBudget,Fee)=<dec(D)-dec(1)),
        ?assert(N*Sell=<dec("1.5")),
        ?assert(SellBudget*dec(R)=<N*Sell*scale())
    end,[{N,K,D,U,R}||N<-[1,2,8],K<-[0,100,9000],D<-["1.02",100,10000],
                      U<-["0.27",10],R<-["0.00428","0.1","3.9"]]).
