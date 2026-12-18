%% Apache-2.0. Single passive pair for an otherwise empty DAMAGE/USDT account.
%% Caller verifies account identity, open orders and remaining journal limits.
-module(damage_mm_pair).
-export([plan/3]).
-import(damage_mm_math,[dec/1,fmt/1,mul/2,cost/3,scale/0]).
-define(S,<<"DAMAGEUSDT">>).

plan(#{enabled:=false,strategy:=market_making}=C,
     #{symbol:=?S,bid:=Bid,ask:=Ask,fetched_mono:=Time,
       rules:=#{base:= <<"DAMAGE">>,quote:= <<"USDT">>,fee:=Maker,
                tick:=Tick,lot:=Lot}=R}=M,
     #{balances:=#{<<"DAMAGE">>:=#{available:=Base,frozen:=Frozen},
                   <<"USDT">>:=#{available:=Cash}}}=Snap)
  when is_integer(Bid),Bid>0,is_integer(Ask),Ask>Bid,is_integer(Time),
       is_integer(Tick),Tick>0,is_integer(Lot),Lot>0,is_integer(Maker),Maker>=0,
       is_integer(Base),Base>=0,is_integer(Frozen),Frozen>=0,is_integer(Cash),Cash>=0 ->
    ok=damage_mm_plan:fresh(M,C),
    require(maps:get(native_policy,C,off)=:=off andalso maps:get(depth_policy,C,off)=:=off,
            incompatible_pair_policy),
    require(Bid rem Tick=:=0 andalso Ask rem Tick=:=0,invalid_pair_tick),
    B=Bid+Tick,A=Ask-Tick,
    require(A>B,pair_spread_too_narrow),
    Buffer=maps:get(fee_buffer_bps,C)*scale() div 10000,
    Fee=Maker+Buffer,
    require(A-B>mul(A,Fee)+mul(B,Fee),pair_spread_below_fees),
    Cap=min(dec(1),dec(maps:get(max_order_usdt,C))),
    BuyLimit=lists:min([Cap,dec(maps:get(buy_budget_usdt,C)),
                        Cash-dec(maps:get(reserve_usdt,C))]),
    Room=dec(maps:get(max_base_inventory,C))-Base-Frozen,
    Free=Base-dec(maps:get(reserve_base,C)),
    SellLimit=min(dec(20),dec(maps:get(sell_budget_base,C))),
    require(BuyLimit>0 andalso Room>0,pair_buy_unfunded),
    require(Free>0 andalso SellLimit>0,pair_sell_unfunded),
    BuyQty=lots(Lot,min(Room,BuyLimit*scale() div B),
                fun(Q)->cost(B,Q,Fee)=<BuyLimit end),
    SellQty=lots(Lot,min(SellLimit,Cap*scale() div A),
                 fun(Q)->Q+mul(Q,Fee)=<Free andalso sell_value(A,Q,Fee)=<Cap end),
    Buy=#{symbol=>?S,side=><<"BUY">>,price=>B,quantity=>BuyQty},
    Sell=#{symbol=>?S,side=><<"SELL">>,price=>A,quantity=>SellQty},
    check(Buy,M,Snap,C,pair_buy_outside_limits),
    check(Sell,M,Snap,C,pair_sell_outside_limits),
    require(damage_mm_depth:charge([Buy,Sell])=<dec(maps:get(max_daily_submitted_usdt,C)),
            daily_submission_limit),
    BuyCost=cost(B,BuyQty,Fee),
    SellCost=sell_value(A,SellQty,Fee),
    Display=#{symbol=>?S,book_bid=>fmt(Bid),book_ask=>fmt(Ask),
              book_spread=>fmt(Ask-Bid),spread=>fmt(A-B),
              maker_fee=>fmt(Maker),fee_buffer=>fmt(Buffer),fee_with_buffer=>fmt(Fee),
              buy=>#{price=>fmt(B),quantity_damage=>fmt(BuyQty),notional_usdt=>fmt(mul(B,BuyQty)),
                     maximum_debit_usdt=>fmt(BuyCost),maximum_value_usdt=>fmt(BuyCost)},
              sell=>#{price=>fmt(A),quantity_damage=>fmt(SellQty),notional_usdt=>fmt(mul(A,SellQty)),
                      maximum_debit_damage=>fmt(SellQty+mul(SellQty,Fee)),
                      maximum_value_usdt=>fmt(SellCost)},
              maximum_turnover_usdt=>fmt(BuyCost+SellCost)},
    #{quotes=>[Buy,Sell],fee=>Fee,market_rules=>R,display=>Display};
plan(_,_,_) -> error(invalid_pair_inputs).

%% The two fee currencies can round differently at the smallest unit.
sell_value(P,Q,F) -> max(cost(P,Q,F),mul(P,Q+mul(Q,F))).

%% Search in integer lots using the same rounded debits as the funding guard.
lots(Lot,Limit,F) -> search(0,Limit div Lot,fun(N)->F(N*Lot) end)*Lot.
search(L,L,_) -> L;
search(L,H,F) ->
    N=(L+H+1) div 2,
    case F(N) of true->search(N,H,F);false->search(L,N-1,F) end.

check(Q,M,Snap,C,Reason) ->
    try damage_mm_plan:affordable(Q,M,Snap,{[],C})
    catch error:stale_market -> error(stale_market);
          error:_ -> error(Reason)
    end.
require(true,_) -> ok;
require(false,Reason) -> error(Reason).
