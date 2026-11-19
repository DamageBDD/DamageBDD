%% Apache-2.0. Single-writer reconciliation, durable intents, no blind order retries.
-module(damage_mm_cycle).
-export([run/5, journal/2, safe_reason/1]).
-ifdef(TEST).
-export([associate_active/2, submit_once/5, pending_orders/2]).
-endif.
-import(damage_mm_math,[dec/1, mul/2, cost/3]).

journal(Path, C) ->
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
        Final=journal(Path,C),
        maps:merge(damage_mm_recovery:summary(Final),damage_mm_restriction:summary(Final))
    catch _:_ -> #{} end,
    {Outcome,maps:merge(Info,Risk)}.

run_cycle(S, C, A, Path, Guard) ->
    try
        J = journal(Path,C),
        case {maps:get(enabled,C),map_size(maps:get(orders,J)),
              damage_mm_restriction:denied(J)} of
            {false,0,_} ->
                {ok, #{state=>paused, active_orders=>0,cleanup=>confirmed,
                       last_submission=>maps:get(last_submission,J,not_recorded)}};
            {true,0,true} ->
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
    J1=adopt(S,Active,Checked), save(Path,J1),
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
                    Age=erlang:system_time(millisecond)-maps:get(last_quote_ms,J2),
                    SamePolicy=maps:get(policy_hash,J2)=:=policy_hash(C),
                    Keep=SamePolicy andalso Owned=/=[] andalso Age>=0 andalso
                        Age<maps:get(quote_lifetime_ms,C) andalso
                        damage_mm_plan:compatible(Owned,maps:get(quotes,Preview),maps:get(reprice_bps,C)),
                    case Keep of
                        true -> {ok,#{state=>damage_mm_funding:result_state(C,Preview,length(Owned)),active_orders=>length(Owned),reference=>damage_mm_math:fmt(Ref),
                                      funding=>maps:get(funding,Preview),skipped=>maps:get(skipped,Preview)}};
                        false ->
                            J3=cancel_all(A,Creds,Path,J2), require_clear(J3),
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
    false=lists:any(fun(O)->damage_mm_plan:owns(O,S) end,Active),
    M=read_stage(market,fun()->A:market(Creds,S) end),
    Plan=damage_mm_plan:quotes(S,M,damage_mm_funding:context(C,Snapshot,J0),Active,C),
    Ref=maps:get(reference,Plan), check_reference(Ref,C,J0),
    J1=roll_day(damage_mm_funding:observe(C,Snapshot,J0)),
    {J2,FinalPlan}=place_all(maps:get(quotes,Plan),Ref,S,C,A,Creds,Path,J1,Guard,Plan),
    FinalRef=maps:get(reference,FinalPlan),
    J3=J2#{last_quote_ms=>erlang:system_time(millisecond),last_reference=>FinalRef,
           policy_hash=>policy_hash(C)}, save(Path,J3),
    Count=map_size(maps:get(orders,J3)),
    {ok,#{state=>damage_mm_funding:result_state(C,FinalPlan,Count),
          active_orders=>Count, reference=>damage_mm_math:fmt(FinalRef),
          daily_submitted_usdt=>damage_mm_math:fmt(maps:get(submitted,J3)),
          funding=>maps:get(funding,FinalPlan),skipped=>maps:get(skipped,FinalPlan)}}.

place_all([],_,_,_,_,_,_,J,_,Plan) -> {J,Plan};
place_all([Proposed|Rest],Ref,S,C,A,Creds,Path,J0,Guard,Plan0) ->
    ok=Guard(),
    Snapshot=read_stage(balances,fun()->A:snapshot(Creds) end), verify_uid(Snapshot,C,J0),
    RawActive=read_stage(active_orders,fun()->A:active(Creds,S) end),
    ok=damage_mm_recovery:guard(A,Creds,J0,RawActive),
    Active=associate_active(RawActive,J0), M=read_stage(market,fun()->A:market(Creds,S) end),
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
            {roll_day(damage_mm_funding:observe(C,Snapshot,J0)),FreshPlan};
        {submit,Q,UpdatedPlan} ->
            Plan=case UpdatedPlan of unchanged->Plan0; _->UpdatedPlan end,
            ok=damage_mm_plan:affordable(Q,M,Snapshot,{Known,C}),
            ok=damage_mm_funding:before_submit(Q,C,J0,Snapshot,M),
            %% Recheck pause/config authorization after potentially slow reads.
            ok=Guard(),
            submit_planned(Q,Rest,Ref,S,C,A,Creds,Path,J0,Guard,M,Plan)
    end.

submit_planned(Q,Rest,Ref,S,C,A,Creds,Path,J0,Guard,M,Plan) ->
    J=roll_day(J0), N=mul(maps:get(price,Q),maps:get(quantity,Q)),
    case maps:get(submitted,J)+N=<dec(maps:get(max_daily_submitted_usdt,C)) of
        true->ok; false->error(daily_submission_limit)
    end,
    Id=damage_mm_plan:new_id(S),
    Intent=Q#{client_id=>Id,status=>unknown,phase=>place_pending,
              created_ms=>erlang:system_time(millisecond),filled=>0},
    Charged=damage_mm_funding:record_submit(Q,C,M,J),
    Pending=Charged#{orders=>(maps:get(orders,Charged))#{Id=>Intent},submitted=>maps:get(submitted,J)+N},
    %% The disk sync and rename MUST complete before the POST is sent.
    save(Path,Pending),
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
                    {ok,Old} -> put_order(Acc,observed(Old,O,active_list))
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
                    put_order(J,observed(Old,O,active_list));
                [] -> put_order(J,Old#{status=>unknown,lookup_state=>not_found,
                                      last_lookup_ms=>erlang:system_time(millisecond)});
                _ -> error(ambiguous_order_lookup)
            end;
        O when is_map(O) ->
            Updated=observed(Old,O,order_info),
            case damage_mm_plan:terminal(Updated) of
                true->remove_order(J,Id);
                false->put_order(J,Updated)
            end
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
        case try {ok,refresh(A,C,Acc,Id)} catch _:_ -> verification_failed end of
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
roll_day(J) ->
    Today=day(), Prev=maps:get(day,J),
    if Today>Prev -> J#{day=>Today,submitted=>0};
       Today=:=Prev -> J;
       true -> error(clock_moved_backwards)
    end.
day() -> {D,_}=calendar:universal_time(),calendar:date_to_gregorian_days(D).
put_order(J,O) -> J#{orders=>(maps:get(orders,J))#{maps:get(client_id,O)=>O}}.
remove_order(J,Id) -> J#{orders=>maps:remove(Id,maps:get(orders,J))}.
save(Path,J) -> damage_mm_disk:write(Path,J).
read_stage(Stage,F) -> damage_mm_coinstore:checked(Stage,F).
%% Keep the adapter's endpoint/status/redacted message; never return raw exceptions.
safe_reason(R) -> damage_mm_coinstore:safe_error(R).
