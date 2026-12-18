%% Apache-2.0. Pure single-ladder scenarios. Either all bids or all asks
%% fill at their own limit prices. No refills, slippage or probability model.
%% Compare incremental wealth in USDT to keeping both starting balances.
-module(damage_mm_stress).
-export([report/4]).
-import(damage_mm_math,[fmt/1,scale/0,ceil_div/2,mul/2,cost/3]).

%% All monetary inputs use damage_mm_math fixed-point units, including the
%% fee rate plus buffer. The two scenarios are alternatives, not additive.
report(Quotes,Ref,Fee,ShockBps)
  when is_list(Quotes),is_integer(Ref),Ref>0,is_integer(Fee),Fee>=0,
       is_integer(ShockBps),ShockBps>=1,ShockBps=<10000 ->
    {Spend,Acquired,Delivered,Proceeds}=
        lists:foldl(fun(Q,Acc)->apply_quote(Q,Fee,Acc) end,{0,0,0,0},Quotes),
    %% Round the stress prices outwards and the marked values conservatively.
    Down=Ref*(10000-ShockBps) div 10000,
    Up=ceil_div(Ref*(10000+ShockBps),10000),
    #{scope=>single_ladder,mode=>hypothetical,shock_bps=>ShockBps,
      fee_with_buffer=>fmt(Fee),reference_usdt=>fmt(Ref),
      all_buys=>#{debit_usdt=>fmt(Spend),received_damage=>fmt(Acquired),
                  down_price_usdt=>fmt(Down),
                  vs_hold_usdt=>signed(Acquired*Down div scale()-Spend),
                  at_zero_vs_hold_usdt=>signed(-Spend)},
      all_sells=>#{debit_damage=>fmt(Delivered),received_usdt=>fmt(Proceeds),
                   up_price_usdt=>fmt(Up),
                   vs_hold_usdt=>signed(Proceeds-mul(Delivered,Up))}};
report(_,_,_,_) -> error(invalid_stress_input).

%% Preserve the planner's separate per-order rounding of principal and fee.
%% BUY pays the buffered fee in USDT. SELL consumes additional DAMAGE.
apply_quote(#{side:=Side,price:=P,quantity:=Q},Fee,{Spend,Acquired,Delivered,Proceeds})
  when is_integer(P),P>0,is_integer(Q),Q>0 ->
    case Side of
        <<"BUY">> -> {Spend+cost(P,Q,Fee),Acquired+Q,Delivered,Proceeds};
        <<"SELL">> -> {Spend,Acquired,Delivered+Q+mul(Q,Fee),Proceeds+P*Q div scale()};
        _ -> error(invalid_stress_quote)
    end;
apply_quote(_,_,_) -> error(invalid_stress_quote).

signed(N) when N<0 -> <<"-",(fmt(-N))/binary>>;
signed(N) -> fmt(N).
