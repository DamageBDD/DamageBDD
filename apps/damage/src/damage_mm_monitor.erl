%% Apache-2.0. Snapshot telemetry for the native policy. No network or disk I/O.
%% A successful sample describes a single observation. The public book
%% includes any visible native orders, so the two depths must never be added.
-module(damage_mm_monitor).
-export([observe/5, failure/3, summary/1, history/1]).
-import(damage_mm_math,[dec/1,fmt/1,ceil_div/2]).
-define(LIMIT,96).

%% Owned must be the reconciled orders from the worker, never candidates.
%% Both sides are measured against the same independent reference price.
observe(#{native_policy:=P}=C,M,Owned,Ref,J) when is_map(P) ->
    Event=try
        ok=damage_mm_plan:fresh(M,C),
        Now=erlang:system_time(millisecond),
        true=is_integer(Ref) andalso Ref>0,
        Deadline=maps:get(reference_expires_at_ms,M,undefined),
        case Deadline=:=undefined orelse (is_integer(Deadline) andalso Deadline>Now) of
            true -> ok;
            false -> error(stale_reference)
        end,
        Target=dec(maps:get(target_usdt,maps:get(depth_policy,C))),
        true=Target>0,
        Active=[O || #{status:=Status,remaining:=Qty}=O<-Owned,
                     Qty>0, Status=:= <<"SUBMITTED">> orelse Status=:= <<"PARTIAL_FILLED">>],
        Public=[#{side=>Side,price=>Price,quantity=>Qty}
                || {Side,Levels}<-[{<<"BUY">>,maps:get(bids,M)},{<<"SELL">>,maps:get(asks,M)}],
                   {Price,Qty}<-Levels],
        Age=erlang:monotonic_time(millisecond)-maps:get(fetched_mono,M),
        Until=Now+maps:get(max_feed_age_ms,C)-Age,
        #{kind=>observation, at_ms=>Now, book_age_ms=>Age,
          valid_until_ms=>case Deadline of undefined->Until; _->min(Until,Deadline) end,
          reference=>fmt(Ref),target_usdt=>fmt(Target),
          public=>depth(Public,Ref,C),owned=>depth(Active,Ref,C)}
    catch
        error:stale_market -> unavailable(stale_market);
        error:stale_reference -> unavailable(stale_reference);
        _:_ -> unavailable(invalid_observation)
    end,
    record(Event,J);
observe(_,_,_,_,J) -> J.

depth(Orders,Ref,C) ->
    D=damage_mm_depth:measure(Orders,Ref),
    Drift=case D of
        #{bid:=Bid,ask:=Ask} ->
            %% Signed midpoint drift from the independent reference.
            %% Round away from zero to retain sub-basis-point deviations.
            Diff=dec(Bid)+dec(Ask)-2*Ref,
            Magnitude=ceil_div(abs(Diff)*10000,2*Ref),
            case Diff<0 of true-> -Magnitude; false->Magnitude end;
        _ -> undefined
    end,
    %% gate/3 compares the unrounded spread with the strict 150 bps cap,
    %% including cases where a passing spread displays as 150 after rounding.
    %% Keep only these fixed keys in the journal. They must be available on
    %% restart after loading this module before binary_to_term(...,[safe]).
    Keys=[bid,ask,bid_usdt,ask_usdt,spread_bps_ceiling],
    (maps:with(Keys,D))#{mid_drift_bps=>Drift,check=>damage_mm_depth:gate(Orders,Ref,C)}.

failure(#{native_policy:=P},Why,J) when is_map(P) ->
    record(unavailable(reason(Why)),J);
failure(_,_,J) -> J.

unavailable(R) ->
    Kind=case R of
        stale_market -> stale;
        stale_reference -> stale;
        _ -> failure
    end,
    #{kind=>Kind,at_ms=>erlang:system_time(millisecond),reason=>R}.

%% Closed vocabulary keeps external messages, host paths and arbitrary
%% exception atoms out of persisted telemetry and safe-term journal loads.
reason({mm_stage,_,R}) -> reason(R);
reason({exchange_rejected,_,_}) -> exchange_rejected;
reason({exchange_rejected,_}) -> exchange_rejected;
reason({exchange_http_error,_,_}) -> exchange_http_error;
reason(R) ->
    case lists:member(R,[stale_market,stale_reference,reference_price_jump,
                         reference_sources_diverge,invalid_reference_observations,
                         reference_file_unavailable,future_reference,reference_price_outlier,
                         insufficient_reference_samples,reference_notional_too_small,
                         market_changed_during_placement,external_orders_present,
                         external_account_order,public_spread_limit,reference_outside_external_book,
                         reference_expiring,market_rules_changed,invalid_native_debit,
                         reference_outside_price_bounds,quote_outside_risk_limits,
                         daily_buy_limit,daily_sell_limit,inventory_two_sided_unfunded,
                         active_set_changed_during_placement,no_external_bid,no_external_ask,
                         reference_symbol_mismatch,unknown_reference_source,duplicate_reference_timestamp,
                         invalid_reference_decimal,reference_span_too_short,reference_file_too_large,
                         invalid_reference_timestamp,invalid_inventory_snapshot,
                         missing_quote_side,quote_spread_too_wide,
                         insufficient_bid_depth,insufficient_ask_depth,insufficient_both_sides,
                         daily_submission_limit,exchange_account_identity_changed,
                         exchange_api_trading_disabled,exchange_rate_limited,
                         order_outcome_unknown,order_rejected,cycle_timeout]) of
        true -> R;
        false -> cycle_failed
    end.

record(Event,J) ->
    J#{monitor_history=>[Event|lists:sublist(history(J),?LIMIT-1)]}.

%% Newest first. One cycle can produce an observation followed by a failure.
history(J) -> maps:get(monitor_history,J,[]).

summary(J) ->
    case history(J) of
        [] -> #{};
        [Latest|_]=Events ->
            Seen=[E||#{kind:=observation}=E<-Events],
            N=length(Seen),
            {Age,Fresh}=case Seen of
                [] -> {undefined,false};
                [#{at_ms:=At,valid_until_ms:=Until}|_] ->
                    Now=erlang:system_time(millisecond),
                    {Now-At,Now>=At andalso Now<Until}
            end,
            #{monitor=>#{latest_event=>Latest,retained_events=>length(Events),
                window_start_ms=>maps:get(at_ms,lists:last(Events)),
                observed_samples=>N,last_sample_age_ms=>Age,last_sample_fresh=>Fresh,
                stale_events=>length([ok||#{kind:=stale}<-Events]),
                failure_events=>length([ok||#{kind:=failure}<-Events]),
                owned_sample_pass_bps=>pass_bps(owned,Seen,N),
                public_sample_pass_bps=>pass_bps(public,Seen,N)}}
    end.

%% Ratios cover valid observations against their then-current targets.
%% No interpolation across missing, failed or stale observations.
pass_bps(_,_,0) -> undefined;
pass_bps(K,Seen,N) ->
    length([ok||#{K:=#{check:=ok}}<-Seen])*10000 div N.
