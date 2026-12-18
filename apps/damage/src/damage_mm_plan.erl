%% Apache-2.0. Pure, bounded, integer-only funded quote planner.
-module(damage_mm_plan).
-export([quotes/5, native_ladder/6, external/3, fresh/2, reference/3, reference_info/3, owns/2, prefix/1, new_id/1,
         terminal/1, open/1, compatible/3, affordable/4]).
-import(damage_mm_math, [dec/1, scale/0, down/2, up/2, ceil_div/2, mul/2, cost/3]).

prefix(S) ->
    Hash = damage_mm_math:hex(crypto:hash(sha256, S)),
    <<"dmm2-", (binary:part(Hash, 0, 6))/binary, "-">>.
new_id(S) -> <<(prefix(S))/binary, (damage_mm_math:hex(crypto:strong_rand_bytes(10)))/binary>>.
owns(O, S) ->
    Id = maps:get(client_id, O, <<>>), P = prefix(S), N = byte_size(P),
    maps:get(symbol, O, undefined) =:= S andalso byte_size(Id) =:= N+20 andalso
    binary:part(Id, 0, min(N, byte_size(Id))) =:= P andalso
    re:run(binary:part(Id, N, 20), <<"^[0-9a-f]{20}$">>, [{capture, none}]) =:= match.
terminal(O) -> lists:member(maps:get(status, O, undefined),
    [<<"CANCELED">>, <<"FILLED">>, <<"REJECTED">>, <<"EXPIRED">>]).
open(O) -> lists:member(maps:get(status, O, undefined),
    [<<"SUBMITTED">>, <<"PARTIAL_FILLED">>, <<"SUBMITTING">>]).
fresh(M, C) ->
    Age = erlang:monotonic_time(millisecond)-maps:get(fetched_mono, M),
    case Age >= 0 andalso Age =< maps:get(max_feed_age_ms, C) of
        true -> ok; false -> error(stale_market)
    end.

reference(M, Orders, C) ->
    {Ref,_}=reference_info(M,Orders,C), Ref.

reference_info(M, Orders, C) ->
    fresh(M, C),
    ok=damage_mm_depth:check_time(C),
    case maps:get(reference_price, C) of
        Mode when Mode=:=book_mid; Mode=:=independent ->
            %% Do not steer the reference with our own resting liquidity.
            Bids = external(maps:get(bids, M), <<"BUY">>, Orders),
            Asks = external(maps:get(asks, M), <<"SELL">>, Orders),
            case {Bids, Asks} of
                {[], _} -> error(no_external_bid);
                {_, []} -> error(no_external_ask);
                _ ->
                    Bid = lists:max(Bids), Ask = lists:min(Asks),
                    true = Ask > Bid andalso Bid > 0,
                    Mid = (Bid+Ask) div 2,
                    case Mode of
                        independent -> damage_mm_risk:reference(C,M,Bid,Ask);
                        book_mid ->
                            case (Ask-Bid)*10000 =< maps:get(max_spread_bps, C)*Mid of
                                true -> {Mid,undefined};
                                false -> error(spread_requires_explicit_reference)
                            end
                    end
            end;
        R -> {dec(R),undefined}
    end.
external(Levels, Side, Orders) ->
    [P || {P,Q} <- Levels,
          Q > lists:sum([maps:get(remaining,O) || O <- Orders, open(O),
               maps:get(side,O) =:= Side, maps:get(price,O) =:= P])].

quotes(Symbol, M, Snapshot, Orders, #{strategy:=replenish_usdt}=C) ->
    damage_mm_funding:quotes(Symbol,M,Snapshot,Orders,C);
quotes(Symbol, M, Snapshot, Orders, C) ->
    case maps:get(depth_policy,C,off) of
        off -> ok;
        _ -> <<"DAMAGEUSDT">>=Symbol
    end,
    {Ref,Feed}=reference_info(M,Orders,C),
    case maps:is_key(native_policy,C) of
        true ->
            Plan=native_ladder(Symbol,M,Snapshot,Orders,C,Ref),
            Plan#{reference_data=>damage_mm_risk:public_reference(Feed)};
        false -> ladder_plan(Symbol,M,Snapshot,Orders,C,Ref)
    end.

%% Pure construction shared by the live planner and the read-only search.
%% Only quotes/5 obtains a feed and builds a submittable native plan.
native_ladder(<<"DAMAGEUSDT">>=Symbol,M,Snapshot,Orders,C,Ref) ->
    {Sized,Info}=damage_mm_inventory:size(C,M,Snapshot,Orders,Ref),
    Plan=ladder_plan(Symbol,M,Snapshot,Orders,Sized,Ref),
    ok=damage_mm_risk:prices(C,Ref,maps:get(quotes,Plan)),
    Plan#{inventory_sizing=>Info,market_rules=>maps:get(rules,M)}.

ladder_plan(Symbol,M,Snapshot,Orders,C,Ref) ->
    R=maps:get(rules,M),
    Fee=maps:get(fee,R)+maps:get(fee_buffer_bps,C)*scale() div 10000,
    Half=max(maps:get(half_spread_bps,C),ceil_div(Fee*10000,scale())+1),
    Bal=maps:get(balances,Snapshot),
    BB=maps:get(maps:get(base,R),Bal,#{available=>0,frozen=>0}),
    QB=maps:get(maps:get(quote,R),Bal,#{available=>0,frozen=>0}),
    FreeBase=max(0,maps:get(available,BB)-dec(maps:get(reserve_base,C))),
    FreeQuote=max(0,maps:get(available,QB)-dec(maps:get(reserve_usdt,C))),
    BaseTotal=maps:get(available,BB)+maps:get(frozen,BB),
    OpenBuyQty=lists:sum([maps:get(remaining,O) || O<-Orders,open(O),
        maps:get(side,O)=:= <<"BUY">>,
        not lists:member(maps:get(client_id,O),maps:get(virtual_own_ids,Snapshot,[]))]),
    BuyQtyCap=max(0,dec(maps:get(max_base_inventory,C))-BaseTotal-OpenBuyQty),
    BuyBudget=min(FreeQuote,dec(maps:get(buy_budget_usdt,C))),
    %% Sell cap is principal quantity; free base must also cover a conservative
    %% base-denominated fee. Do not require any USDT to place a funded SELL.
    SellQtyCap=min(FreeBase,dec(maps:get(sell_budget_base,C))),
    N=maps:get(levels,C),
    {Buys,BuySkipped}=ladder(<<"BUY">>,N,Ref,Half,M,R,C,Fee,BuyBudget,BuyQtyCap,[],[]),
    {Sells,SellSkipped}=ladder(<<"SELL">>,N,Ref,Half,M,R,C,Fee,FreeBase,SellQtyCap,[],[]),
    Qs=[Q#{symbol=>Symbol} || Q<-Buys++Sells],
    Funding=#{
        buy=>#{available_usdt=>damage_mm_math:fmt(maps:get(available,QB)),
               reserve_usdt=>damage_mm_math:fmt(dec(maps:get(reserve_usdt,C))),
               budget_usdt=>damage_mm_math:fmt(BuyBudget),
               inventory_capacity=>damage_mm_math:fmt(BuyQtyCap),
               planned_debit_usdt=>damage_mm_math:fmt(side_spend(Buys,Fee)),
               quote_count=>length(Buys)},
        sell=>#{available_base=>damage_mm_math:fmt(maps:get(available,BB)),
                reserve_base=>damage_mm_math:fmt(dec(maps:get(reserve_base,C))),
                budget_base=>damage_mm_math:fmt(SellQtyCap),
                planned_debit_base=>damage_mm_math:fmt(side_spend(Sells,Fee)),
                quote_count=>length(Sells)},
        rules=>#{min_quantity=>damage_mm_math:fmt(min_quantity(R)),
                 min_price=>damage_mm_math:fmt(maps:get(min_price,R)),
                 min_limit_notional_usdt=>damage_mm_math:fmt(maps:get(min_notional,R,0)),
                 limit_notional_reported=>maps:get(limit_notional_reported,R,false),
                 policy_min_notional_usdt=>damage_mm_math:fmt(dec(maps:get(min_notional_usdt,C))),
                 tick=>damage_mm_math:fmt(maps:get(tick,R)),
                 lot=>damage_mm_math:fmt(maps:get(lot,R)),
                 fee_with_buffer=>damage_mm_math:fmt(Fee)}},
    #{reference=>Ref,quotes=>Qs,fee=>Fee,funding=>Funding,
      skipped=>BuySkipped++SellSkipped}.

%% Fill as many valid levels as the free balance permits, not all-or-nothing.
%% A small wallet may produce one level or only one side. Exchange minima and
%% explicit operator limits are never lowered to force a trade.
ladder(_,0,_,_,_,_,_,_,_,_,Acc,Skipped) ->
    {lists:reverse(Acc),lists:reverse(Skipped)};
ladder(Side,Left,Ref,Half,M,R,C,Fee,Budget,QtyCap,Acc,Skipped) ->
    Level=maps:get(levels,C)-Left,
    Offset=Half+Level*maps:get(level_step_bps,C),
    Tick=maps:get(tick,R), Lot=maps:get(lot,R),
    Price=case Side of
        <<"BUY">> -> down(max(0,min(Ref*(10000-Offset) div 10000,maps:get(ask,M)-Tick)),Tick);
        <<"SELL">> -> up(max(ceil_div(Ref*(10000+Offset),10000),maps:get(bid,M)+Tick),Tick)
    end,
    Limit=dec(maps:get(max_order_usdt,C)),
    Key=case Side of <<"BUY">>->buy_order_cap; <<"SELL">>->sell_order_cap end,
    MaxN=min(Limit,maps:get(Key,C,Limit)),
    Qty=funded_quantity(Side,Price,Lot,Budget,QtyCap,MaxN,Fee),
    Reason=skip_reason(Price,Qty,Side,Budget,QtyCap,R,C,Acc),
    {NextB,NextQ,NextA,NextSkipped}=case Reason of
        none ->
            Spend=spend(Side,Price,Qty,Fee),
            {Budget-Spend,QtyCap-Qty,[#{side=>Side,price=>Price,quantity=>Qty}|Acc],Skipped};
        Why ->
            {Budget,QtyCap,Acc,[#{side=>Side,level=>Level+1,reason=>Why}|Skipped]}
    end,
    ladder(Side,Left-1,Ref,Half,M,R,C,Fee,NextB,NextQ,NextA,NextSkipped).

min_quantity(R) -> up(max(maps:get(lot,R),maps:get(min_qty,R)),maps:get(lot,R)).
minimum_notional(R,C) -> max(maps:get(min_notional,R,0),dec(maps:get(min_notional_usdt,C))).
spend(<<"BUY">>,P,Q,Fee) -> cost(P,Q,Fee);
spend(<<"SELL">>,_P,Q,Fee) -> Q+mul(Q,Fee).
side_spend(Qs,Fee) ->
    lists:sum([spend(maps:get(side,Q),maps:get(price,Q),maps:get(quantity,Q),Fee)||Q<-Qs]).

%% Algebra alone can overshoot by one atto-unit because debit calculation
%% rounds notional and fee UP separately. Search integer lots using the very
%% same debit function as the final funding guard; this also handles tiny lots.
funded_quantity(_,0,_,_,_,_,_) -> 0;
funded_quantity(Side,P,Lot,Budget,QtyCap,MaxN,Fee) ->
    Upper=min(QtyCap,MaxN*scale() div P),
    lot_search(Side,P,Lot,Budget,Fee,0,Upper div Lot).
lot_search(_,_,Lot,_,_,Lo,Lo) -> Lo*Lot;
lot_search(Side,P,Lot,Budget,Fee,Lo,Hi) ->
    Mid=(Lo+Hi+1) div 2,
    case spend(Side,P,Mid*Lot,Fee)=<Budget of
        true -> lot_search(Side,P,Lot,Budget,Fee,Mid,Hi);
        false -> lot_search(Side,P,Lot,Budget,Fee,Lo,Mid-1)
    end.

skip_reason(P,Q,Side,Budget,QtyCap,R,C,Acc) ->
    MinQty=min_quantity(R), MinN=minimum_notional(R,C), MinP=maps:get(min_price,R), S=scale(),
    if
        P=<0 -> invalid_quote_price;
        P<MinP -> below_minimum_price;
        QtyCap=<0, Side=:= <<"BUY">> -> inventory_capacity_exhausted;
        QtyCap=<0 -> no_base_budget;
        Budget=<0 -> no_spendable_balance;
        Q<MinQty -> below_minimum_quantity;
        P*Q<MinN*S -> below_minimum_notional;
        true ->
            case lists:any(fun(X)->maps:get(price,X)=:=P end,Acc) of
                true -> duplicate_rounded_level;
                false -> none
            end
    end.

%% A partially filled quote may remain; never silently replenish its original size.
compatible(Current, Planned, Bps) when length(Current)=:=length(Planned) ->
    Sorted = fun(L)->lists:sort(fun(A,B)->
        {maps:get(side,A),maps:get(price,A)} < {maps:get(side,B),maps:get(price,B)} end,L) end,
    lists:all(fun({O,Q})->
        maps:get(side,O)=:=maps:get(side,Q) andalso
        abs(maps:get(price,O)-maps:get(price,Q))*10000 =< maps:get(price,Q)*Bps andalso
        maps:get(remaining,O)=<maps:get(quantity,Q) andalso maps:get(remaining,O)>0
    end,lists:zip(Sorted(Current),Sorted(Planned)));
compatible(_,_,_) -> false.

%% Recheck CURRENT free balance and every opposite account order before each POST.
affordable(O, M, Snapshot, {Orders,C}) ->
    fresh(M,C), R=maps:get(rules,M), P=maps:get(price,O), Q=maps:get(quantity,O),
    Fee=maps:get(fee,R)+maps:get(fee_buffer_bps,C)*scale() div 10000,
    true=P>0 andalso Q>0 andalso P rem maps:get(tick,R)=:=0 andalso Q rem maps:get(lot,R)=:=0,
    true=P>=maps:get(min_price,R) andalso Q>=maps:get(min_qty,R),
    %% Minimum tests use the exact product, not the debit rounded upward.
    true=P*Q>=minimum_notional(R,C)*scale() andalso
         P*Q=<dec(maps:get(max_order_usdt,C))*scale(),
    Bs=maps:get(balances,Snapshot), Side=maps:get(side,O),
    Base=maps:get(maps:get(base,R),Bs,#{available=>0,frozen=>0}),
    Quote=maps:get(maps:get(quote,R),Bs,#{available=>0,frozen=>0}),
    case Side of
        <<"BUY">> ->
            true=P<maps:get(ask,M),
            true=lists:all(fun(X)->maps:get(side,X)=/= <<"SELL">> orelse
                                     P<maps:get(price,X) end,Orders),
            true=cost(P,Q,Fee)+dec(maps:get(reserve_usdt,C))=<maps:get(available,Quote),
            Reserved=lists:sum([maps:get(remaining,X)||X<-Orders,maps:get(side,X)=:= <<"BUY">>]),
            true=Q+Reserved+maps:get(available,Base)+maps:get(frozen,Base)
                  =<dec(maps:get(max_base_inventory,C));
        <<"SELL">> ->
            true=P>maps:get(bid,M),
            true=lists:all(fun(X)->maps:get(side,X)=/= <<"BUY">> orelse
                                     P>maps:get(price,X) end,Orders),
            true=Q+mul(Q,Fee)+dec(maps:get(reserve_base,C))=<maps:get(available,Base)
    end,
    ok.
