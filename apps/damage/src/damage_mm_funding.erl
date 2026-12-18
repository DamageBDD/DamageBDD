%% Apache-2.0. Node-treasury BTCUSDT -> USDT replenishment.
%% Runs INSIDE the existing single-symbol MM worker/journal, not a second writer.
%% No node-wallet call is reachable from this module. All amounts are fixed point.
-module(damage_mm_funding).
-export([preview/1, enable/1, pause/0, status/0, policy/1, validate_config/1,
         transition/3, observe/3, context/3, quotes/5, before_submit/5,
         record_submit/4, result_state/3, revalidate_submission/6]).
-import(damage_mm_math,[dec/1,fmt/1,scale/0,mul/2,down/2,up/2,ceil_div/2]).
-define(SYMBOL, <<"BTCUSDT">>).
-ifdef(TEST).
-export([enable_with/3]).
-endif.

%% These are operator commands. Merely loading the patch enables nothing.
preview(P) -> api(fun() ->
    C=policy(P), damage_mm:preview(?SYMBOL,C)
end).
enable(P) -> enable_with(P,damage_mm_coinstore,fun damage_mm:enable/2).
%% The TEST-only seam exercises first activation without credentials or orders.
%% Production always uses the authenticated adapter and durable enable gate.
enable_with(P,A,Enable) -> api(fun() ->
    C=policy(P), Old=damage_mm_config:load(?SYMBOL),
    ok=transition(?SYMBOL,Old,C),
    Creds=A:credentials(), Snap=A:snapshot(Creds),
    Uid=maps:get(uid,Snap), Target=damage_mm_config:load(<<"DAMAGEUSDT">>),
    case maps:get(expected_uid,Target) of
        undefined -> ok;
        Uid -> ok;
        _ -> error(exchange_account_identity_changed)
    end,
    %% Never replace an existing BTC account pin. The DAMAGE target must also
    %% match above; the durable enable gate rechecks the stored BTC pin again.
    case maps:get(expected_uid,Old) of
        undefined -> ok;
        Uid -> ok;
        _ -> error(exchange_account_identity_changed)
    end,
    case maps:get(strategy,Old) of
        replenish_usdt -> ok;
        _ ->
            Active=A:active(Creds,?SYMBOL),
            require(not lists:any(fun(O)->damage_mm_plan:owns(O,?SYMBOL) end,Active),
                    existing_btc_strategy_orders_require_cleanup)
    end,
    %% policy/1 inherits expected_uid=undefined on first use. Passing that
    %% explicit value to damage_mm:enable/2 looks like an account override.
    %% Bind only to the UID from the authenticated snapshot, not user input.
    Enable(?SYMBOL,C#{expected_uid=>Uid})
end).
pause() -> damage_mm:pause(?SYMBOL).
status() -> damage_mm:status(?SYMBOL).
api(F) -> try F() catch Class:R:Stack ->
    {error,damage_mm_coinstore:safe_exception(Class,R,Stack)} end.

%% Required limits have no implicit spending authority. A partial update is
%% allowed only after a replenishment policy already exists.
policy(Patch) when is_map(Patch) ->
    Old=damage_mm_config:load(?SYMBOL),
    Base=case maps:get(strategy,Old) of replenish_usdt -> maps:get(treasury,Old); _ -> #{} end,
    T=maps:merge(#{cooldown_ms=>300000,refresh_ms=>30000,
                  quote_lifetime_ms=>300000,max_spread_bps=>100,fee_buffer_bps=>20},
                 maps:merge(Base,Patch)),
    validate_policy(T),
    C=Old#{strategy=>replenish_usdt,treasury=>T,enabled=>false,
           levels=>1,reference_price=>book_mid,buy_budget_usdt=><<"0">>,
           sell_budget_base=>maps:get(lifetime_btc_cap,T),
           reserve_base=>maps:get(reserve_btc,T),
           max_order_usdt=>maps:get(chunk_usdt,T),
           max_daily_submitted_usdt=>maps:get(max_daily_usdt,T),
           min_notional_usdt=><<"0">>,
           refresh_ms=>maps:get(refresh_ms,T),
           quote_lifetime_ms=>maps:get(quote_lifetime_ms,T),
           max_spread_bps=>maps:get(max_spread_bps,T),
           fee_buffer_bps=>maps:get(fee_buffer_bps,T)},
    {ok,Safe}=damage_mm_config:validate(C), Safe.

validate_policy(T) ->
    Allowed=[low_usdt,target_usdt,chunk_usdt,reserve_btc,daily_btc_cap,
             lifetime_btc_cap,max_daily_usdt,cooldown_ms,refresh_ms,
             quote_lifetime_ms,max_spread_bps,fee_buffer_bps],
    require(is_map(T) andalso maps:keys(maps:without(Allowed,T))=:=[],invalid_treasury_policy),
    lists:foreach(fun(K)->require(dec(maps:get(K,T))>0,invalid_treasury_limit) end,
       [low_usdt,target_usdt,chunk_usdt,daily_btc_cap,lifetime_btc_cap,max_daily_usdt]),
    _=dec(maps:get(reserve_btc,T)),
    require(dec(maps:get(low_usdt,T))<dec(maps:get(target_usdt,T)),invalid_treasury_band),
    require(dec(maps:get(daily_btc_cap,T))=<dec(maps:get(lifetime_btc_cap,T)),invalid_treasury_limit),
    require(dec(maps:get(chunk_usdt,T))=<dec(maps:get(max_daily_usdt,T)),invalid_treasury_limit),
    lists:foreach(fun({K,Lo,Hi})->V=maps:get(K,T),
        require(is_integer(V) andalso V>=Lo andalso V=<Hi,invalid_treasury_policy)
    end,[{cooldown_ms,30000,86400000},{refresh_ms,5000,300000},
         {quote_lifetime_ms,30000,3600000},{max_spread_bps,1,1000},{fee_buffer_bps,0,250}]),ok.
validate_config(#{strategy:=market_making,treasury:=undefined}) -> ok;
validate_config(#{strategy:=replenish_usdt,treasury:=T}=C) ->
    validate_policy(T),
    require(maps:get(levels,C)=:=1 andalso dec(maps:get(buy_budget_usdt,C))=:=0 andalso
            maps:get(reference_price,C)=:=book_mid,invalid_treasury_execution_mode),
    lists:foreach(fun({K,TK})->
        require(dec(maps:get(K,C))=:=dec(maps:get(TK,T)),inconsistent_treasury_policy)
    end,[{max_order_usdt,chunk_usdt},{max_daily_submitted_usdt,max_daily_usdt},
         {reserve_base,reserve_btc},{sell_budget_base,lifetime_btc_cap}]),
    lists:foreach(fun(K)->require(maps:get(K,C)=:=maps:get(K,T),inconsistent_treasury_policy) end,
                  [refresh_ms,quote_lifetime_ms,max_spread_bps,fee_buffer_bps]),ok;
validate_config(_) -> error(invalid_treasury_execution_mode).

%% Switching the BTC worker from two-sided quoting requires completed cleanup.
%% Durable counters are never reset by a mode or policy change.
transition(S,Old,New) ->
    ok=damage_mm_risk:load_modules(),
    {module,damage_mm_recovery}=code:ensure_loaded(damage_mm_recovery),
    %% The disk decoder uses [safe]; load version-3 journal atoms before reading.
    {module,damage_mm_restriction}=code:ensure_loaded(damage_mm_restriction),
    Journal=damage_mm_disk:read(damage_mm_disk:path(S,journal),#{orders=>#{}}),
    require(not maps:get(trial_open,Journal,false) orelse not maps:get(enabled,New),
            live_pair_cleanup_pending),
    case maps:is_key(native_policy,Old)=/=maps:is_key(native_policy,New) of
        true -> require(not maps:get(enabled,Old) andalso map_size(maps:get(orders,Journal))=:=0,
                        pause_and_reconcile_before_native_transition);
        false -> ok
    end,
    require(not damage_mm_recovery:has_quarantine(Journal) orelse
            maps:get(strategy,New)=:=replenish_usdt,
            quarantined_risk_requires_replenisher_mode),
    require(maps:get(strategy,New)=/=replenish_usdt orelse S=:=?SYMBOL,
            treasury_requires_btcusdt),
    case maps:get(strategy,Old)=:=maps:get(strategy,New) of
        true -> ok;
        false ->
            J=damage_mm_disk:read(damage_mm_disk:path(S,journal),#{orders=>#{}}),
            require(not maps:get(enabled,Old) andalso map_size(maps:get(orders,J))=:=0,
                    pause_and_reconcile_btc_before_mode_change)
    end.

initial() -> #{day=>day(),daily_btc=>0,lifetime_btc=>0,last_submit_ms=>0,refilling=>false}.
state(J) ->
    T=maps:merge(initial(),maps:get(treasury_state,J,#{})),
    D=day(), Prev=maps:get(day,T),
    require(D>=Prev,clock_moved_backwards),
    lists:foreach(fun(K)->V=maps:get(K,T),require(is_integer(V) andalso V>=0,invalid_treasury_state) end,
                  [daily_btc,lifetime_btc,last_submit_ms]),
    require(is_boolean(maps:get(refilling,T)),invalid_treasury_state),
    case D>Prev of true->T#{day=>D,daily_btc=>0};false->T end.
observe(#{strategy:=replenish_usdt,treasury:=P},Snap,J) ->
    T=state(J), Total=usdt_total(Snap), Low=dec(maps:get(low_usdt,P)),
    High=dec(maps:get(target_usdt,P)),
    On=Total<High andalso (maps:get(refilling,T) orelse Total<Low),
    J#{treasury_state=>T#{refilling=>On}};
observe(_,_,J) -> J.
context(#{strategy:=replenish_usdt}=C,Snap,J) ->
    Seen=observe(C,Snap,J),
    Held=damage_mm_recovery:reserve(Snap,J),
    Held#{treasury_state=>state(Seen),treasury_now_ms=>erlang:system_time(millisecond),
          treasury_quote_submitted=>case maps:get(day,J,day()) of
              D -> case D<day() of true->0;false->maps:get(submitted,J,0) end end};
context(_,Snap,_) -> Snap.
usdt_total(Snap) ->
    B=balance(<<"USDT">>,Snap),maps:get(available,B)+maps:get(frozen,B).
balance(K,Snap) -> maps:get(K,maps:get(balances,Snap),#{available=>0,frozen=>0}).

quotes(?SYMBOL,M,Snap,Orders,#{treasury:=P}=C) ->
    R=maps:get(rules,M),
    require(maps:get(base,R)=:= <<"BTC">> andalso maps:get(quote,R)=:= <<"USDT">>,invalid_treasury_market),
    Ref=damage_mm_plan:reference(M,Orders,C),
    Fee=maps:get(fee,R)+maps:get(fee_buffer_bps,C)*scale() div 10000,
    require(Fee<scale(),invalid_treasury_fee),
    T=maps:get(treasury_state,Snap,state(#{})),
    Total=usdt_total(Snap), High=dec(maps:get(target_usdt,P)),
    Gap=max(0,High-Total),
    On=Gap>0 andalso (maps:get(refilling,T) orelse Total<dec(maps:get(low_usdt,P))),
    Now=maps:get(treasury_now_ms,Snap,erlang:system_time(millisecond)),
    Last=maps:get(last_submit_ms,T), require(Now>=Last,clock_moved_backwards),
    Own=[O||O<-Orders,damage_mm_plan:owns(O,?SYMBOL),damage_mm_plan:open(O)],
    Cooling=Own=:=[] andalso Last>0 andalso Now-Last<maps:get(cooldown_ms,P),
    B=balance(<<"BTC">>,Snap), Free=max(0,maps:get(available,B)-dec(maps:get(reserve_btc,P))),
    %% Gross submitted BTC includes a conservative fee buffer. Cancellation
    %% does NOT refund this loss/turnover budget; uncertain requests count too.
    DayLeft=max(0,dec(maps:get(daily_btc_cap,P))-maps:get(daily_btc,T)),
    LifeLeft=max(0,dec(maps:get(lifetime_btc_cap,P))-maps:get(lifetime_btc,T)),
    QuoteLeft=max(0,dec(maps:get(max_daily_usdt,P))-maps:get(treasury_quote_submitted,Snap,0)),
    %% Keeping an already-authorized resting order is not another submission.
    %% Only the keep/preview path sees Own; the final POST guard sees none.
    HeldDebit=lists:sum([maps:get(remaining,O)+mul(maps:get(remaining,O),Fee)
                        ||O<-Own,maps:get(side,O)=:= <<"SELL">>]),
    HeldQuote=lists:sum([mul(maps:get(price,O),maps:get(remaining,O))||O<-Own]),
    DebitCap=lists:min([Free,DayLeft+HeldDebit,LifeLeft+HeldDebit]),
    Price=up(max(maps:get(ask,M),maps:get(bid,M)+maps:get(tick,R)),maps:get(tick,R)),
    %% Size from desired NET proceeds, with strict gross chunk and funding caps.
    Gross=min(dec(maps:get(chunk_usdt,P)),QuoteLeft+HeldQuote),
    NetQty=Gap*scale()*scale() div (Price*(scale()-Fee)),
    QtyCap=min(NetQty,Gross*scale() div Price),
    Lot=maps:get(lot,R),
    Qty=lots(0,QtyCap div Lot,Lot,DebitCap,Fee),
    MinN=maps:get(min_notional,R,0), MinQ=max(maps:get(min_qty,R),Lot),
    MinP=maps:get(min_price,R), Scale=scale(),
    Reason=if
        not On -> usdt_within_band;
        Cooling -> refill_cooldown;
        DayLeft+HeldDebit=:=0 -> daily_btc_cap;
        LifeLeft+HeldDebit=:=0 -> lifetime_btc_cap;
        QuoteLeft+HeldQuote=:=0 -> daily_usdt_cap;
        Free=:=0 -> exchange_btc_reserve_reached;
        Qty<MinQ -> below_minimum_quantity;
        Price<MinP -> below_minimum_price;
        Price*Qty<MinN*Scale -> below_minimum_notional;
        true -> none
    end,
    Qs=case Reason of none->[#{symbol=>?SYMBOL,side=><<"SELL">>,price=>Price,quantity=>Qty}];_->[] end,
    QB=balance(<<"USDT">>,Snap),
    MinimumQty=max(up(MinQ,Lot),up(ceil_div(MinN*Scale,Price),Lot)),
    Funding=#{strategy=>replenish_usdt,reason=>Reason,
        rules=>#{lot=>fmt(Lot),min_quantity=>fmt(MinimumQty),
                 minimum_order_usdt_at_current_price=>fmt(mul(Price,MinimumQty)),
                 min_limit_notional_usdt=>fmt(MinN)},budget_basis=>settled_available_plus_frozen_usdt,
        settled_usdt=>fmt(Total),available_usdt=>fmt(maps:get(available,QB)),
        frozen_usdt=>fmt(maps:get(frozen,QB)),low_usdt=>maps:get(low_usdt,P),
        target_usdt=>maps:get(target_usdt,P),shortfall_usdt=>fmt(Gap),
        operator_quarantine_hold_btc=>fmt(maps:get(operator_quarantine_hold_btc,Snap,0)),
        available_btc=>fmt(maps:get(available,B)),reserve_btc=>maps:get(reserve_btc,P),
        daily_btc_submitted=>fmt(maps:get(daily_btc,T)),
        lifetime_btc_submitted=>fmt(maps:get(lifetime_btc,T)),
        planned_btc=>fmt(case Qs of []->0;_->Qty end),
        expected_net_usdt=>fmt(case Qs of []->0;_->Price*Qty*(scale()-Fee) div (scale()*scale()) end),
        wallet_topup=>explicit_approval_only,quote_count=>length(Qs)},
    #{reference=>Ref,quotes=>Qs,fee=>Fee,funding=>Funding,
      skipped=>case Reason of none->[];_->[#{side=><<"SELL">>,level=>1,reason=>Reason}] end}.

lots(Lo,Lo,Lot,_,_) -> Lo*Lot;
lots(Lo,Hi,Lot,Cap,Fee) ->
    Mid=(Lo+Hi+1) div 2,Q=Mid*Lot,
    case Q+mul(Q,Fee)=<Cap of
        true->lots(Mid,Hi,Lot,Cap,Fee);
        false->lots(Lo,Mid-1,Lot,Cap,Fee)
    end.

%% The initial plan and the final HTTP preflight use different book reads.
%% A one-tick ask change is not an authorization failure. Rebuild the single
%% replenishment quote from the FINAL snapshot before charging or journaling
%% an intent. The cycle still checks account identity, reference drift, all
%% opposite-side account orders, post-only funding and its execution lease.
%% Never increase the BTC quantity selected by the earlier plan.
revalidate_submission(Q,#{strategy:=replenish_usdt}=C,J,Snap,M,Orders) ->
    require(map_size(maps:get(orders,J))=:=0,treasury_order_already_pending),
    require(maps:get(symbol,Q)=:=?SYMBOL andalso maps:get(side,Q)=:= <<"SELL">>,
            invalid_treasury_quote),
    OldPrice=maps:get(price,Q), OldQty=maps:get(quantity,Q),
    require(is_integer(OldPrice) andalso OldPrice>0 andalso
            is_integer(OldQty) andalso OldQty>0,invalid_treasury_quote),
    Plan=quotes(?SYMBOL,M,context(C,Snap,J),Orders,C),
    case maps:get(quotes,Plan) of
        [] -> {defer,Plan};
        [Allowed] ->
            Price=maps:get(price,Allowed),
            %% Keep the configured drift ceiling, in addition to the cycle's
            %% external-reference movement check. No price tolerance is raised.
            require(abs(Price-OldPrice)*10000=<OldPrice*maps:get(reprice_bps,C),
                    treasury_price_drift_limit),
            R=maps:get(rules,M), Lot=maps:get(lot,R),
            Qty=down(min(OldQty,maps:get(quantity,Allowed)),Lot),
            MinQty=up(max(Lot,maps:get(min_qty,R)),Lot),
            MinNotional=max(maps:get(min_notional,R,0),dec(maps:get(min_notional_usdt,C))),
            case Qty>=MinQty andalso Price*Qty>=MinNotional*scale() of
                false ->
                    Why=case Qty<MinQty of
                        true -> below_minimum_quantity;
                        false -> below_minimum_notional
                    end,
                    {defer,submission_plan(Plan,[],Why)};
                true ->
                    Final=Allowed#{quantity=>Qty},
                    {submit,Final,submission_plan(Plan,[Final],none)}
            end
    end;
revalidate_submission(Q,_,_,_,_,_) -> {submit,Q,unchanged}.

submission_plan(Plan,Qs,Reason) ->
    Fee=maps:get(fee,Plan), S=scale(),
    {Qty,Net}=case Qs of
        [] -> {0,0};
        [Q] ->
            N=maps:get(quantity,Q),
            {N,maps:get(price,Q)*N*(S-Fee) div (S*S)}
    end,
    F=maps:get(funding,Plan),
    Plan#{quotes=>Qs,funding=>F#{reason=>Reason,planned_btc=>fmt(Qty),
          expected_net_usdt=>fmt(Net),quote_count=>length(Qs),
          pre_submit_revalidated=>true},
          skipped=>case Reason of
              none -> [];
              _ -> [#{side=><<"SELL">>,level=>1,reason=>Reason}]
          end}.

%% Re-read balances/market in the parent cycle before this final guard. No
%% outstanding sale proceeds are treated as cash, even after a POST ACK.
before_submit(Q,#{strategy:=replenish_usdt}=C,J,Snap,M) ->
    require(map_size(maps:get(orders,J))=:=0,treasury_order_already_pending),
    Plan=quotes(?SYMBOL,M,context(C,Snap,J),[],C),
    case maps:get(quotes,Plan) of
        [Allowed] ->
            require(maps:get(side,Q)=:= <<"SELL">> andalso
                    maps:get(price,Q)=:=maps:get(price,Allowed) andalso
                    maps:get(quantity,Q)=<maps:get(quantity,Allowed),treasury_plan_changed);
        [] -> error(treasury_plan_no_longer_funded)
    end;
before_submit(_,_,_,_,_) -> ok.
record_submit(Q,#{strategy:=replenish_usdt}=C,M,J) ->
    R=maps:get(rules,M),Fee=maps:get(fee,R)+maps:get(fee_buffer_bps,C)*scale() div 10000,
    Qty=maps:get(quantity,Q),Charge=Qty+mul(Qty,Fee),T=state(J),
    J#{treasury_state=>T#{daily_btc=>maps:get(daily_btc,T)+Charge,
        lifetime_btc=>maps:get(lifetime_btc,T)+Charge,last_submit_ms=>erlang:system_time(millisecond)}};
record_submit(_,_,_,J) -> J.
result_state(#{strategy:=replenish_usdt},_Plan,N) when N>0 -> refilling;
result_state(#{strategy:=replenish_usdt},Plan,0) ->
    case maps:get(reason,maps:get(funding,Plan)) of usdt_within_band->treasury_ready;_->refill_waiting end;
result_state(_,_,0) -> insufficient_funded_depth;
result_state(_,_,_) -> quoting.
require(true,_) -> ok;
require(false,R) -> error(R).
day() -> {D,_}=calendar:universal_time(),calendar:date_to_gregorian_days(D).
