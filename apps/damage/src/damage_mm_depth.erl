%% Apache-2.0. Fixed-point depth for the DAMAGE/USDT market maker.
-module(damage_mm_depth).
-export([validate/1, check_time/1, measure/2, book/1, gate/3, sequence/2, charge/1]).
-import(damage_mm_math,[dec/1,fmt/1,scale/0,mul/2,ceil_div/2]).

validate(#{depth_policy:=P,strategy:=market_making,reference_price:=R}) when is_map(P) ->
    true=dec(maps:get(target_usdt,P))>0,
    case R of
        Mode when Mode=:=book_mid; Mode=:=independent -> 1=map_size(P);
        _ ->
            2=map_size(P),
            T=maps:get(expires_at_s,P),
            true=is_integer(T) andalso T>0
    end, ok;
validate(C) -> off=maps:get(depth_policy,C,off), ok.

%% Expiration must never prevent loading the config to pause or cancel.
check_time(#{depth_policy:=#{expires_at_s:=T}}) ->
    Now=erlang:system_time(second),
    if T=<Now -> error(depth_reference_expired);
       T>Now+3600 -> error(depth_reference_too_long);
       true -> ok end;
check_time(_) -> ok.

book(#{bid:=B,ask:=A,bids:=Bs,asks:=As}) ->
    Rows=[#{side=>S,price=>P,quantity=>Q} ||
        {S,L}<-[{<<"BUY">>,Bs},{<<"SELL">>,As}],{P,Q}<-L],
    (measure(Rows,(A+B) div 2))#{total_bid_usdt=>fmt(lists:sum([P*Q||{P,Q}<-Bs]) div scale())}.

%% Public book, account and candidate plan are measured separately.
%% Use remaining principal, never original size after a partial fill.
measure(Orders,Ref) ->
    Bs=levels(Orders,<<"BUY">>), As=levels(Orders,<<"SELL">>),
    Top=case {Bs,As} of
        {[],_}->#{spread_bps_ceiling=>undefined};
        {_,[]}->#{spread_bps_ceiling=>undefined};
        _ ->
            B=lists:max([P||{P,_}<-Bs]), A=lists:min([P||{P,_}<-As]),
            true=A>B,
            #{bid=>fmt(B),ask=>fmt(A),spread_bps_ceiling=>ceil_div((A-B)*20000,A+B)}
    end,
    Top#{center=>fmt(Ref),bid_usdt=>depth(Bs,Ref),ask_usdt=>depth(As,Ref)}.
levels(Orders,Side) ->
    [{P,V} || #{side:=S,price:=P,quantity:=Q}=O<-Orders,S=:=Side,
              V<-[maps:get(remaining,O,Q)],V>0].
depth(L,R) ->
    fmt(lists:sum([P*Q || {P,Q}<-L,abs(P-R)*10000=<200*R]) div scale()).

gate(Orders,Ref,#{depth_policy:=#{target_usdt:=Target}}) ->
    D=measure(Orders,Ref),
    Min=dec(Target), B=dec(maps:get(bid_usdt,D)), A=dec(maps:get(ask_usdt,D)),
    case maps:get(spread_bps_ceiling,D) of
        undefined -> missing_quote_side;
        _ when B<Min, A<Min -> insufficient_both_sides;
        _ when B<Min -> insufficient_bid_depth;
        _ when A<Min -> insufficient_ask_depth;
        _ ->
            %% Strictly below 150 bps, without rounding the comparison.
            Bid=dec(maps:get(bid,D)), Ask=dec(maps:get(ask,D)),
            case (Ask-Bid)*20000<150*(Ask+Bid) of
                true -> ok; false -> quote_spread_too_wide
            end
    end;
gate(_,_,_) -> ok.

charge(Qs) -> lists:sum([mul(P,Q)||#{price:=P,quantity:=Q}<-Qs]).
sequence(Qs,#{depth_policy:=P}) when is_map(P) ->
    alternate([O||#{side:= <<"BUY">>}=O<-Qs],[O||#{side:= <<"SELL">>}=O<-Qs]);
sequence(Qs,_) -> Qs.
alternate([B|Bs],[A|As]) -> [B,A|alternate(Bs,As)];
alternate(Bs,As) -> Bs++As.
