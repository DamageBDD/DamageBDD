%% Apache-2.0. Explicit operator risk acceptance, NOT exchange reconciliation.
%% Shell-only. No HTTP endpoint, order POST, cancellation, wallet or config writes.
%% Network checks run in a worker; journal commit runs in the owning gen_server.
-module(damage_mm_recovery).
-export([review_1101/1,resolve_1101/2,review/3, quarantine/2, prepare/6, commit/4, summary/1,
         guard/4, reserve/2, has_quarantine/1, validate_journal/1]).
-ifdef(TEST).
-export([review_hash/4, validate_intent/4, apply_plan/2, candidate/2]).
-endif.
-import(damage_mm_math,[dec/1,fmt/1,mul/2]).
-define(SYMBOL, <<"BTCUSDT">>).
-define(REVIEW_TTL_MS, 600000).
-define(MIN_AGE_MS, 3600000).

review(Symbol0, ClientId, Options) when is_map(Options) ->
    api(fun() ->
        Symbol=damage_mm_math:symbol(Symbol0),
        need(Symbol=:=?SYMBOL,btc_replenisher_only),
        need(maps:keys(maps:without([hold_btc],Options))=:=[],invalid_recovery_options),
        Hold=dec(maps:get(hold_btc,Options)),
        need(Hold>0,invalid_recovery_hold),
        call(Symbol,review,#{client_id=>ClientId,hold=>Hold,
                            reviewed_ms=>erlang:system_time(millisecond)})
    end).

%% Review is returned by review/3. The worker revalidates every authoritative
%% field and the hash. Changing a displayed field does not grant authority.
quarantine(Review, Decision) when is_map(Review), is_map(Decision) ->
    api(fun() ->
        need(maps:keys(maps:without([accept_unknown_outcome,note],Decision))=:=[],
             invalid_recovery_decision),
        need(maps:get(accept_unknown_outcome,Decision,false)=:=true,
             explicit_unknown_outcome_acceptance_required),
        Note=maps:get(note,Decision,<<>>),
        need(is_binary(Note) andalso byte_size(Note)>=10 andalso byte_size(Note)=<512,
             recovery_note_required),
        Symbol=damage_mm_math:symbol(maps:get(symbol,Review)),
        need(Symbol=:=?SYMBOL,btc_replenisher_only),
        call(Symbol,quarantine,#{client_id=>maps:get(client_id,Review),
            hold=>dec(maps:get(hold_btc,Review)),
            reviewed_ms=>maps:get(reviewed_ms,Review),
            review_hash=>maps:get(review_hash,Review),note=>Note,
            accept_unknown_outcome=>true})
    end).

call(Symbol,Action,Request) ->
    case damage_mm:where(Symbol) of
        P when is_pid(P) -> gen_server:call(P,{operator_recovery,Action,Request},100000);
        _ -> {error,recovery_worker_not_running}
    end.
api(F) ->
    try F() catch
        error:R when is_atom(R) -> {error,R};
        Class:_ -> {error,{recovery_failed,Class}}
    end.
need(true,_) -> ok;
need(false,R) -> error(R).

%% Called only by the owning worker's read-only recovery task. A timeout here
%% cannot submit an order or modify the journal. TEST adapters never use keys.
prepare(Action,C,A,Path,Request,Now) when Action=:=review_1101; Action=:=resolve_1101 ->
    api(fun()->check_quantity(Action,C,A,Path,Request,Now) end);
prepare(Action,C,A,Path,Request,Now) -> api(fun() ->
    need(lists:member(Action,[review,quarantine]),invalid_recovery_action),
    need(maps:get(enabled,C)=:=false,recovery_requires_pause),
    need(maps:get(strategy,C)=:=replenish_usdt,btc_replenisher_only),
    J=damage_mm_cycle:journal(Path,C),
    need(maps:get(uid,J)=:=maps:get(expected_uid,C),exchange_account_identity_changed),
    Id=maps:get(client_id,Request), Hold=maps:get(hold,Request),
    Existing=maps:get(operator_quarantines,J,#{}),
    case {Action,maps:find(Id,Existing)} of
        {quarantine,{ok,Prior}} ->
            need(maps:get(accept_unknown_outcome,Request,false)=:=true,
                 explicit_unknown_outcome_acceptance_required),
            need(maps:get(review_hash,Prior)=:=maps:get(review_hash,Request),
                 recovery_decision_conflict),
            {ok,#{kind=>already_quarantined,summary=>summary(J)}};
        _ ->
            Orders=maps:get(orders,J),
            need(map_size(Orders)=:=1,recovery_requires_single_legacy_intent),
            O=maps:get(Id,Orders),
            validate_intent(O,C,J,Now),
            need(is_integer(Hold) andalso Hold>=maps:get(quantity,O),invalid_recovery_hold),
            need(map_size(Existing)<8,recovery_quarantine_limit),
            Reviewed=maps:get(reviewed_ms,Request),
            need(is_integer(Reviewed) andalso Now>=Reviewed andalso
                 Now-Reviewed=< ?REVIEW_TTL_MS,recovery_review_expired),
            Hash=review_hash(C,J,O,#{hold=>Hold,reviewed_ms=>Reviewed}),
            case Action of
                quarantine ->
                    need(maps:get(accept_unknown_outcome,Request,false)=:=true,
                         explicit_unknown_outcome_acceptance_required),
                    need(Hash=:=maps:get(review_hash,Request),recovery_review_changed);
                review -> ok
            end,
            Creds=A:credentials(), Snapshot=A:snapshot(Creds),
            Uid=maps:get(uid,Snapshot),
            need(Uid=:=maps:get(expected_uid,C) andalso Uid=:=maps:get(uid,J),
                 exchange_account_identity_changed),
            Active=A:active(Creds,?SYMBOL),
            need(is_list(Active),invalid_active_orders),
            need(not lists:any(fun(X)->candidate(O,X) end,Active),
                 recovery_exchange_candidate_exists),
            Found=lookup(A,Creds,O),
            need(Found=:=unknown,recovery_order_now_identifiable),
            %% Current fee metadata is a sizing check, not proof of past fees.
            Market=A:market(Creds,?SYMBOL),
            ok=damage_mm_plan:fresh(Market,C),
            Rules=maps:get(rules,Market),
            Fee=maps:get(fee,Rules)+maps:get(fee_buffer_bps,C)*damage_mm_math:scale() div 10000,
            MinHold=maps:get(quantity,O)+mul(maps:get(quantity,O),Fee),
            need(Hold>=MinHold,recovery_hold_below_fee_buffer),
            Public=#{mode=>review_only,symbol=>?SYMBOL,client_id=>Id,
                exchange_uid=>Uid,quantity_btc=>fmt(maps:get(quantity,O)),
                price_usdt=>fmt(maps:get(price,O)),hold_btc=>fmt(Hold),
                minimum_hold_btc=>fmt(MinHold),reviewed_ms=>Reviewed,review_hash=>Hash,
                expires_ms=>Reviewed+?REVIEW_TTL_MS,
                outcome=>unknown,original_order_may_execute=>true,
                does_not_cancel_exchange_order=>true,
                submission_caps_retained=>true,new_trading_enabled=>false,
                other_active_orders=>length(Active)},
            case Action of
                review -> {ok,Public};
                quarantine ->
                    {ok,#{kind=>commit,public=>Public,intent=>O,journal=>J,
                          config=>C,checked_ms=>Now,note=>maps:get(note,Request),
                          observed_active_ids=>[maps:with([order_id,client_id,symbol],X)||X<-Active]}}
            end
    end
end).

validate_intent(O,C,J,Now) ->
    need(maps:get(enabled,C)=:=false,recovery_requires_pause),
    need(maps:get(strategy,C)=:=replenish_usdt,btc_replenisher_only),
    need(maps:get(symbol,O)=:=?SYMBOL andalso maps:get(side,O)=:= <<"SELL">>,
         recovery_requires_btc_sell),
    need(damage_mm_plan:owns(O,?SYMBOL),recovery_foreign_order),
    need(maps:get(status,O)=:=unknown andalso maps:get(phase,O)=:=cancel_pending,
         recovery_requires_unknown_cleanup),
    need(maps:get(lookup_state,O,undefined)=:=not_found,recovery_requires_missing_lookup),
    need(maps:get(order_id,O,undefined)=:=undefined,recovery_known_order_id),
    need(maps:get(submission,O,not_recorded)=:=not_recorded,recovery_has_submission_receipt),
    need(maps:get(filled,O,0)=:=0,recovery_has_recorded_fills),
    need(is_integer(maps:get(quantity,O)) andalso maps:get(quantity,O)>0,
         invalid_recovery_quantity),
    Created=maps:get(created_ms,O),
    need(is_integer(Created) andalso Now-Created>= ?MIN_AGE_MS,recovery_intent_too_recent),
    need(is_binary(maps:get(uid,J)) andalso maps:get(uid,J)=:=maps:get(expected_uid,C),
         exchange_account_identity_changed),
    %% Do not invent or forgive spending charges on a corrupt/partial ledger.
    Treasury=maps:get(treasury_state,J),
    need(maps:get(lifetime_btc,Treasury)>=maps:get(quantity,O),recovery_missing_spending_charge),
    ok.

review_hash(C,J,O,Options) ->
    %% Lookup timestamps/phase bookkeeping can change between preview and
    %% approval; identities, intent economics, counters and policy cannot.
    Stable=maps:without([last_lookup_ms,lookup_state,phase],O),
    hash({mm_operator_quarantine_v1,C,maps:get(uid,J),Stable,
          maps:without([orders],J),Options}).
hash(T) -> damage_mm_math:hex(crypto:hash(sha256,term_to_binary(T,[deterministic]))).

%% Synchronous LOCAL commit in damage_mm's mailbox: no cycle is writing J.
%% On disk config is checked again; this does not enable/configure any worker.
commit(<<"DAMAGEUSDT">>=S,C,Path,#{kind:=quantity_refusal}=Plan) ->
    api(fun()->
        need(not maps:get(enabled,C),recovery_requires_pause),
        need(C=:=maps:get(config,Plan) andalso C=:=damage_mm_config:load(S),
             recovery_policy_changed),
        J=damage_mm_cycle:journal(Path,C),
        need(J=:=maps:get(journal,Plan),recovery_journal_changed),
        Age=erlang:system_time(millisecond)-maps:get(checked_ms,Plan),
        need(Age>=0 andalso Age=<90000,recovery_review_expired),
        Id=maps:get(client_id,Plan), O=quantity_intent(J,Id,C),
        Archive=maps:get(quantity_refusals,J,#{}),
        need(is_map(Archive) andalso map_size(Archive)<128 andalso
             not maps:is_key(Id,Archive),rejection_archive_conflict_or_limit),
        R=maps:get(submission,O),
        Corrected=R#{outcome=>rejected,previous_outcome=>unknown,
                      classification=>operator_confirmed_quantity_refusal,
                      resolved_ms=>erlang:system_time(millisecond)},
        Entry=#{original_intent=>O,exchange_uid=>maps:get(uid,J),submission=>Corrected},
        New=J#{orders=>#{},last_submission=>Corrected,quantity_refusals=>Archive#{Id=>Entry}},
        ok=damage_mm_disk:write(Path,New),
        {ok,#{state=>paused,cleanup=>confirmed,active_orders=>0,last_submission=>Corrected}}
    end);
commit(Symbol,C,Path,Plan) -> api(fun() ->
    need(Symbol=:=?SYMBOL,btc_replenisher_only),
    need(maps:get(enabled,C)=:=false,recovery_requires_pause),
    need(C=:=damage_mm_config:load(Symbol),recovery_policy_changed),
    case maps:get(kind,Plan) of
        already_quarantined -> {ok,maps:get(summary,Plan)};
        commit ->
            need(C=:=maps:get(config,Plan),recovery_policy_changed),
            J=damage_mm_cycle:journal(Path,C),
            need(J=:=maps:get(journal,Plan),recovery_journal_changed),
            Now=erlang:system_time(millisecond),
            need(Now>=maps:get(checked_ms,Plan) andalso Now-maps:get(checked_ms,Plan)=<90000,
                 recovery_observation_expired),
            Public=maps:get(public,Plan),
            need(Now=<maps:get(expires_ms,Public),recovery_review_expired),
            New=apply_plan(J,Plan),
            ok=validate_journal(New),
            %% Back up the complete pre-decision journal before atomic replacement.
            Token=maps:get(review_hash,maps:get(public,Plan)),
            Backup=unicode:characters_to_list(Path)++".quarantine-"++binary_to_list(Token)++".bak",
            ok=damage_mm_disk:write(Backup,J),
            ok=damage_mm_disk:write(Path,New),
            {ok,(summary(New))#{backup_path=>unicode:characters_to_binary(Backup)}}
    end
end).

apply_plan(J,Plan) ->
    O=maps:get(intent,Plan), Id=maps:get(client_id,O), P=maps:get(public,Plan),
    Entry=#{original_intent=>O,exchange_uid=>maps:get(uid,J),
        decision=>operator_accepted_unknown_outcome,outcome=>unknown,
        hold=>dec(maps:get(hold_btc,P)),review_hash=>maps:get(review_hash,P),
        decided_ms=>erlang:system_time(millisecond),note=>maps:get(note,Plan),
        observed_active_ids=>maps:get(observed_active_ids,Plan)},
    Q=maps:get(operator_quarantines,J,#{}),
    need(not maps:is_key(Id,Q),recovery_already_quarantined),
    %% Preserve ALL counters, receipts and the complete original unknown intent.
    J#{version=>max(2,maps:get(version,J)),orders=>maps:remove(Id,maps:get(orders,J)),
       operator_quarantines=>Q#{Id=>Entry}}.

validate_journal(J) ->
    Q=maps:get(operator_quarantines,J,#{}),
    need(is_map(Q) andalso map_size(Q)=<8,invalid_operator_quarantine),
    case maps:get(version,J) of
        1 -> need(map_size(Q)=:=0,quarantine_requires_journal_v2);
        2 -> need(map_size(Q)>0,invalid_operator_quarantine);
        3 -> ok; %% The API rejection journal validates its independent archive/gate.
        _ -> error(unsupported_market_maker_journal)
    end,
    lists:foreach(fun({Id,E}) ->
        O=maps:get(original_intent,E), H=maps:get(hold,E),
        need(Id=:=maps:get(client_id,O) andalso damage_mm_plan:owns(O,?SYMBOL),
             invalid_operator_quarantine),
        need(maps:get(symbol,O)=:=?SYMBOL andalso maps:get(side,O)=:= <<"SELL">> andalso
             maps:get(status,O)=:=unknown andalso maps:get(filled,O,0)=:=0,
             invalid_operator_quarantine),
        need(maps:get(exchange_uid,E)=:=maps:get(uid,J) andalso
             maps:get(decision,E)=:=operator_accepted_unknown_outcome andalso
             maps:get(outcome,E)=:=unknown,invalid_operator_quarantine),
        need(is_integer(H) andalso H>=maps:get(quantity,O) andalso H>0,
             invalid_operator_quarantine),
        need(not maps:is_key(Id,maps:get(orders,J)),duplicate_quarantined_order)
    end,maps:to_list(Q)),ok.

has_quarantine(J) -> map_size(maps:get(operator_quarantines,J,#{}))>0.
summary(J) ->
    Q=maps:get(operator_quarantines,J,#{}),
    case map_size(Q) of
        0 -> #{};
        _ -> #{warning=>operator_accepted_unknown_order_risk,
            quarantined_order_count=>map_size(Q),
            quarantined_btc_hold=>fmt(hold(J)),
            quarantined_orders=>[
                #{client_id=>Id,symbol=>?SYMBOL,outcome=>unknown,
                  hold_btc=>fmt(maps:get(hold,E)),decision=>maps:get(decision,E),
                  decided_ms=>maps:get(decided_ms,E)} || {Id,E}<-lists:sort(maps:to_list(Q))]}
    end.
hold(J) -> lists:sum([maps:get(hold,E)||E<-maps:values(maps:get(operator_quarantines,J,#{}))]).
reserve(Snapshot,J) ->
    H=hold(J),
    case H of
        0 -> Snapshot;
        _ ->
            Bals=maps:get(balances,Snapshot),
            B=maps:get(<<"BTC">>,Bals,#{available=>0,frozen=>0}),
            Snapshot#{balances=>Bals#{<<"BTC">>=>B#{available=>max(0,maps:get(available,B)-H)}},
                      operator_quarantine_hold_btc=>H}
    end.

%% Before quoting and again before every POST, stop if new venue evidence
%% appears. An economic match blocks review; it NEVER adopts/cancels that row.
%% A continued missing result does not resolve or release a quarantine hold.
guard(A,Creds,J,Active) ->
    lists:foreach(fun(E) ->
        O=maps:get(original_intent,E),
        need(not lists:any(fun(X)->candidate(O,X) end,Active),recovery_order_reappeared),
        need(lookup(A,Creds,O)=:=unknown,recovery_order_reappeared)
    end,maps:values(maps:get(operator_quarantines,J,#{}))),ok.
lookup(A,Creds,O) ->
    case erlang:function_exported(A,lookup,2) of
        true -> A:lookup(Creds,O);
        false -> A:order(Creds,maps:get(client_id,O))
    end.
candidate(O,X) ->
    maps:get(client_id,O)=:=maps:get(client_id,X,undefined) orelse
    lists:all(fun(K) -> maps:get(K,O)=:=maps:get(K,X,undefined) end,
              [symbol,side,price,quantity]).

%% Narrow operator repair. Never generalize a code or missing lookup to rejection.
review_1101(Id) ->
    api(fun()->call(<<"DAMAGEUSDT">>,review_1101,#{client_id=>Id}) end).
resolve_1101(Id,confirmed_no_execution) ->
    api(fun()->call(<<"DAMAGEUSDT">>,resolve_1101,#{client_id=>Id,
        decision=>confirmed_no_execution}) end);
resolve_1101(_,_) -> {error,explicit_confirmation_required}.

quantity_intent(J,Id,C) ->
    S= <<"DAMAGEUSDT">>,
    need(not maps:get(enabled,C),recovery_requires_pause),
    need(maps:get(strategy,C)=:=market_making,invalid_recovery_strategy),
    need(is_binary(maps:get(uid,J)) andalso maps:get(uid,J)=:=maps:get(expected_uid,C),
         exchange_account_identity_changed),
    Orders=maps:get(orders,J),
    need(map_size(Orders)=:=1 andalso maps:is_key(Id,Orders),recovery_requires_single_legacy_intent),
    O=maps:get(Id,Orders),
    need(damage_mm_plan:owns(O,S) andalso maps:get(client_id,O)=:=Id,
         rejection_receipt_identity_mismatch),
    R=maps:get(submission,O,undefined),
    case R of
        #{symbol:=S,client_id:=Id,outcome:=unknown,recorded_ms:=T,
          reason:={exchange_rejected,<<"1101">>,#{http_status:=200,method:=post,
             endpoint:= <<"/api/trade/order/place">>,message:= <<"Insufficient quantity available">>}}} ->
            Created=maps:get(created_ms,O,undefined),
            need(is_integer(Created) andalso Created>0 andalso is_integer(T) andalso
                 T>=Created andalso T=<erlang:system_time(millisecond),rejection_receipt_invalid_timestamp);
        _ -> error(exact_quantity_receipt_required)
    end,
    need(maps:get(last_submission,J,undefined)=:=R andalso
         maps:get(status,O,undefined)=:=unknown andalso maps:get(phase,O,undefined)=:=cancel_pending
         andalso maps:get(lookup_state,O,undefined)=:=not_found andalso
         maps:get(filled,O,0)=:=0 andalso maps:get(order_id,O,undefined)=:=undefined
         andalso maps:get(order_id,R,undefined)=:=undefined andalso
         not maps:is_key(exchange_client_id,O) andalso not maps:is_key(identity_match,O)
         andalso not maps:is_key(remaining,O),rejection_receipt_conflicts_with_order_evidence),
    O.

check_quantity(Action,C,A,Path,Request,Now) ->
    S= <<"DAMAGEUSDT">>, Id=maps:get(client_id,Request),
    J=damage_mm_cycle:journal(Path,C), O=quantity_intent(J,Id,C),
    Creds=A:credentials(), Snap=A:snapshot(Creds),
    need(maps:get(uid,Snap)=:=maps:get(uid,J),exchange_account_identity_changed),
    Active=A:active(Creds,S),
    need(is_list(Active) andalso not lists:any(fun(X)->candidate(O,X) orelse
           damage_mm_plan:owns(X,S) end,Active),recovery_exchange_candidate_exists),
    need(lookup(A,Creds,O)=:=unknown,recovery_order_now_identifiable),
    case Action of
        review_1101 ->
            {ok,#{mode=>review_only,client_id=>Id,side=>maps:get(side,O),
                  price=>fmt(maps:get(price,O)),quantity=>fmt(maps:get(quantity,O)),
                  receipt=>maps:get(submission,O),other_active_orders=>length(Active)}};
        resolve_1101 ->
            need(maps:get(decision,Request,undefined)=:=confirmed_no_execution,
                 explicit_confirmation_required),
            {ok,#{kind=>quantity_refusal,config=>C,journal=>J,client_id=>Id,checked_ms=>Now}}
    end.
