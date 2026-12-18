%% Apache-2.0. Bounded review for one pair, no order or configuration writes.
-module(damage_mm_trial).
-export([prepare/3,prepare/4,decision/2,authorize/6,valid/1,check_book/4,status/1]).
-import(damage_mm_math,[dec/1,fmt/1]).
-define(S,<<"DAMAGEUSDT">>).
-define(TTL,120000).

prepare(C,A,Path) -> prepare_review(C,A,Path,trial).
prepare(C,A,Path,Opts) when is_map(Opts) -> prepare_review(C,A,Path,Opts);
prepare(_,_,_,_) -> {error,invalid_hold_options}.

prepare_review(C,A,Path,Opts) ->
    try
        _=duration(C,Opts),
        {Review,_,_}=review(C,A,A:credentials(),Path,erlang:system_time(millisecond),Opts),
        {ok,Review}
    catch Class:R:Stack -> {error,damage_mm_coinstore:safe_exception(Class,R,Stack)} end.

%% Check the envelope in both the caller and the server before starting a
%% task. The worker separately rebuilds the complete signed-off proposal.
decision(#{confirmation:=H,lifetime_ms:=Ms}=R,{confirm_live_pair,H})
  when is_binary(H),byte_size(H)=:=64,is_integer(Ms),Ms>0,Ms=<60000,
       not is_map_key(hold,R) -> true;
decision(#{confirmation:=H,lifetime_ms:=Ms,hold:=#{hold_seconds:=N}},
         {confirm_live_hold,H})
  when is_binary(H),byte_size(H)=:=64,is_integer(N),N>=61,N=<3600,Ms=:=N*1000 -> true;
decision(_,_) -> false.

duration(C,trial) -> min(60000,maps:get(quote_lifetime_ms,C));
duration(C,#{hold_seconds:=N,max_buy_price:=B,min_sell_price:=A}=Opts)
  when map_size(Opts)=:=3,is_integer(N),N>=61,N=<3600,is_binary(B),is_binary(A) ->
    require(N*1000=<maps:get(quote_lifetime_ms,C),hold_exceeds_quote_lifetime),
    require(dec(B)>0 andalso dec(B)<dec(A),invalid_hold_prices),
    N*1000;
duration(_,_) -> error(invalid_hold_options).

%% The checksum binds a human's decision to the exact proposal. Authority to
%% write comes separately from the supervisor's single active task.
authorize(C,A,K,Path,Review,Decision) ->
    require(decision(Review,Decision),explicit_confirmation_required),
    valid(Review),
    {Fresh,Plan,J}=review(C,A,K,Path,maps:get(issued_ms,Review),maps:get(hold,Review,trial)),
    require(Fresh=:=Review,live_preview_changed),
    valid(Review),
    {Plan,J}.

valid(#{issued_ms:=I,expires_ms:=E}) when is_integer(I),E=:=I+?TTL ->
    Now=erlang:system_time(millisecond),
    require(Now>=I andalso Now<E,live_preview_expired);
valid(_) -> error(invalid_live_preview).

review(C,A,K,Path,I,Opts) ->
    Duration=duration(C,Opts),
    require(not maps:get(enabled,C),pause_before_live_pair),
    require(maps:get(reference_price,C)=:=book_mid,incompatible_pair_policy),
    ok=damage_mm_takeover:ensure_clear(?S,Path),
    J=damage_mm_cycle:roll_day(damage_mm_cycle:journal(Path,C)),
    require(not maps:get(trial_open,J,false) andalso map_size(maps:get(orders,J))=:=0,
            awaiting_terminal_order_confirmation),
    require(not damage_mm_restriction:denied(J),exchange_api_trading_disabled),
    require(not damage_mm_recovery:has_quarantine(J),quarantined_order),
    #{uid:=U,balances:=Balances}=Snap=A:snapshot(K),
    require(is_binary(U) andalso byte_size(U)>0 andalso U=/= <<"0">>
            andalso U=:=maps:get(expected_uid,C)
            andalso U=:=maps:get(uid,J),exchange_account_identity_changed),
    require(A:active(K,?S)=:=[],account_orders_present),
    Funds=maps:with([<<"DAMAGE">>,<<"USDT">>],Balances),
    require(map_size(Funds)=:=2 andalso
            lists:all(fun(B)->maps:get(frozen,B)=:=0 end,maps:values(Funds)),funds_frozen),
    M=A:market(K,?S),
    #{quotes:=Qs,display:=Display}=Plan=damage_mm_pair:plan(C,M,Snap),
    ok=check_book(C,M,Plan,[]),
    require(maps:get(submitted,J)+damage_mm_depth:charge(Qs)=<
            dec(maps:get(max_daily_submitted_usdt,C)),daily_submission_limit),
    %% Recomputed both at preview and authorization, before either leg.
    ok=damage_mm_budget:check(J,Qs,maps:get(fee,Plan)),
    Base=Display#{mode=>review_only,order_type=>post_only,time_in_force=>gtc,
                  gross_budget=>damage_mm_budget:report(J),
                  cancellation=>client_side,lifetime_ms=>Duration,
                  issued_ms=>I,expires_ms=>I+?TTL},
    View=case Opts of
        trial -> Base;
        #{max_buy_price:=Ceiling,min_sell_price:=Floor} ->
            [#{price:=Buy},#{price:=Sell}]=Qs,
            require(Buy=<dec(Ceiling) andalso Sell>=dec(Floor),outside_hold_price_limits),
            Base#{hold=>Opts,planned_mid_band=>pair_band(Qs)}
    end,
    Digest=crypto:hash(sha256,term_to_binary({live_pair_v1,View,Plan,Funds,C,J},[deterministic])),
    valid(View),
    {View#{confirmation=>damage_mm_math:hex(Digest)},Plan,J}.

%% Our own best price may appear before the second POST. Subtract only
%% verified active quantities. Another writer at that level changes the book.
check_book(C,M,#{market_rules:=Rules,display:=D},Known) ->
    ok=damage_mm_plan:fresh(M,C),
    require(maps:get(symbol,M)=:=?S andalso maps:get(rules,M)=:=Rules,market_rules_changed),
    Bs=damage_mm_plan:external(maps:get(bids,M),<<"BUY">>,Known),
    As=damage_mm_plan:external(maps:get(asks,M),<<"SELL">>,Known),
    Bid=dec(maps:get(book_bid,D)), Ask=dec(maps:get(book_ask,D)),
    require(Bs=/=[] andalso As=/=[] andalso lists:max(Bs)=:=Bid andalso lists:min(As)=:=Ask,
            market_changed_during_placement),
    require((Ask-Bid)*10000=<maps:get(max_spread_bps,C)*((Bid+Ask) div 2),
            spread_requires_explicit_reference).

%% Report principal in the +/-2% band when the complete pair was first
%% verified. Reconstruct from the original sizes even on pre-upgrade receipts.
pair_band([#{price:=P},#{price:=Q}]=Os) ->
    damage_mm_depth:measure([maps:remove(remaining,O)||O<-Os],(P+Q) div 2).

status(J) ->
    Orders=maps:merge(maps:get(trial_orders,J,#{}),
        case maps:get(trial_open,J,false) of true -> maps:get(orders,J); false -> #{} end),
    Verified=maps:get(pair_verified_ms,J,undefined),
    Depth=case {Verified,maps:values(Orders)} of
        {Ts,[_,_]=Os} when is_integer(Ts) -> pair_band(Os);
        _ -> undefined
    end,
    Budget=case maps:is_key(submitted,J) of
        true -> damage_mm_budget:report(J);
        false -> undefined
    end,
    #{trial_open=>maps:get(trial_open,J,false),gross_budget=>Budget,
      verified_mid_band=>Depth,
      cancel_due_ms=>maps:get(cancel_due_ms,J,undefined),
      last_public_sample_ms=>maps:get(last_public_sample_ms,J,undefined),
      last_public_visible=>maps:get(last_public_visible,J,undefined),
      trial_started_ms=>maps:get(trial_started_ms,J,undefined),
      pair_verified_ms=>maps:get(pair_verified_ms,J,undefined),
      public_pair_seen_ms=>maps:get(public_pair_seen_ms,J,undefined),
      trial_orders=>[display(O)||{_,O}<-lists:sort(maps:to_list(Orders))]}.

display(O) ->
    (maps:with([side,client_id,order_id,status],O))#{
        price=>fmt(maps:get(price,O)),quantity=>fmt(maps:get(quantity,O)),
        filled=>fmt(maps:get(filled,O,0))}.

require(true,_) -> ok;
require(false,Why) -> error(Why).
