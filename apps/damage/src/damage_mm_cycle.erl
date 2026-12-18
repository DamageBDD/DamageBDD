%% Apache-2.0. Single-writer reconciliation, durable intents, no blind order retries.
-module(damage_mm_cycle).
-export([roll_day/1,depth_preview/6, native_summary/2, run/5, journal/2, safe_reason/1]).
-export([live_trial/7]).
-ifdef(TEST).
-export([trial_execute/6]).
-export([associate_active/2, submit_once/5, pending_orders/2]).
-endif.
-import(damage_mm_math,[dec/1, mul/2, cost/3]).
-define(DAMAGE, <<"DAMAGEUSDT">>).

journal(Path, C) ->
    ok=damage_mm_risk:load_modules(),
    {module,damage_mm_recovery}=code:ensure_loaded(damage_mm_recovery),
    {module,damage_mm_restriction}=code:ensure_loaded(damage_mm_restriction),
    J = damage_mm_disk:read(Path, #{version=>1, uid=>maps:get(expected_uid,C), orders=>#{},
        day=>day(), submitted=>0, last_quote_ms=>0, last_reference=>undefined,
        policy_hash=>undefined}),
    true=lists:member(maps:get(version,J),[1,2,3]),
    true=is_map(maps:get(orders,J)),
    true=map_size(maps:get(orders,J))=<64,
    ok=damage_mm_recovery:validate_journal(J),
    ok=damage_mm_restriction:validate_journal(J), J.

run(S, C, A, Path, Guard) ->
    {Outcome,Info}=run_cycle(S,C,A,Path,Guard),
    Risk=try
        Current=journal(Path,C),
        Final=case {Outcome,maps:get(enabled,C),maps:get(uid,Current)=:=maps:get(expected_uid,C)} of
            {error,true,true} ->
                Failed=damage_mm_monitor:failure(C,maps:get(reason,Info),Current),
                save_changed(Path,Current,Failed), Failed;
            _ -> Current
        end,
        Summary=maps:merge(damage_mm_recovery:summary(Final),damage_mm_restriction:summary(Final)),
        maps:merge(maps:merge(Summary,native_summary(C,Final)),budget_summary(S,Final))
    catch _:_ -> #{} end,
    {Outcome,maps:merge(Info,Risk)}.

native_summary(C,J) ->
    Limits=case maps:is_key(native_policy,C) of
        true -> damage_mm_risk:limits(C,roll_day(J));
        false -> #{}
    end,
    maps:merge(Limits,maps:merge(damage_mm_monitor:summary(J),damage_mm_performance:summary(J))).

save_changed(_,J,J) -> ok;
save_changed(Path,_,J) -> save(Path,J).

run_cycle(S, C, A, Path, Guard) ->
    try
        case maps:get(enabled,C) of
            true->ok=damage_mm_takeover:ensure_clear(S,Path);
            false->ok
        end,
        J = journal(Path,C),
        case {maps:get(trial_open,J,false),maps:get(enabled,C),map_size(maps:get(orders,J)),
              damage_mm_restriction:denied(J)} of
            {true,_,_,_} ->
                %% A durable one-shot intent only authorizes cleanup on restart.
                %% Never adopt unrelated active orders, even with our prefix.
                trial_cleanup(C,A,Path);
            {false,false,0,_} ->
                {ok, #{state=>paused, active_orders=>0,cleanup=>confirmed,
                       last_submission=>maps:get(last_submission,J,not_recorded)}};
            {false,true,0,true} ->
                %% Durable capability denial: no polling-driven POST retries,
                %% new client IDs or repeated consumption of submission caps.
                {error,#{reason=>exchange_api_trading_disabled,cleanup=>confirmed,
                         pending_orders=>[],active_orders=>0,
                         last_submission=>maps:get(last_submission,J,not_recorded)}};
            _ ->
                Creds=read_stage(credentials,fun A:credentials/0),
                Snapshot=read_stage(balances,fun()->A:snapshot(Creds) end),
                verify_uid(Snapshot,C,J),
                try work(S,C,A,Creds,Path,J,Snapshot,Guard)
                catch InnerClass:InnerWhy:InnerStack ->
                    %% Once identity is verified, pull our known quotes on risk/feed failure.
                    Cleanup=try cancel_all(A,Creds,Path,journal(Path,C))
                            catch _:_ -> pending end,
                    {error, #{reason=>damage_mm_coinstore:safe_exception(InnerClass,InnerWhy,InnerStack), cleanup=>cleanup_status(Cleanup),
                              pending_orders=>pending_orders(Path,C),
                              last_submission=>last_submission(Path,C)}}
                end
        end
    catch OuterClass:OuterWhy:OuterStack ->
        {error,#{reason=>damage_mm_coinstore:safe_exception(OuterClass,OuterWhy,OuterStack),
                 cleanup=>not_attempted}}
    end.

work(S,C,A,Creds,Path,J0,Snapshot,Guard) ->
    RawActive=read_stage(active_orders,fun()->A:active(Creds,S) end),
    %% Reclassify only a same-intent recorded refusal, after account verification.
    %% Old missing receipts and the operator quarantine are not changed.
    Checked=damage_mm_restriction:resolve(S,J0,RawActive),
    case Checked=:=J0 of true->ok; false->save(Path,Checked) end,
    ok=damage_mm_recovery:guard(A,Creds,Checked,RawActive),
    Active=associate_active(RawActive,Checked),
    ok=damage_mm_risk:account(C,Active,Checked),
    J1=adopt(S,Active,damage_mm_performance:observe(C,Snapshot,Checked)), save(Path,J1),
    Reconciled=reconcile(A,Creds,Path,J1,Active),
    J2=damage_mm_funding:observe(C,Snapshot,Reconciled), save(Path,J2),
    case maps:get(enabled,C) of
        false ->
            J3=cancel_all(A,Creds,Path,J2),
            require_clear(J3), {ok,#{state=>paused,active_orders=>0,cleanup=>confirmed,
                                   last_submission=>maps:get(last_submission,J3,not_recorded)}};
        true ->
            case damage_mm_restriction:denied(J2) of
                true -> error(exchange_api_trading_disabled);
                false -> ok
            end,
            Unknown=lists:any(fun(O)->not damage_mm_plan:open(O) end,
                              maps:values(maps:get(orders,J2))),
            case Unknown of
                true ->
                    J3=cancel_all(A,Creds,Path,J2), require_clear(J3),
                    replace(S,C,A,Creds,Path,J3,Guard);
                false ->
                    M=read_stage(market,fun()->A:market(Creds,S) end),
                    Owned=maps:values(maps:get(orders,J2)),
                    KnownOrders=[O||O<-Active,not damage_mm_plan:owns(O,S)]++Owned,
                    Preview=damage_mm_plan:quotes(S,M,
                         damage_mm_funding:context(C,virtual_balance(Snapshot,Owned,M,C),J2),
                         KnownOrders,C),
                    Ref=maps:get(reference,Preview), check_reference(Ref,C,J2),
                    JSeen=sample(C,M,Owned,Preview,J2),
                    save_changed(Path,J2,JSeen),
                    Age=erlang:system_time(millisecond)-maps:get(last_quote_ms,J2),
                    SamePolicy=maps:get(policy_hash,J2)=:=policy_hash(C),
                    Keep=SamePolicy andalso Owned=/=[] andalso Age>=0 andalso
                        Age<maps:get(quote_lifetime_ms,C) andalso
                        confirmed_resting(C,Owned) andalso
                        damage_mm_depth:gate(Owned,Ref,C)=:=ok andalso
                        damage_mm_plan:compatible(Owned,maps:get(quotes,Preview),maps:get(reprice_bps,C)),
                    case Keep of
                        true ->
                            ok=damage_mm_risk:prices(C,Ref,Owned),
                            ok=still_fresh(C,M,Preview),
                            {ok,(plan_status(Owned,Ref,C,Preview))#{state=>damage_mm_funding:result_state(C,Preview,length(Owned)),active_orders=>length(Owned),reference=>damage_mm_math:fmt(Ref),
                                      funding=>maps:get(funding,Preview),skipped=>maps:get(skipped,Preview)}};
                        false ->
                            J3=cancel_all(A,Creds,Path,JSeen), require_clear(J3),
                            replace(S,C,A,Creds,Path,J3,Guard)
                    end
            end
    end.

replace(S,C,A,Creds,Path,J0,Guard) ->
    ok=Guard(),
    %% Never spend virtual released funds: re-read AFTER terminal cancellations.
    Snapshot=read_stage(balances,fun()->A:snapshot(Creds) end), verify_uid(Snapshot,C,J0),
    Active=read_stage(active_orders,fun()->A:active(Creds,S) end),
    ok=damage_mm_recovery:guard(A,Creds,J0,Active),
    ok=damage_mm_risk:account(C,Active,J0),
    false=lists:any(fun(O)->damage_mm_plan:owns(O,S) end,Active),
    M=read_stage(market,fun()->A:market(Creds,S) end),
    Plan=damage_mm_plan:quotes(S,M,damage_mm_funding:context(C,Snapshot,J0),Active,C),
    Ref=maps:get(reference,Plan), check_reference(Ref,C,J0),
    J1=roll_day(S,damage_mm_performance:observe(C,Snapshot,damage_mm_funding:observe(C,Snapshot,J0))),
    Qs=maps:get(quotes,Plan),
    case preflight(Qs,Ref,C,J1) of ok->ok; Why->error(Why) end,
    ok=damage_mm_risk:check_charge(C,J1,Qs,maps:get(fee,Plan,0)),
    ok=budget_check(S,J1,Qs,maps:get(fee,Plan)),
    {Placed,SentPlan}=place_all(damage_mm_depth:sequence(Qs,C),Ref,S,C,A,Creds,Path,J1,Guard,Plan),
    {J2,FinalPlan}=verify_batch(S,C,A,Creds,Placed,SentPlan),
    FinalRef=maps:get(reference,FinalPlan),
    case damage_mm_depth:gate(maps:values(maps:get(orders,J2)),FinalRef,C) of
        ok -> ok; Failure -> error(Failure)
    end,
    J3=J2#{last_quote_ms=>erlang:system_time(millisecond),last_reference=>FinalRef,
           policy_hash=>policy_hash(C)}, save(Path,J3),
    Count=map_size(maps:get(orders,J3)),
    {ok,(plan_status(maps:values(maps:get(orders,J3)),FinalRef,C,FinalPlan))#{state=>damage_mm_funding:result_state(C,FinalPlan,Count),
          active_orders=>Count, reference=>damage_mm_math:fmt(FinalRef),
          daily_submitted_usdt=>damage_mm_math:fmt(maps:get(submitted,J3)),
          funding=>maps:get(funding,FinalPlan),skipped=>maps:get(skipped,FinalPlan)}}.

confirmed_resting(#{native_policy:=_},Orders) ->
    lists:all(fun(#{status:=Status})->Status=:= <<"SUBMITTED">> orelse
                                     Status=:= <<"PARTIAL_FILLED">> end,Orders);
confirmed_resting(_,_) -> true.

%% Cross-check every journaled order during placement. Any missing row,
%% replacement, partial fill or external writer stops further submissions.
batch_active(#{native_policy:=_}=C,Active,J) ->
    ok=damage_mm_risk:account(C,Active,J),
    exact_batch(Active,J);
batch_active(_,_,_) -> ok.

exact_batch(Active,J) ->
    Known=maps:get(orders,J),
    Match=fun(O) ->
        Saved=maps:get(maps:get(client_id,O),Known,#{}),
        map_size(Saved)>0 andalso
        maps:get(status,O)=:= <<"SUBMITTED">> andalso maps:get(filled,O)=:=0 andalso
        maps:get(remaining,O)=:=maps:get(quantity,Saved) andalso
        maps:get(order_id,O)=:=maps:get(order_id,Saved)
    end,
    case length(Active)=:=map_size(Known) andalso lists:all(Match,Active) of
        true -> ok; false -> error(active_set_changed_during_placement)
    end.

verify_batch(S,#{native_policy:=_}=C,A,Creds,J,Plan) ->
    Snap=read_stage(balances,fun()->A:snapshot(Creds) end), verify_uid(Snap,C,J),
    Raw=read_stage(active_orders,fun()->A:active(Creds,S) end),
    Active=associate_active(Raw,J), ok=batch_active(C,Active,J),
    M=read_stage(market,fun()->A:market(Creds,S) end),
    Latest=recheck(C,M,Active,J,Plan),
    Observed=damage_mm_performance:observe(C,Snap,J),
    {sample(C,M,Active,Latest,Observed),Latest};
verify_batch(_,_,_,_,J,Plan) -> {J,Plan}.

sample(#{native_policy:=_}=C,M,Orders,#{reference:=R,reference_data:=D},J) ->
    damage_mm_monitor:observe(C,M#{reference_expires_at_ms=>maps:get(expires_at_ms,D)},Orders,R,J);
sample(_,_,_,_,J) -> J.

still_fresh(#{native_policy:=_}=C,M,#{reference_data:=#{expires_at_ms:=End}}) ->
    ok=damage_mm_plan:fresh(M,C),
    case erlang:system_time(millisecond)+maps:get(refresh_ms,C)<End of
        true->ok; false->error(reference_expiring)
    end;
still_fresh(_,_,_) -> ok.

recheck(#{native_policy:=_}=C,M,Known,J,#{reference:=Original,quotes:=Qs}=Plan) ->
    case maps:get(rules,M)=:=maps:get(market_rules,Plan) of
        true->ok; false->error(market_rules_changed)
    end,
    {Current,Feed}=damage_mm_plan:reference_info(M,Known,C),
    case abs(Current-Original)*10000=<Original*maps:get(reprice_bps,C) of
        true -> ok; false -> error(market_changed_during_placement)
    end,
    check_reference(Current,C,J),
    ok=damage_mm_risk:prices(C,Current,Qs),
    case damage_mm_depth:gate(Qs,Current,C) of ok->ok; Reason->error(Reason) end,
    Fresh=Plan#{reference=>Current,reference_data=>damage_mm_risk:public_reference(Feed)},
    ok=still_fresh(C,M,Fresh), Fresh;
recheck(_,_,_,_,Plan) -> Plan.

place_all([],_,_,_,_,_,_,J,_,Plan) -> {J,Plan};
place_all([Proposed|Rest],Ref,S,C,A,Creds,Path,J0,Guard,Plan0) ->
    ok=Guard(),
    Snapshot=read_stage(balances,fun()->A:snapshot(Creds) end), verify_uid(Snapshot,C,J0),
    RawActive=read_stage(active_orders,fun()->A:active(Creds,S) end),
    ok=damage_mm_recovery:guard(A,Creds,J0,RawActive),
    Active=associate_active(RawActive,J0), ok=batch_active(C,Active,J0),
    M=read_stage(market,fun()->A:market(Creds,S) end),
    Known=[O||O<-Active,not damage_mm_plan:owns(O,S)]++maps:values(maps:get(orders,J0)),
    CurrentRef=damage_mm_plan:reference(M,Known,C),
    case abs(CurrentRef-Ref)*10000=<Ref*maps:get(reprice_bps,C) of
        true->ok; false->error(market_changed_during_placement)
    end,
    check_reference(CurrentRef,C,J0),
    %% Reprice/resize only the replenisher from this final snapshot. Never
    %% loosen the pre-submit guard or retry a previously journaled intent.
    case damage_mm_funding:revalidate_submission(Proposed,C,J0,Snapshot,M,Known) of
        {defer,FreshPlan} ->
            %% No POST, new client ID or budget charge. Persist hysteresis from
            %% the same balances, and expose why the refill is no longer needed.
            {roll_day(S,damage_mm_funding:observe(C,Snapshot,J0)),FreshPlan};
        {submit,Q,UpdatedPlan} ->
            Plan=case UpdatedPlan of unchanged->Plan0; _->UpdatedPlan end,
            ok=damage_mm_plan:affordable(Q,M,Snapshot,{Known,C}),
            ok=damage_mm_funding:before_submit(Q,C,J0,Snapshot,M),
            %% Recheck pause/config authorization after potentially slow reads.
            ok=Guard(),
            ok=damage_mm_depth:check_time(C),
            _=recheck(C,M,Known,J0,Plan),
            submit_planned(Q,Rest,Ref,S,C,A,Creds,Path,J0,Guard,M,Plan)
    end.

submit_planned(Q,Rest,Ref,S,C,A,Creds,Path,J0,Guard,M,Plan) ->
    J=roll_day(S,J0), N=mul(maps:get(price,Q),maps:get(quantity,Q)),
    case maps:get(submitted,J)+N=<dec(maps:get(max_daily_submitted_usdt,C)) of
        true->ok; false->error(daily_submission_limit)
    end,
    Id=damage_mm_plan:new_id(S),
    Intent=Q#{client_id=>Id,status=>unknown,phase=>place_pending,
              created_ms=>erlang:system_time(millisecond),filled=>0},
    %% Use the final snapshot's fee, which may differ from the preview. Only
    %% the current intent is committed, even when the whole batch was checked.
    Budgeted=case S of
        ?DAMAGE ->
            Fee=maps:get(fee,maps:get(rules,M))+maps:get(fee_buffer_bps,C)*damage_mm_math:scale() div 10000,
            ok=damage_mm_budget:check(J,[Q|Rest],Fee),
            damage_mm_budget:record(J,Q,Fee);
        _ -> J
    end,
    Charged=damage_mm_risk:record(C,damage_mm_funding:record_submit(Q,C,M,Budgeted),Q,M),
    Pending=put_order(Charged#{submitted=>maps:get(submitted,J)+N},Intent),
    %% The disk sync and rename MUST complete before the POST is sent.
    save(Path,Pending),
    %% A paused worker, changed feed or slow disk must not lead to a late POST.
    %% This rollback is reachable ONLY before calling the adapter. Once the
    %% POST begins, even a timeout retains the durable charge and intent.
    case S=:=?DAMAGE of
        true ->
            try
                ok=Guard(),
                ok=damage_mm_plan:fresh(M,C),
                ok=damage_mm_depth:check_time(C),
                _=recheck(C,M,maps:values(maps:get(orders,J)),J,Plan)
            catch Class:Why:Stack ->
                save(Path,J),erlang:raise(Class,Why,Stack)
            end;
        false -> ok
    end,
    case submit_once(A,Creds,Path,Pending,Intent) of
        {acknowledged, Sent} ->
            Next=refresh(A,Creds,Sent,Id), save(Path,Next),
            case maps:find(Id,maps:get(orders,Next)) of
                {ok,Confirmed}->
                    case damage_mm_plan:open(Confirmed) of
                        true->place_all(Rest,Ref,S,C,A,Creds,Path,Next,Guard,Plan);
                        false->error(order_outcome_unknown)
                    end;
                error -> error(order_closed_during_placement)
            end;
        {rejected, Rejected} ->
            case damage_mm_restriction:denied(Rejected) of
                true -> error(exchange_api_trading_disabled);
                false -> error(order_rejected)
            end;
        {unknown, _Uncertain} -> error(order_outcome_unknown)
    end.

%% Pending was durably written BEFORE entry. Preserve the observed result
%% BEFORE any lookup/cancel can fail or overwrite the cycle's displayed reason.
%% A process kill during the POST can still prevent receipt persistence; such
%% legacy/interrupted intents remain UNKNOWN, never inferred to be rejected.
submit_once(A,Creds,Path,Pending,Intent) ->
    Result=try A:place(Creds,Intent)
           catch Class:Why:Stack ->
               {unknown,damage_mm_coinstore:safe_exception(Class,Why,Stack)}
           end,
    Id=maps:get(client_id,Intent),
    Base=#{client_id=>Id,symbol=>maps:get(symbol,Intent),
           recorded_ms=>erlang:system_time(millisecond)},
    {Outcome,Receipt,Observed}=case Result of
        {ok,OrderId} when (is_binary(OrderId) andalso byte_size(OrderId)>0
                          andalso byte_size(OrderId)=<128) orelse
                         (is_integer(OrderId) andalso OrderId>0) ->
            {acknowledged,Base#{outcome=>acknowledged,order_id=>OrderId},
             Intent#{order_id=>OrderId}};
        {rejected,Reason} ->
            {rejected,Base#{outcome=>rejected,reason=>submission_reason(Reason)},Intent};
        {unknown,Reason} ->
            {unknown,Base#{outcome=>unknown,reason=>submission_reason(Reason)},Intent};
        _ ->
            {unknown,Base#{outcome=>unknown,reason=>unexpected_placement_reply},Intent}
    end,
    WithReceipt=put_order(Pending#{last_submission=>Receipt},
                          Observed#{submission=>Receipt}),
    %% Even an allowlisted rejection leaves a durable receipt after its
    %% reservation is released. Submission/daily/lifetime charges are unchanged.
    Next=case Outcome of
        rejected ->
            case damage_mm_restriction:is_pair_refusal(maps:get(reason,Receipt)) of
                true ->
                    %% Keep the actual reply even if archive validation or a
                    %% subsequent write fails. Restart can finish the repair.
                    save(Path,WithReceipt),
                    Classified=damage_mm_restriction:resolve(maps:get(symbol,Intent),WithReceipt,[]),
                    remove_order(Classified,Id);
                false -> remove_order(WithReceipt,Id)
            end;
        _ -> WithReceipt
    end,
    save(Path,Next),
    {Outcome,Next}.

submission_reason(Code) when is_binary(Code) ->
    %% Compatibility with adapters returning {rejected, <<"3113">>}.
    damage_mm_coinstore:safe_error({exchange_rejected,Code});
submission_reason(Reason) -> damage_mm_coinstore:safe_error(Reason).

last_submission(Path,C) ->
    try maps:get(last_submission,journal(Path,C),not_recorded)
    catch _:_ -> unavailable end.

adopt(S,Active,J) ->
    %% The active list can restore an exchange order ID lost when the node
    %% crashed after POST acceptance but before its acknowledgement was saved.
    lists:foldl(fun(O,Acc)->
        Id=maps:get(client_id,O),
        case damage_mm_plan:owns(O,S) of
            false -> Acc;
            true ->
                case maps:find(Id,maps:get(orders,Acc)) of
                    error -> put_order(Acc,O#{created_ms=>0,phase=>recovered});
                    {ok,Old} -> store_observation(Acc,Old,observed(Old,O,active_list))
                end
        end
    end,J,Active).

reconcile(A,C,Path,J,Active) ->
    lists:foldl(fun(Id,Acc)->
        Next=refresh(A,C,Acc,Id,Active),
        %% Persist each confirmation. A later lookup failure must not undo
        %% already-observed fills or terminal states for earlier orders.
        save(Path,Next), Next
    end,J,maps:keys(maps:get(orders,J))).

refresh(A,C,J,Id) -> refresh(A,C,J,Id,[]).
refresh(A,C,J,Id,Active) ->
    Old=maps:get(Id,maps:get(orders,J)),
    Result=case erlang:function_exported(A,lookup,2) of
        true -> A:lookup(C,Old);
        false -> A:order(C,Id) %% Existing offline/custom adapters remain compatible.
    end,
    case Result of
        unknown ->
            case [O || O<-Active,maps:get(client_id,O)=:=Id] of
                [O] ->
                    %% A verified active record preserves the reservation; it
                    %% is not proof of cancellation, and cannot clear an intent.
                    store_observation(J,Old,observed(Old,O,active_list));
                [] -> put_order(J,Old#{status=>unknown,lookup_state=>not_found,
                                      last_lookup_ms=>erlang:system_time(millisecond)});
                _ -> error(ambiguous_order_lookup)
            end;
        O when is_map(O) ->
            store_observation(J,Old,observed(Old,O,order_info))
    end.

store_observation(J,Old,Updated) ->
    %% The active flag is set only by observe/3 after account verification.
    Next=damage_mm_performance:fill(Old,Updated,J),
    case damage_mm_plan:terminal(Updated) of
        true->remove_order(track_trial(Next,Updated),maps:get(client_id,Old));
        false->put_order(Next,Updated)
    end.

%% Bind known active records by the saved venue ID as well as local ID.
%% Otherwise a clOrdId="0" row is counted as both foreign and journaled,
%% skewing reservations/reference subtraction. No economic-field guessing.
associate_active(Active,J) ->
    Known=maps:values(maps:get(orders,J)),
    Bound=lists:map(fun(O) ->
        case [Old || Old<-Known, selectors_match(Old,O)] of
            [] -> O;
            [Old] -> observed(Old,O,active_list);
            _ -> error(ambiguous_order_lookup)
        end
    end,Active),
    Matched=[maps:get(client_id,O) || O<-Bound,
             maps:is_key(maps:get(client_id,O),maps:get(orders,J))],
    case length(Matched)=:=length(lists:usort(Matched)) of
        true -> Bound;
        false -> error(ambiguous_order_lookup)
    end.
selectors_match(Old,O) ->
    Client=maps:get(client_id,Old),
    (Client=/= <<"0">> andalso maps:get(client_id,O)=:=Client) orelse
    case maps:get(order_id,Old,undefined) of
        undefined -> false;
        Known -> maps:get(order_id,O,undefined)=:=Known
    end.

observed(Old,O,Source) ->
    Bound=damage_mm_coinstore:bind_order(Old,O),
    Same=lists:all(fun(K)->maps:get(K,Bound)=:=maps:get(K,Old) end,
                   [client_id,symbol,side,price,quantity]),
    case Same of true->ok; false->error(order_lookup_identity_mismatch) end,
    case maps:get(filled,Bound)>=maps:get(filled,Old,0) of
        true -> ok;
        false -> error(order_fill_regression)
    end,
    (maps:merge(Old,Bound))#{lookup_state=>Source,
                           last_lookup_ms=>erlang:system_time(millisecond)}.

%% Deliberately no raw journal, credentials, response bodies or arbitrary
%% exception values in status. These are the reservations still blocking us.
pending_orders(Path,C) ->
    try
        J=journal(Path,C),
        [(maps:with([client_id,order_id,exchange_client_id,identity_match,
                    symbol,status,phase,lookup_state,last_lookup_ms],O))#{
                    submission=>maps:get(submission,O,not_recorded)}
         || {_Id,O}<-lists:sort(maps:to_list(maps:get(orders,J)))]
    catch _:_ -> unavailable end.

cancel_all(A,C,Path,J) ->
    lists:foldl(fun(Id,Acc)->
        %% Recheck identity before using a venue-ID cancellation. In particular,
        %% the error-cleanup path must not cancel a conflicting lookup result.
        %% Missing remains unresolved, but an identity/transport exception is
        %% not an instruction to send a cancellation blindly.
        case try {ok,verify_cancel(A,C,Acc,Id)} catch _:_ -> verification_failed end of
            verification_failed ->
                O=maps:get(Id,maps:get(orders,Acc)),
                Pending=put_order(Acc,O#{phase=>cancel_pending}),
                save(Path,Pending), Pending;
            {ok,Checked} ->
                save(Path,Checked),
                case maps:find(Id,maps:get(orders,Checked)) of
                    error -> Checked; %% Already terminal: no cancellation needed.
                    {ok,O} ->
                        Pending=put_order(Checked,O#{phase=>cancel_pending}), save(Path,Pending),
                        %% An ACK, partial success or failure never releases funds.
                        _=try A:cancel(C,O) catch _:_ -> error end,
                        New=try refresh(A,C,Pending,Id) catch _:_ -> Pending end,
                        save(Path,New), New
                end
        end
    end,J,maps:keys(maps:get(orders,J))).

require_clear(J) ->
    case map_size(maps:get(orders,J)) of 0->ok; _->error(awaiting_terminal_order_confirmation) end.
cleanup_status(#{orders:=Orders}) when map_size(Orders)=:=0 -> confirmed;
cleanup_status(_) -> pending.
verify_uid(#{uid:=U},C,J) ->
    case U=:=maps:get(expected_uid,C) andalso U=:=maps:get(uid,J) of
        true->ok; false->error(exchange_account_identity_changed)
    end.

%% Preview only: own open reservations are released hypothetically, never for a POST.
virtual_balance(Snapshot,Owned,M,C) ->
    R=maps:get(rules,M), Base=maps:get(base,R), Quote=maps:get(quote,R),
    Fee=maps:get(fee,R)+maps:get(fee_buffer_bps,C)*damage_mm_math:scale() div 10000,
    Bs=maps:get(balances,Snapshot),
    New=lists:foldl(fun(O,Acc)->
        {Currency,Amount}=case maps:get(side,O) of
            <<"BUY">>->{Quote,cost(maps:get(price,O),maps:get(remaining,O),Fee)};
            <<"SELL">>->{Base,maps:get(remaining,O)}
        end,
        B=maps:get(Currency,Acc,#{available=>0,frozen=>0}),
        %% Do not manufacture more funds than the exchange says are frozen.
        Release=min(Amount,maps:get(frozen,B)),
        Acc#{Currency=>B#{available=>maps:get(available,B)+Release,frozen=>maps:get(frozen,B)-Release}}
    end,Bs,Owned), Snapshot#{balances=>New,virtual_own_ids=>[maps:get(client_id,O)||O<-Owned]}.
check_reference(Ref,C,J) ->
    case {maps:get(last_reference,J),maps:get(policy_hash,J)=:=policy_hash(C)} of
        {Old,true} when is_integer(Old),Old>0 ->
            case abs(Ref-Old)*10000=<Old*maps:get(max_reference_move_bps,C) of
                true->ok; false->error(reference_price_jump)
            end;
        _->ok
    end.
policy_hash(C) -> crypto:hash(sha256,term_to_binary(C,[deterministic])).
budget_check(?DAMAGE,J,Qs,Fee) -> damage_mm_budget:check(J,Qs,Fee);
budget_check(_,_,_,_) -> ok.

budget_summary(?DAMAGE,J) -> #{gross_budget=>damage_mm_budget:report(J)};
budget_summary(_,_) -> #{}.

roll_day(J) -> roll_day(?DAMAGE,J).
roll_day(S,J) ->
    Today=day(), Prev=maps:get(day,J),
    if Today>Prev ->
           Seed=case S of ?DAMAGE->damage_mm_budget:carry(J); _->J end,
           maps:without([native_buy_debit,native_sell_debit],Seed#{day=>Today,submitted=>0});
       Today=:=Prev -> J;
       true -> error(clock_moved_backwards)
    end.
day() -> {D,_}=calendar:universal_time(),calendar:date_to_gregorian_days(D).
put_order(J,O) ->
    Tracked=track_trial(J,O),
    Tracked#{orders=>(maps:get(orders,Tracked))#{maps:get(client_id,O)=>O}}.
track_trial(#{trial_open:=true,trial_orders:=Os}=J,#{client_id:=Id}=O) ->
    Summary=maps:with([client_id,order_id,side,price,quantity,status,filled],O),
    Row=case maps:get(submission,O,undefined) of
        #{outcome:=rejected} -> Summary#{status=><<"REJECTED">>};
        _ -> Summary
    end,
    J#{trial_orders=>Os#{Id=>Row}};
track_trial(J,_) -> J.
remove_order(J,Id) -> J#{orders=>maps:remove(Id,maps:get(orders,J))}.
save(Path,J) -> damage_mm_disk:write(Path,J).
read_stage(Stage,F) -> damage_mm_coinstore:checked(Stage,F).
%% Keep the adapter's endpoint/status/redacted message; never return raw exceptions.
safe_reason(R) -> damage_mm_coinstore:safe_error(R).

plan_status(Orders,Ref,C,Plan) ->
    maps:merge(depth_status(Orders,Ref,C),maps:with([reference_data,inventory_sizing],Plan)).
depth_status(Orders,Ref,#{depth_policy:=P}) when is_map(P) ->
    #{owned_depth=>damage_mm_depth:measure(Orders,Ref)};
depth_status(_,_,_) -> #{}.

preflight(Qs,Ref,#{depth_policy:=P}=C,J) when is_map(P) ->
    case damage_mm_depth:gate(Qs,Ref,C) of
        ok ->
            case damage_mm_depth:charge(Qs)=<daily_left(C,J) of
                true -> ok; false -> daily_submission_limit
            end;
        Why -> Why
    end;
preflight(_,_,_,_) -> ok.
daily_left(C,J) ->
    max(0,dec(maps:get(max_daily_submitted_usdt,C))-maps:get(submitted,J)).

%% Hypothetical replacement only. No journal writes, cancellations or submissions.
depth_preview(S,C,M,Snap,Raw,J0) ->
    J=roll_day(S,J0), Active=associate_active(Raw,J),
    Owned=[O||O<-Active,damage_mm_plan:owns(O,S),damage_mm_plan:open(O)],
    F=fun damage_mm_math:fmt/1,
    Book=damage_mm_depth:book(M),
    Report=#{mode=>read_only,public_mid_band=>Book,
           owned_mid_band=>damage_mm_depth:measure(Owned,dec(maps:get(center,Book))),
           owned_order_count=>length(Owned),account_order_count=>length(Active),
           policy=>maps:with([reference_price,depth_policy,max_spread_bps,levels,
              buy_budget_usdt,sell_budget_base,max_order_usdt,max_daily_submitted_usdt],C),
           daily_remaining_usdt=>F(daily_left(C,J)),
           trading_denied=>damage_mm_restriction:denied(J),
           balances=>maps:map(fun(_,B)->maps:map(fun(_,V)->F(V) end,
               maps:with([available,frozen],B)) end,
               maps:with([<<"USDT">>,<<"DAMAGE">>],maps:get(balances,Snap)))},
    Base=maps:merge(maps:merge(Report,damage_mm_risk:limits(C,J)),budget_summary(S,J)),
    try
        ok=damage_mm_risk:account(C,Active,J),
        Plan=damage_mm_plan:quotes(S,M,virtual_balance(Snap,Owned,M,C),Active,C),
        Ref=maps:get(reference,Plan), check_reference(Ref,C,J),
        Qs=maps:get(quotes,Plan),
        ok=damage_mm_risk:check_charge(C,J,Qs,maps:get(fee,Plan,0)),
        ok=still_fresh(C,M,Plan),
        Preview=(maps:merge(Base,maps:with([reference_data,inventory_sizing],Plan)))#{
              owned=>damage_mm_depth:measure(Owned,Ref),
              planned=>damage_mm_depth:measure(Qs,Ref),
              replacement_usdt=>F(damage_mm_depth:charge(Qs)),
              depth_check=>case maps:get(depth_policy,C,off) of
                  off -> off; _ -> preflight(Qs,Ref,C,J)
              end,
              funding=>maps:get(funding,Plan),skipped=>maps:get(skipped,Plan)},
        try budget_check(S,J,Qs,maps:get(fee,Plan)) of
            ok -> Preview
        catch error:budget_exhausted -> Preview#{blocked=>budget_exhausted} end
    catch error:R -> Base#{blocked=>safe_reason(R)} end.

%% Only the running symbol worker may issue the short-lived capability.
live_trial(Parent,Token,C,A,Path,Review,Decision) ->
    Guard=fun() ->
        ok=trial_owner(Parent,A,Path),
        case gen_server:call(Parent,{trial_authorize,Token,C},5000) of
            ok -> ok;
            _ -> error(operator_stop)
        end
    end,
    trial_execute(C,A,Path,Review,Decision,Guard).

-ifdef(TEST).
trial_owner(Parent,A,Path) ->
    case A of
        damage_mm_fake_exchange -> ok;
        _ -> registered_owner(Parent,A,Path)
    end.
-else.
trial_owner(Parent,A,Path) -> registered_owner(Parent,A,Path).
-endif.

registered_owner(Parent,damage_mm_coinstore,Path) when is_pid(Parent) ->
    Parent=damage_mm:where(<<"DAMAGEUSDT">>),
    Path=damage_mm_disk:path(<<"DAMAGEUSDT">>,journal), ok.

trial_execute(C,A,Path,Review,Decision,Guard) ->
    try
        ok=Guard(), K=A:credentials(),
        {Plan,J}=damage_mm_trial:authorize(C,A,K,Path,Review,Decision),
        ok=Guard(),
        %% Consume even if stopped before the first POST. The journal is
        %% part of the review digest, so the same decision cannot be replayed.
        Duration=maps:get(lifetime_ms,Review), Wall=erlang:system_time(millisecond),
        End=erlang:monotonic_time(millisecond)+Duration,
        Start=J#{trial_ticket_hash=>maps:get(confirmation,Review),trial_open=>true,
                 trial_started_ms=>Wall,cancel_due_ms=>Wall+Duration,trial_orders=>#{},
                 last_public_sample_ms=>undefined,last_public_visible=>undefined,
                 pair_verified_ms=>undefined,public_pair_seen_ms=>undefined},
        save(Path,Start),
        Outcome=try
            Sent=lists:foldl(fun(Q,Acc) ->
                ok=Guard(),
                {Snap,Os,M}=trial_view(C,A,K,Acc,Plan),
                ok=damage_mm_plan:affordable(Q,M,Snap,{Os,C}),
                Before=fun() ->
                    ok=Guard(),ok=damage_mm_trial:valid(Review),
                    ok=damage_mm_plan:fresh(M,C),
                    case erlang:monotonic_time(millisecond)<End of
                        true -> ok; false -> error(live_window_elapsed)
                    end
                end,
                ok=Before(),
                {Next,Plan}=submit_planned(Q,[],0,<<"DAMAGEUSDT">>,C,A,K,Path,Acc,Before,M,Plan),
                Next
            end,Start,maps:get(quotes,Plan)),
            trial_watch(C,A,K,Path,Sent,Plan,Guard,End)
        catch Class1:R1:Stack1 -> {error,damage_mm_coinstore:safe_exception(Class1,R1,Stack1)} end,
        case {Outcome,trial_cleanup(C,A,Path)} of
            {ok,Result} -> Result;
            {{error,Why},{ok,Info}} -> {error,Info#{reason=>Why}};
            {{error,Why},{error,Info}} ->
                {error,Info#{reason=>Why,cleanup_reason=>maps:get(reason,Info)}}
        end
    catch Class:R:Stack ->
        {error,#{reason=>damage_mm_coinstore:safe_exception(Class,R,Stack),cleanup=>not_attempted}}
    end.

trial_view(C,A,K,J,Plan) ->
    Snap=A:snapshot(K),verify_uid(Snap,C,J),
    Raw=A:active(K,<<"DAMAGEUSDT">>),
    Os=associate_active(Raw,J),ok=exact_batch(Os,J),
    M=A:market(K,<<"DAMAGEUSDT">>),
    ok=damage_mm_trial:check_book(C,M,Plan,Os),
    {Snap,Os,M}.

trial_watch(C,A,K,Path,J,Plan,Guard,End) ->
    ok=Guard(),
    case erlang:monotonic_time(millisecond)<End of
        false -> ok;
        true ->
            {_,_,M}=trial_view(C,A,K,J,Plan),
            Next=evidence(J,M,Plan),save_changed(Path,J,Next),
            Left=max(0,End-erlang:monotonic_time(millisecond)),
            receive stop_pair -> error(operator_stop)
            after min(3000,Left) ->
                case Left=<3000 of
                    true -> ok;
                    false -> trial_watch(C,A,K,Path,Next,Plan,Guard,End)
                end
            end
    end.

%% The private active list and public feed may update at different times.
%% Record the first observation of each independently of the final cleanup.
evidence(J,M,#{quotes:=[Buy,Sell]}) ->
    Now=erlang:system_time(millisecond),
    Confirmed=case maps:get(pair_verified_ms,J) of
        undefined -> J#{pair_verified_ms=>Now};
        _ -> J
    end,
    Shown=fun(#{price:=P,quantity:=Q},Side) ->
        lists:sum([Size||{Price,Size}<-maps:get(Side,M),Price=:=P])>=Q
    end,
    Visible=Shown(Buy,bids) andalso Shown(Sell,asks),
    Sample=Confirmed#{last_public_sample_ms=>Now,last_public_visible=>Visible},
    case maps:get(public_pair_seen_ms,J)=:=undefined andalso Visible of
        true -> Sample#{public_pair_seen_ms=>Now};
        false -> Sample
    end.

trial_cleanup(C,A,Path) ->
    try
        #{trial_open:=true}=J=journal(Path,C),
        K=A:credentials(), verify_uid(A:snapshot(K),C,J),
        %% A crash can fall between recording a 3130 receipt and archiving
        %% it. Preserve the existing API trading lock on that restart path.
        Checked=case lists:any(fun(O) ->
            damage_mm_restriction:is_pair_refusal(maps:get(reason,maps:get(submission,O,#{}),none))
        end,maps:values(maps:get(orders,J))) of
            true -> damage_mm_restriction:resolve(<<"DAMAGEUSDT">>,J,A:active(K,<<"DAMAGEUSDT">>));
            false -> J
        end,
        save_changed(Path,J,Checked),
        Clean=cancel_all(A,K,Path,Checked),
        require_clear(Clean),
        %% A cancellation ACK or a row disappearing from 'active' alone is
        %% insufficient. Require terminal lookup AND no conflicting active row.
        Rows=maps:values(maps:get(trial_orders,Clean)),
        case lists:any(fun(O)->lists:any(fun(T)->selectors_match(T,O) end,Rows) end,
                       A:active(K,<<"DAMAGEUSDT">>)) of
            true -> error(trial_order_still_active);
            false -> ok
        end,
        save(Path,maps:remove(trial_open,Clean)),
        {ok,#{state=>paused,cleanup=>confirmed,active_orders=>0,
              last_submission=>maps:get(last_submission,Clean,not_recorded)}}
    catch Class:R:Stack ->
        {error,#{reason=>damage_mm_coinstore:safe_exception(Class,R,Stack),
                 cleanup=>pending,pending_orders=>pending_orders(Path,C),
                 last_submission=>last_submission(Path,C)}}
    end.

%% If the POST reply was lost, an exact active client ID and the original
%% terms can recover the venue ID. Never adopt by prefix or economic fields.
%% Handling each order separately leaves the other leg cancellable if a
%% lookup fails or two rows claim the same client ID.
verify_cancel(A,K,#{trial_open:=true}=J,Id) ->
    Old=maps:get(Id,maps:get(orders,J)),
    case maps:is_key(order_id,Old) of
        true -> refresh(A,K,J,Id);
        false ->
            Active=A:active(K,<<"DAMAGEUSDT">>),
            case [O || O<-Active,maps:get(client_id,O)=:=Id] of
                [] -> refresh(A,K,J,Id);
                [O] -> store_observation(J,Old,observed(Old,O,active_list));
                _ -> error(ambiguous_order_lookup)
            end
    end;
verify_cancel(A,K,J,Id) -> refresh(A,K,J,Id).
