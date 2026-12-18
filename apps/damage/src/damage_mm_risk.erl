%% Apache-2.0. Opt-in DAMAGE/USDT controls. No order or wallet side effects.
-module(damage_mm_risk).
-export([starter_limits/0,profile/4,activation/2,validate/1,load_modules/0,account/3,reference/4,
         prices/3,check_charge/4,record/4,limits/2,public_reference/1]).
-import(damage_mm_math,[dec/1,fmt/1,scale/0,mul/2,cost/3,ceil_div/2]).
-define(S, <<"DAMAGEUSDT">>).

%% Only returns an unpersisted policy patch. Never infer a price from a wide book.
profile(Path,Sources,Floor,Ceiling) ->
    Limits=starter_limits(), Native=maps:get(native_policy,Limits),
    Patch=Limits#{native_policy=>Native#{reference=>#{path=>Path,sources=>Sources},
        risk=>(maps:get(risk,Native))#{price_floor=>Floor,price_ceiling=>Ceiling}}},
    case damage_mm_config:validate(Patch) of
        {ok,_}->{ok,Patch};
        Error->Error
    end.

%% Shared sizing inputs only. Incomplete without sources and reviewed bounds.
starter_limits() ->
    #{strategy=>market_making,treasury=>undefined,reference_price=>independent,
      native_policy=>#{inventory=>#{target_base_bps=>5000,max_skew_bps=>100,sell_budget_usdt=><<"2">>},
         risk=>#{daily_buy_usdt=><<"2">>,daily_sell_base=><<"500">>}},
      depth_policy=>#{target_usdt=><<"1.95">>},levels=>2,fee_buffer_bps=>20,
      half_spread_bps=>50,level_step_bps=>25,max_spread_bps=>500,
      max_reference_move_bps=>200,reprice_bps=>15,refresh_ms=>10000,
      quote_lifetime_ms=>60000,max_order_usdt=><<"1">>,max_daily_submitted_usdt=><<"4">>,
      reserve_usdt=><<"19.5">>,buy_budget_usdt=><<"2">>,sell_budget_base=><<"500">>}.

%% Guard new recurring activations and policy changes. Loading a saved
%% policy, pausing, reconciling and stopping a trial must remain possible.
activation(?S,#{enabled:=true,reference_price:=Ref,max_spread_bps:=Limit}=C) ->
    require(maps:is_key(depth_policy,C),depth_policy_off),
    case Ref of
        book_mid -> require(Limit=<500,wide_midpoint_allowed);
        independent -> require(Limit=<500,public_spread_limit);
        _ -> damage_mm_depth:check_time(C)
    end;
activation(_,_) -> ok.

%% Persisted terms are decoded with [safe]. Load the atom vocabulary on cold boot.
load_modules() ->
    lists:foreach(fun(M)->{module,M}=code:ensure_loaded(M) end,
        [damage_mm_cycle,damage_mm_funding,damage_mm_plan,damage_mm_config,
         damage_mm_reference,damage_mm_inventory,damage_mm_monitor,
         damage_mm_performance,damage_mm_depth,damage_mm_coinstore]),ok.

validate(#{native_policy:=#{reference:=R,inventory:=I,risk:=Limits}=P,
           strategy:=market_making,reference_price:=independent,
           depth_policy:=#{target_usdt:=Target}}=C) when map_size(P)=:=3 ->
    #{price_floor:=Floor,price_ceiling:=Ceil,daily_buy_usdt:=Buy,daily_sell_base:=Sell}=Limits,
    true=map_size(Limits)=:=4,
    true=dec(Floor)>0 andalso dec(Ceil)>dec(Floor) andalso dec(Ceil)*4=<dec(Floor)*5,
    true=dec(Buy)>0 andalso dec(Sell)>0 andalso dec(Target)>0,
    true=maps:get(max_reference_move_bps,C)=<500 andalso maps:get(reprice_bps,C)=<100,
    true=maps:get(max_spread_bps,C)<20000,
    true=dec(maps:get(reserve_usdt,C))>0,
    ok=damage_mm_reference:validate(R),
    true=maps:get(max_age_ms,R,60000)>maps:get(refresh_ms,C)+1000,
    ok=damage_mm_inventory:validate(I);
validate(C) ->
    off=maps:get(native_policy,C,off),
    true=maps:get(reference_price,C)=/=independent,ok.

%% Native mode is exclusive. The caller already bound each active row to its
%% journal by both identifiers. Never adopt another writer's prefix lookalike.
account(#{native_policy:=_},Active,J) ->
    Known=maps:get(orders,J),
    require(lists:all(fun(O)->
        damage_mm_plan:owns(O,?S) andalso maps:is_key(maps:get(client_id,O),Known)
    end,Active),external_account_order);
account(_,_,_) -> ok.

reference(#{native_policy:=#{reference:=Sources,risk:=Limits}}=C,M,Bid,Ask) ->
    require(maps:get(symbol,M)=:=?S,wrong_symbol),
    require(Bid>0 andalso Bid<Ask,invalid_external_book),
    Spread=ceil_div((Ask-Bid)*20000,Bid+Ask),
    require(Spread=<maps:get(max_spread_bps,C),public_spread_limit),
    #{price:=P}=Feed=damage_mm_reference:read(Sources),
    require(in_range(P,Limits),reference_outside_price_bounds),
    require(P>=Bid andalso P=<Ask,reference_outside_external_book),
    require(maps:get(expires_at_ms,Feed)>erlang:system_time(millisecond)+maps:get(refresh_ms,C),
            reference_expiring),
    {P,Feed#{external_spread_bps_ceiling=>Spread}}.

public_reference(#{price:=P}=R)->R#{price=>fmt(P)}.

in_range(P,#{price_floor:=Floor,price_ceiling:=Ceil}) ->
    P>=dec(Floor) andalso P=<dec(Ceil).

%% Enforce the same ±2% band on EVERY level, after tick rounding, including
%% resting orders. A small amount at a valid price cannot mask a distant leg.
prices(#{native_policy:=#{risk:=Limits}},Ref,Qs) ->
    require(lists:all(fun(#{price:=P,side:=Side})->
        in_range(P,Limits) andalso abs(P-Ref)*10000=<200*Ref andalso
        ((Side=:= <<"BUY">> andalso P<Ref) orelse (Side=:= <<"SELL">> andalso P>Ref))
    end,Qs),quote_outside_risk_limits);
prices(_,_,_) -> ok.

%% Turnover is charged before submission including refusals and uncertain
%% outcomes. UTC day rollover is controlled by damage_mm_cycle:roll_day/1.
debit(Orders,Fee) ->
    {lists:sum([cost(P,Q,Fee)||#{side:= <<"BUY">>,price:=P,quantity:=Q}<-Orders]),
     lists:sum([Q+mul(Q,Fee)||#{side:= <<"SELL">>,quantity:=Q}<-Orders])}.

remaining(#{native_policy:=#{risk:=R}},J) ->
    lists:foreach(fun(K)->
        Value=maps:get(K,J,0),
        require(is_integer(Value) andalso Value>=0,invalid_native_debit)
    end,[native_buy_debit,native_sell_debit]),
    {dec(maps:get(daily_buy_usdt,R))-maps:get(native_buy_debit,J,0),
     dec(maps:get(daily_sell_base,R))-maps:get(native_sell_debit,J,0)}.

limits(#{native_policy:=_}=C,J) ->
    {B,S}=remaining(C,J),
    #{native_limits=>#{buy_left_usdt=>fmt(max(0,B)),sell_left_base=>fmt(max(0,S))}};
limits(_,_) -> #{}.

check_charge(#{native_policy:=_}=C,J,Orders,Fee) ->
    {B,S}=debit(Orders,Fee),{MaxB,MaxS}=remaining(C,J),
    require(B=<MaxB,daily_buy_limit),require(S=<MaxS,daily_sell_limit);
check_charge(_,_,_,_)->ok.

record(#{native_policy:=_}=C,J,Q,#{rules:=R}) ->
    Fee=maps:get(fee,R)+maps:get(fee_buffer_bps,C)*scale() div 10000,
    ok=check_charge(C,J,[Q],Fee),
    {B,S}=debit([Q],Fee),
    J#{native_buy_debit=>maps:get(native_buy_debit,J,0)+B,
       native_sell_debit=>maps:get(native_sell_debit,J,0)+S};
record(_,J,_,_) -> J.

require(true,_)->ok;
require(false,Reason)->error(Reason).
