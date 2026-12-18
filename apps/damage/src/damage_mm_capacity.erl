%% Apache-2.0. Necessary capital and policy limits for a new two-sided ladder.
%% No quote, midpoint, feed, journal, or exchange calls.
%% Per-order rounding, inventory skew, and execution checks may
%% tighten these bounds further. This report never authorizes an order.
-module(damage_mm_capacity).
-export([report/4,report/5]).
-import(damage_mm_math,[dec/1,fmt/1,scale/0,mul/2]).

%% The original standalone calculator has no evidence of today's usage.
report(C,M,Snap,Target) -> capacity(C,M,Snap,Target,#{}).

%% J has already been rolled forward to today's UTC date by the caller.
%% Cancellations and zero fills never refund the recorded submission charge.
report(C,M,Snap,Target,#{submitted:=Submitted}=J) when is_integer(Submitted),Submitted>=0 ->
    Left=max(0,dec(maps:get(max_daily_submitted_usdt,C))-Submitted),
    Usage=#{daily_submitted_usdt=>fmt(Submitted),daily_remaining_usdt=>fmt(Left),
            gross_budget=>damage_mm_budget:report(J)},
    case damage_mm_risk:limits(C,J) of
        #{native_limits:=L} ->
            Native=L#{buy_debit_usdt=>fmt(maps:get(native_buy_debit,J,0)),
                      sell_debit_base=>fmt(maps:get(native_sell_debit,J,0))},
            capacity(C,M,Snap,Target,Usage#{native_limits=>Native});
        _ -> capacity(C,M,Snap,Target,Usage)
    end;
report(_,_,_,_,_) -> error(invalid_capacity_journal).

%% TargetUsdt is decimal principal on EACH side. Fee and balances are scaled.
capacity(C,#{rules:=#{base:= <<"DAMAGE">>,quote:= <<"USDT">>,fee:=Fee0}},
         #{balances:=#{<<"USDT">>:=#{available:=Cash}}},TargetUsdt,Usage)
  when is_integer(Fee0),Fee0>=0,is_integer(Cash),Cash>=0 ->
    T=dec(TargetUsdt),
    case T>0 of true -> ok; false -> error(invalid_capacity_target) end,
    Fee=Fee0+maps:get(fee_buffer_bps,C)*scale() div 10000,
    Reserve=dec(maps:get(reserve_usdt,C)),
    BuyDebit=T+mul(T,Fee),
    Minimum=BuyDebit+Reserve,
    Wallet=principal(max(0,Cash-Reserve),Fee),
    Budget=dec(maps:get(buy_budget_usdt,C)),
    Levels=maps:get(levels,C)*dec(maps:get(max_order_usdt,C)),
    DailyCap=maps:get(max_daily_submitted_usdt,C),
    Daily=dec(maps:get(daily_remaining_usdt,Usage,DailyCap)),
    %% Buy limits include fees. The combined daily submission cap counts
    %% principal on both sides. Only the symmetric bound divides it by two.
    Checks=[{available_usdt,Cash<Minimum},{buy_budget_usdt,Budget<BuyDebit},
            {levels_times_max_order,Levels<T},{max_daily_submitted_usdt,Daily<2*T}],
    Bid=lists:min([Wallet,principal(Budget,Fee),Levels,Daily]),
    Limits=#{buy_debit=>Budget,levels_times_max_order=>Levels,daily_submission=>dec(DailyCap)},
    {BidUpper,Symmetric,AllLimits,AllChecks}=case maps:get(native_policy,C,off) of
        off -> {Bid,min(Bid,Daily div 2),Limits,Checks};
        #{risk:=#{daily_buy_usdt:=B},inventory:=#{sell_budget_usdt:=S}} ->
            Native=maps:get(native_limits,Usage,#{}),
            Buy=dec(maps:get(buy_left_usdt,Native,B)),Sell=dec(S),
            %% A positive remaining debit still requires a price and lot check.
            SellEmpty=case Native of
                #{sell_left_base:=Base} -> principal(dec(Base),Fee)=:=0;
                _ -> false
            end,
            Cap=min(Bid,principal(Buy,Fee)),
            Sym=case SellEmpty of true->0; false->lists:min([Cap,Sell,Daily div 2]) end,
            {Cap,Sym,Limits#{native_daily_buy_debit=>dec(B),native_sell_principal=>Sell},
             Checks++[{daily_buy_usdt,Buy<BuyDebit},{sell_budget_usdt,Sell<T},
                      {daily_sell_base,SellEmpty}]}
    end,
    %% Floor the possible principal under the buffered, cumulative ceiling.
    %% For two equal sides, each has at most half the remaining gross.
    {MaxBid,MaxPaired,GrossChecks}=case Usage of
        #{gross_budget:=#{remaining_usdt:=Balance}} ->
            Rem=dec(Balance),
            {min(BidUpper,principal(Rem,Fee)),min(Symmetric,principal(Rem div 2,Fee)),
              [{gross_budget,Rem<2*BuyDebit}]};
        _ -> {BidUpper,Symmetric,[]}
    end,
    Blockers=[Name||{Name,true}<-AllChecks++GrossChecks],
    Assumptions=[before_per_order_rounding]++[unused_daily_caps||map_size(Usage)=:=0]++
                [no_price_or_base_check],
    Usage#{status=>case Blockers of []->requires_price_checks; _->blocked end,
      blockers=>Blockers,target_per_side_usdt=>fmt(T),
      available_usdt=>fmt(Cash),reserve_usdt=>fmt(Reserve),fee_with_buffer=>fmt(Fee),
      minimum_available_usdt=>fmt(Minimum),shortfall_usdt=>fmt(max(0,Minimum-Cash)),
      bid_wallet_upper_usdt=>fmt(Wallet),bid_upper_usdt=>fmt(MaxBid),
      two_sided_upper_per_side_usdt=>fmt(MaxPaired),
      minimum_gross_usdt=>fmt(2*BuyDebit),
      minimum_two_sided_submission_usdt=>fmt(2*T),
      limits_usdt=>maps:map(fun(_,Amount)->fmt(Amount) end,AllLimits),
      assumptions=>Assumptions};
capacity(_,_,_,_,_) -> error(invalid_capacity_snapshot).

principal(Debit,Fee) -> Debit*scale() div (scale()+Fee).
