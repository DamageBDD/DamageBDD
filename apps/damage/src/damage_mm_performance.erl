%% Apache-2.0. Accounting only. No I/O, pricing decisions or trading authority.
-module(damage_mm_performance).
-export([observe/3,fill/3,fill/4,summary/1,settled/2]).
-import(damage_mm_math,[dec/1,fmt/1]).
-define(BASE,<<"DAMAGE">>).
-define(QUOTE,<<"USDT">>).
-define(PAIR,<<"DAMAGEUSDT">>).
-define(MAX_MARKS,256).

%% Capture total positions. Moving funds to or from frozen is not a fill.
%% A delta includes unrelated account activity and is never reported as P&L.
observe(#{native_policy:=Policy},#{uid:=Uid,balances:=Balances},#{uid:=Uid}=J)
  when is_map(Policy),is_binary(Uid) ->
    P=maps:get(performance,J,#{}),
    Totals=balances(Balances),
    Baseline=case maps:get(baseline,P,unavailable) of
        unavailable -> Totals;
        B -> B
    end,
    J#{performance=>P#{active=>true,baseline=>Baseline,latest=>Totals}};
observe(#{native_policy:=Policy},_,_) when is_map(Policy) ->
    error(exchange_account_identity_changed);
observe(_,_,#{performance:=#{active:=true}=P}=J) ->
    J#{performance=>P#{active=>false}};
observe(_,_,J) -> J.

balances(#{?BASE:=#{available:=A,frozen:=B},?QUOTE:=#{available:=C,frozen:=D}})
  when is_integer(A),A>=0,is_integer(B),B>=0,is_integer(C),C>=0,is_integer(D),D>=0 ->
    #{?BASE=>A+B,?QUOTE=>C+D};
balances(_) -> unavailable.

%% The caller has already bound this row to a native journal intent and
%% verified account identity. Apply in the same disk write as the new order
%% state, before removal on terminal status. Never infer fills from leavesQty.
fill(#{native_policy:=Policy},Old,Row,J) when is_map(Policy) -> fill(Old,Row,J);
fill(_,_,_,J) -> J.

fill(#{client_id:=Id}=Old,
     #{client_id:=Id,symbol:=?PAIR,side:=Side,filled:=Q,quantity:=Size}=Row,
     #{performance:=#{active:=true}=P}=J)
  when is_integer(Q),Q>0,is_integer(Size),Size>=Q,
       (Side=:= <<"BUY">> orelse Side=:= <<"SELL">>) ->
    case damage_mm_plan:owns(Row,?PAIR) of
        true -> accumulate(Id,Old,Row,Q,side(Side),P,J);
        false -> J
    end;
fill(_,_,J) -> J.

side(<<"BUY">>) -> buy;
side(<<"SELL">>) -> sell.

%% Per-order high-water marks also handle active-list and order-info snapshots
%% arriving in the same poll, including a later cumAmt for a known cumQty.
%% Historical fills on an already partially filled adopted order are excluded.
accumulate(Id,Old,Row,Q,Side,P,J) ->
    Marks=maps:get(marks,P,#{}),
    Previous=maps:get(filled,Old,0),
    Start={Previous,Previous,amount(Old,Previous)},
    Mark=case maps:get(Id,Marks,undefined) of
        {_,{Seen,_,_}=Saved} when Seen>=Previous -> Saved;
        _ -> Start
    end,
    {Counted,Priced,LastAmount}=Mark,
    case Q<Counted of
        true -> J;
        false ->
            {Next,AddQty,AddAmount}=case amount(Row,Q) of
                NewAmount when is_integer(NewAmount),Q>Priced,LastAmount=:=unavailable ->
                    %% Missing opening amount. Start a reference for later
                    %% deltas without booking a guessed historical amount.
                    {{Q,Q,NewAmount},0,0};
                NewAmount when is_integer(NewAmount),Q>Priced,NewAmount>LastAmount ->
                    {{Q,Q,NewAmount},Q-Priced,NewAmount-LastAmount};
                _ -> {{Q,Priced,LastAmount},0,0}
            end,
            case Next=:=Mark of
                true -> J;
                false ->
                    {T,V,N}=maps:get(Side,P,{0,0,0}),
                    Totals={T+Q-Counted,V+AddQty,N+AddAmount},
                    Serial=maps:get(serial,P,0)+1,
                    Kept=trim(Marks#{Id=>{Serial,Next}},maps:get(orders,J,#{}),Id),
                    J#{performance=>P#{Side=>Totals,marks=>Kept,serial=>Serial}}
            end
    end.

amount(_,0) -> 0;
amount(#{cum_amount:=N},_) when is_integer(N),N>0 -> N;
amount(_,_) -> unavailable.

%% The journal bounds live orders at 64. Retain their marks and evict the
%% least recently advanced closed mark. Totals survive eviction. A recovered
%% order always starts from its existing cumulative quantity.
trim(Marks,_,_) when map_size(Marks)=< ?MAX_MARKS -> Marks;
trim(Marks,Orders,Current) ->
    {_,Evict}=lists:min([{N,Id}||{Id,{N,_}}<-maps:to_list(Marks),
                         Id=/=Current,not maps:is_key(Id,Orders)]),
    maps:remove(Evict,Marks).

summary(#{performance:=P}) ->
    B=maps:get(baseline,P,unavailable), L=maps:get(latest,P,unavailable),
    Delta=case is_map(B) andalso is_map(L) of
        true -> maps:map(fun(K,V)->signed(V-maps:get(K,B)) end,L);
        false -> unavailable
    end,
    #{performance=>#{active=>maps:get(active,P,false),
        baseline=>format_balances(B),latest=>format_balances(L),change=>Delta,
        buy=>volume(maps:get(buy,P,{0,0,0})),sell=>volume(maps:get(sell,P,{0,0,0})),
        fees=>unavailable,realized_pnl_usdt=>unavailable}};
summary(_) -> #{}.

format_balances(unavailable) -> unavailable;
format_balances(B) -> maps:map(fun(_,V)->fmt(V) end,B).
volume({T,V,N}) ->
    #{quantity_damage=>fmt(T),priced_damage=>fmt(V),known_usdt=>fmt(N),
      gross_usdt=>case T=:=V of true->fmt(N); false->unavailable end}.
signed(N) when N<0 -> <<"-",(fmt(-N))/binary>>;
signed(N) -> fmt(N).

%% Optional local calculation over an externally verified, complete, ordered
%% execution statement and known opening cost. This function cannot verify
%% the statement's provenance or completeness. Never writes to the journal.
%% Quantities, fees and amounts are exact decimal inputs, not scaled integers.
settled(#{uid:=U,quantity:=Q,cost_usdt:=Cost},Rows)
  when is_binary(U),byte_size(U)>0,is_list(Rows),Rows=/=[],length(Rows)=<100000 ->
    try
        Qty=dec(Q), Basis=dec(Cost), true=Qty>0 orelse Basis=:=0,
        Initial={0,#{},Qty,Basis,0,0,0},
        {_,Ids,Ending,Remaining,Profit,BaseFees,QuoteFees}=
            lists:foldl(fun(R,Acc)->execution(U,R,Acc) end,Initial,Rows),
        {ok,#{method=>moving_average,executions=>map_size(Ids),
              closing_damage=>fmt(Ending),closing_cost_usdt=>fmt(Remaining),
              realized_pnl_usdt=>signed(Profit),
              fees=>#{?BASE=>fmt(BaseFees),?QUOTE=>fmt(QuoteFees)}}}
    catch _:_ -> {error,invalid_execution_history} end;
settled(_,_) -> {error,invalid_execution_history}.

execution(U,#{uid:=U,symbol:=?PAIR,trade_id:=Id,ts_ms:=Ts,side:=Side,
              quantity:=Q,notional_usdt:=Notional,fee_currency:=Cur,fee:=Fee},
          {Last,Seen,Held,Cost,Profit,BaseFees,QuoteFees})
  when is_binary(Id),byte_size(Id)>0,byte_size(Id)=<128,is_integer(Ts),Ts>0,Ts>=Last ->
    false=maps:is_key(Id,Seen),
    Qty=dec(Q), N=dec(Notional), true=Qty>0 andalso N>0,
    {Base,Quote}=case Cur of ?BASE->{dec(Fee),0}; ?QUOTE->{0,dec(Fee)} end,
    {NewHeld,NewCost,NewProfit}=case Side of
        <<"BUY">> ->
            true=Base<Qty,
            {Held+Qty-Base,Cost+N+Quote,Profit};
        <<"SELL">> ->
            Sold=Qty+Base,true=Sold=<Held andalso Quote=<N,
            %% Floor proportional cost at 18 decimals and carry the remainder
            %% in inventory. Closing the entire position realizes that residue.
            Allocated=Sold*Cost div Held,
            {Held-Sold,Cost-Allocated,Profit+N-Quote-Allocated}
    end,
    {Ts,Seen#{Id=>true},NewHeld,NewCost,NewProfit,BaseFees+Base,QuoteFees+Quote}.
