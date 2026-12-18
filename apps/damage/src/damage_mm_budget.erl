%% Apache-2.0. DAMAGEUSDT cumulative submission guard, in scaled USDT.
%% This counts attempts, including canceled orders. It is not a P&L measure.
-module(damage_mm_budget).
-export([report/1,charge/2,check/3,record/3,carry/1]).
-import(damage_mm_math,[dec/1,fmt/1,cost/3,mul/2]).

%% A binary journal key and two integers decode with binary_to_term([safe])
%% on cold startup, even when the reader hasn't loaded this module.
-define(KEY, <<"damage_gross_v1">>).
-define(LIMIT, 200).

report(J) ->
    {Legacy,Used}=counters(J), Limit=dec(?LIMIT),
    #{limit_usdt=>fmt(Limit),used_usdt=>fmt(Used),remaining_usdt=>fmt(max(0,Limit-Used)),
      legacy_principal_usdt=>fmt(Legacy),legacy_fee_reserve_usdt=>fmt(reserve(Legacy))}.

%% The old journal retained only the most recent UTC day's principal.
%% Apply the observed trial's 0.4% buffered rate once as a migration estimate.
%% Older cleared days and exact historical fees cannot be reconstructed.
reserve(Principal) -> mul(Principal,dec(<<"0.004">>)).

counters(#{submitted:=Submitted}=J) when is_integer(Submitted),Submitted>=0 ->
    case maps:find(?KEY,J) of
        error -> {Submitted,Submitted+reserve(Submitted)};
        {ok,{Legacy,Used}} when is_integer(Legacy),Legacy>=0,is_integer(Used),Used>=Submitted ->
            case Used>=Legacy+reserve(Legacy) of
                true -> {Legacy,Used};
                false -> error(invalid_gross_budget)
            end;
        _ -> error(invalid_gross_budget)
    end;
counters(_) -> error(invalid_gross_budget).

%% Preserve the seed before rollover clears the old daily counter.
carry(J) -> J#{?KEY=>counters(J)}.

%% Match damage_mm_pair's conservative valuation. A SELL may be charged
%% in base or quote, so take the larger debit after per-order rounding.
charge(Qs,Fee) when is_list(Qs),is_integer(Fee),Fee>=0 ->
    lists:sum([value(Q,Fee)||Q<-Qs]).

value(#{price:=P,quantity:=Q,side:=Side}=Order,Fee)
  when is_integer(P),P>0,is_integer(Q),Q>0 ->
    case {maps:get(symbol,Order,<<"DAMAGEUSDT">>),Side} of
        {<<"DAMAGEUSDT">>,<<"BUY">>} -> cost(P,Q,Fee);
        {<<"DAMAGEUSDT">>,<<"SELL">>} -> max(cost(P,Q,Fee),mul(P,Q+mul(Q,Fee)));
        _ -> error(invalid_budget_order)
    end;
value(_,_) -> error(invalid_budget_order).

check(J,Qs,Fee) -> _=next(J,Qs,Fee),ok.
record(J,Q,Fee) -> J#{?KEY=>next(J,[Q],Fee)}.
next(J,Qs,Fee) ->
    {Legacy,Used}=counters(J),
    New=Used+charge(Qs,Fee),
    case New=<dec(?LIMIT) of
        true -> {Legacy,New};
        false -> error(budget_exhausted)
    end.
