%% Apache-2.0. Pure sizing for the optional two-sided DAMAGE/USDT policy.
%% Reference, prices, quantities and the two internal order caps use 10^18 units.
-module(damage_mm_inventory).
-export([validate/1, size/5]).
-import(damage_mm_math,[scale/0,dec/1,fmt/1,mul/2]).
-define(BPS,10000).

validate(#{target_base_bps:=Target,max_skew_bps:=Skew,sell_budget_usdt:=Limit}=P)
  when map_size(P)=:=3, is_integer(Target), Target>0, Target<?BPS,
       is_integer(Skew), Skew>=0, Skew=<9000 ->
    case try dec(Limit)>0 catch _:_ -> false end of
        true -> ok;
        false -> error(invalid_inventory_policy)
    end;
validate(_) -> error(invalid_inventory_policy).

%% Plan a complete ladder once. Rechecking an individual submission against a
%% partly placed ladder is the job of the worker's existing funding guards.
size(#{native_policy:=#{inventory:=P},levels:=N}=C,
     #{rules:=#{base:= <<"DAMAGE">>,quote:= <<"USDT">>,fee:=MakerFee}},
     #{balances:=Balances}=Snapshot,Orders,Ref)
  when is_integer(Ref), Ref>0, is_integer(N), N>0, N=<8,
       is_integer(MakerFee), MakerFee>=0, is_list(Orders) ->
    ok=validate(P),
    #{target_base_bps:=Target,max_skew_bps:=MaxCut,sell_budget_usdt:=AskLimit}=P,
    {FreeBase,Base}=funds(Balances,<<"DAMAGE">>,maps:get(reserve_base,C)),
    {FreeQuote,Quote}=funds(Balances,<<"USDT">>,maps:get(reserve_usdt,C)),
    S=scale(),
    %% Count frozen assets in economic exposure but never spend them. Keeping
    %% both products at scale^2 avoids rounding a small balance to zero.
    BaseValue=Base*Ref,
    Total=BaseValue+Quote*S,
    require_funded(FreeBase>0 andalso FreeQuote>0),
    Imbalance=BaseValue*?BPS-Target*Total,
    %% Proportional to distance from target, normalized by distance from the
    %% target to the endpoint. Leave the opposite side at its existing limit.
    BuyCut=max(0,Imbalance)*MaxCut div ((?BPS-Target)*Total),
    SellCut=max(0,-Imbalance)*MaxCut div (Target*Total),
    Virtual=maps:get(virtual_own_ids,Snapshot,[]),
    OpenBuy=lists:sum([maps:get(remaining,O) || O<-Orders,
        damage_mm_plan:open(O), maps:get(side,O)=:= <<"BUY">>,
        not lists:member(maps:get(client_id,O),Virtual)]),
    Room=max(0,dec(maps:get(max_base_inventory,C))-Base-OpenBuy),
    Fee=MakerFee+maps:get(fee_buffer_bps,C)*S div ?BPS,
    PerOrder=dec(maps:get(max_order_usdt,C)),
    %% A buy budget includes fees. For principal p <= floor(b*S/(S+fee)),
    %% p+ceil(p*fee/S) cannot exceed b, even at the smallest representable unit.
    QuoteLimit=min(FreeQuote,dec(maps:get(buy_budget_usdt,C))),
    BidLimit=min(QuoteLimit*S div (N*(S+Fee)),Room*Ref div (N*S)),
    Bid=reduce(min(PerOrder,BidLimit),BuyCut),
    BuyBudget=N*(Bid+mul(Bid,Fee)),
    %% A sell budget caps principal in both units. Fees consume free base.
    BaseLimit=min(FreeBase*S div (S+Fee),dec(maps:get(sell_budget_base,C))),
    AskMax=min(dec(AskLimit),BaseLimit*Ref div S) div N,
    Ask=reduce(min(PerOrder,AskMax),SellCut),
    SellBudget=min(BaseLimit,Ask*N*S div Ref),
    require_funded(Bid>0 andalso Ask>0 andalso SellBudget>0),
    Sized=C#{buy_budget_usdt=>fmt(BuyBudget),sell_budget_base=>fmt(SellBudget),
             buy_order_cap=>Bid,sell_order_cap=>Ask},
    Info=#{base_value_bps=>BaseValue*?BPS div Total,target_base_bps=>Target,
           buy_cut_bps=>BuyCut,sell_cut_bps=>SellCut,
           buy_budget_usdt=>fmt(BuyBudget),sell_budget_base=>fmt(SellBudget),
           buy_order_cap_usdt=>fmt(Bid),sell_order_cap_usdt=>fmt(Ask)},
    {Sized,Info};
size(_,_,_,_,_) -> error(invalid_inventory_snapshot).

funds(Balances,Asset,Reserve) ->
    case maps:get(Asset,Balances,undefined) of
        #{available:=A,frozen:=F} when is_integer(A),A>=0,is_integer(F),F>=0 ->
            {max(0,A-dec(Reserve)),A+F};
        _ -> error(invalid_inventory_snapshot)
    end.
reduce(Cap,Cut) -> Cap*(?BPS-Cut) div ?BPS.
require_funded(true) -> ok;
require_funded(false) -> error(inventory_two_sided_unfunded).
