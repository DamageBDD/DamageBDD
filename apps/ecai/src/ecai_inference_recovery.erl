%% Bounded owner-authorized inference recovery. This worker never deletes a
%% receipt, assumes that age proves remote cancellation, or overwrites settings
%% changed by another operator. Its private checkpoint completes temporary
%% admission changes after a worker/node restart, even after grant revocation.
-module(ecai_inference_recovery).
-export([run/2, reconcile/0]).
-ifdef(TEST).
-export([run_with/3, reconcile_with/1]).
-endif.

-define(TAB, ecai_inference_recovery_dets).

run(Grant, WorkflowId) -> run_with(Grant, WorkflowId, adapters()).
reconcile() -> reconcile_with(adapters()).

run_with(Grant, WorkflowId, A) ->
    locked(A, fun(Tab) ->
        case guarded(fun() -> reconcile_pending(Tab, A) end) of
            {ok, _} ->
                Result = guarded(fun() -> recover(Grant, WorkflowId, Tab, A) end),
                %% Restoration is cleanup of the already authorized temporary
                %% drain, not a fresh authorization to send inference requests.
                case guarded(fun() -> reconcile_pending(Tab, A) end) of
                    {ok, _} -> Result;
                    {error, Why} -> {error, {restoration_required, Why}}
                end;
            {error, Why} -> {error, {restoration_required, Why}}
        end
    end).

reconcile_with(A) -> locked(A, fun(Tab) ->
    guarded(fun() -> reconcile_pending(Tab, A) end)
end).

locked(A, Fun) ->
    Lock = {{?MODULE, node()}, self()},
    case global:set_lock(Lock, [node()], 0) of
        false -> {error, recovery_in_progress};
        true ->
            try
                Root = invoke(state_dir, [], A),
                File = filename:join(Root, "recovery.dets"),
                ok = filelib:ensure_dir(File),
                ok = file:change_mode(Root, 8#700),
                case dets:open_file(?TAB, [{file, File}, {type, set}, {auto_save, 5000}]) of
                    {ok, Tab} ->
                        try
                            ok = file:change_mode(File, 8#600),
                            Fun(Tab)
                        after dets:close(Tab) end;
                    {error, Why} -> {error, {recovery_store_unavailable, tag(Why)}}
                end
            catch Class:CrashWhy -> {error, {recovery_exception, Class, tag(CrashWhy)}}
            after global:del_lock(Lock, [node()]) end
    end.

recover(Grant, WorkflowId, Tab, A) when is_map(Grant), is_binary(WorkflowId),
                                         byte_size(WorkflowId) > 0 ->
    Config = config(Grant),
    case maps:get(enabled, Config) of
        false -> {ok, summary([], 0, #{})};
        true ->
            {Candidates, Seen, Filtered} = discover(Tab, Config, A),
            {Uncertain, Orphans} = lists:partition(fun(R) ->
                maps:get(status, R) =:= uncertain
            end, Candidates),
            UncertainResults = [process_receipt(R, Grant, WorkflowId, Tab, A) || R <- Uncertain],
            {Plans, PreflightResults} = lists:foldl(fun(R, {Ps, Rs}) ->
                case prepare(R, Grant, WorkflowId, Tab, A) of
                    {ok, Plan} -> {[Plan | Ps], Rs};
                    {skip, Why} -> {Ps, [result(R, skipped, Why) | Rs]};
                    {blocked, Why} -> {Ps, [result(R, blocked, Why) | Rs]}
                end
            end, {[], []}, Orphans),
            OrphanResults = case Plans of
                [] -> [];
                _ ->
                    drain(Grant, WorkflowId, Config, Tab, A),
                    [perform(P, Grant, Tab, A) || P <- lists:reverse(Plans)]
            end,
            {ok, summary(UncertainResults ++ lists:reverse(PreflightResults) ++ OrphanResults, Seen, Filtered)}
    end;
recover(_, _, _, _) -> fail(invalid_recovery_request).

config(Grant) ->
    R = maps:get(recovery, Grant, #{}),
    Actions = maps:get(actions, Grant, #{}),
    Enabled = maps:get(enabled, R, false),
    require(is_boolean(Enabled), invalid_recovery_config),
    Nodes = maps:get(provider_nodes, R, []),
    require(is_list(Nodes) andalso length(Nodes) =< 64 andalso
            lists:all(fun(N) -> is_binary(N) andalso byte_size(N) > 0 end, Nodes),
            invalid_recovery_provider_scope),
    require(not Enabled orelse (Nodes =/= [] andalso
        maps:get(inference_retry, Actions, false) =:= true andalso
        maps:get(accept_duplicate_inference_cost, R, false) =:= true),
        recovery_not_authorized),
    Drain = maps:get(drain_orphans, R, false),
    require(is_boolean(Drain), invalid_recovery_config),
    require(not Drain orelse maps:get(inference_drain, Actions, false) =:= true,
            drain_not_authorized),
    #{enabled => Enabled, provider_nodes => Nodes, drain_orphans => Drain,
      max_per_run => bounded(R, max_per_run, 10, 1, 100),
      max_scan_per_run => bounded(R, max_scan_per_run, 1000, 1, 10000),
      max_attempts_per_receipt => bounded(R, max_attempts_per_receipt, 2, 1, 10),
      min_retry_age_ms => bounded(R, min_retry_age_ms, 60000, 0, 86400000),
      drain_timeout_ms => bounded(R, drain_timeout_ms, 900000, 1000, 3600000),
      poll_interval_ms => bounded(R, poll_interval_ms, 1000, 100, 5000)}.

bounded(Map, Key, Default, Low, High) ->
    V = maps:get(Key, Map, Default),
    require(is_integer(V) andalso V >= Low andalso V =< High, {invalid_recovery_setting, Key}), V.

discover(Tab, Config, A) ->
    discover(Tab, Config, A, discovery_state(Tab), [], 0, false, #{}).

discovery_state(Tab) ->
    case dets:lookup(Tab, discovery_state) of
        [{_, #{cursor := _, pending := Pending} = State}] when is_list(Pending) ->
            require(length(Pending) =< 100 andalso lists:all(fun erlang:is_map/1,Pending),
                    invalid_discovery_checkpoint),
            State;
        [] ->
            %% Keep unconsumed checkpoint data. Legacy raw DETS cursors and
            %% opaque handles from a previous pool incarnation are rejected by
            %% the pool without dispatching to an old table PID; discover_next
            %% then restarts the scan after pending rows have been consumed.
            Cursor=case dets:lookup(Tab,discovery_cursor) of
                [{_,done}]->start;
                [{_,'$end_of_table'}]->start;
                [{_,Old}]->Old;
                []->start
            end,
            #{cursor=>Cursor,pending=>[]};
        _ -> fail(invalid_discovery_checkpoint)
    end.

discover(Tab, C, A, State, Found, Seen, Reset, Filtered) ->
    case length(Found) >= maps:get(max_per_run,C) orelse Seen >= maps:get(max_scan_per_run,C) of
        true -> discovery_done(Tab,State,Found,Seen,Filtered);
        false -> discover_next(Tab,C,A,State,Found,Seen,Reset,Filtered)
    end.

discover_next(Tab,C,A,#{pending:=[R|Rest]}=State,Found,Seen,Reset,Filtered) ->
    %% Pending rows are unconsumed page data, not prior eligibility decisions.
    %% Re-evaluate current scope, age and attempt limits on every invocation.
    {NextFound,NextFiltered}=case eligibility(R,C,invoke(now_ms,[],A)) of
        eligible ->
            Id=maps:get(request_id,R),
            case lists:any(fun(Previous)->maps:get(request_id,Previous)=:=Id end,Found) of
                true->{Found,increment(duplicate_receipt,Filtered)};
                false->{Found++[R],Filtered}
            end;
        Reason->{Found,increment(Reason,Filtered)}
    end,
    discover(Tab,C,A,State#{pending=>Rest},NextFound,Seen+1,Reset,NextFiltered);
discover_next(Tab,_C,_A,#{cursor:=done,pending:=[]}=State,Found,Seen,_Reset,Filtered) ->
    discovery_done(Tab,State,Found,Seen,Filtered);
discover_next(Tab,C,A,#{cursor:=Cursor,pending:=[]},Found,Seen,Reset,Filtered) ->
    Limit=min(maps:get(max_per_run,C)-length(Found),maps:get(max_scan_per_run,C)-Seen),
    Query=#{limit=>Limit,statuses=>[uncertain,sent,claimed],continuation=>Cursor},
    case invoke(list_receipts, [Query], A) of
        {ok, #{receipts := Rs, continuation := Next0}} when is_list(Rs) ->
            require(length(Rs)=<100 andalso lists:all(fun erlang:is_map/1,Rs),
                    invalid_receipt_discovery_response),
            Next=case Next0 of '$end_of_table'->done;_->Next0 end,
            %% DETS continuations retain their original page size even when
            %% this query requests fewer rows. Persist overflow WITH the next
            %% cursor, so no eligible row is lost at a run/scan boundary.
            State=#{cursor=>Next,pending=>Rs},
            save(Tab,discovery_state,State),
            Count=case Rs of []->Seen+1;_->Seen end,
            discover(Tab,C,A,State,Found,Count,Reset,Filtered);
        {error, invalid_or_expired_receipt_cursor} when Reset =:= false, Cursor =/= start ->
            State=#{cursor=>start,pending=>[]},
            save(Tab,discovery_state,State),
            discover(Tab,C,A,State,Found,Seen,true,Filtered);
        {error, Why} -> fail({receipt_discovery_failed, tag(Why)});
        _ -> fail(invalid_receipt_discovery_response)
    end.

discovery_done(Tab,State0,Found,Seen,Filtered) ->
    State=case State0 of #{cursor:=done,pending:=[]}->State0#{cursor=>start};_->State0 end,
    save(Tab,discovery_state,State),
    {Found,Seen,Filtered}.

eligibility(R, C, Now) ->
    Status = maps:get(status, R, undefined),
    Attempt = maps:get(attempt, R, 1),
    Owner = maps:get(owner_state, R, invalid),
    Checks = [{is_binary(maps:get(request_id,R,undefined)),invalid_receipt_id},
        {lists:member(Status,[uncertain,sent,claimed]),status_not_recoverable},
        {lists:member(maps:get(node_id,R,undefined),maps:get(provider_nodes,C)),provider_out_of_scope},
        {is_integer(Attempt) andalso Attempt>=1,invalid_attempt},
        {is_integer(Attempt) andalso Attempt<maps:get(max_attempts_per_receipt,C),attempt_limit},
        {Status=:=uncertain orelse maps:get(drain_orphans,C),orphan_drain_disabled},
        {Status=:=uncertain orelse Owner=/=alive,live_owner},
        {Status=:=uncertain orelse lists:member(Owner,[legacy,dead]),owner_unverified}],
    case [Why || {false,Why} <- Checks] of
        [Why|_] -> Why;
        [] -> age_eligibility(R,Now,maps:get(min_retry_age_ms,C))
    end.

age_eligibility(R, Now, MinAge) ->
    Stamp = case maps:get(status, R, undefined) of
        uncertain -> maps:get(uncertain_at, R, maps:get(sent_at, R, undefined));
        sent -> maps:get(sent_at, R, undefined);
        claimed -> maps:get(claimed_at, R, undefined);
        _ -> undefined
    end,
    try Now - calendar:rfc3339_to_system_time(binary_to_list(Stamp), [{unit, millisecond}]) >= MinAge of
        true -> eligible;
        false -> retry_cooldown
    catch _:_ -> invalid_timestamp end.

process_receipt(R, Grant, Workflow, Tab, A) ->
    case prepare(R, Grant, Workflow, Tab, A) of
        {ok, P} -> perform(P, Grant, Tab, A);
        {skip, Why} -> result(R, skipped, Why);
        {blocked, Why} -> result(R, blocked, Why)
    end.

prepare(R, Grant, Workflow, Tab, A) ->
    Id = maps:get(request_id, R), Attempt = maps:get(attempt, R, 1),
    case invoke(inspect, [Id], A) of
        {ok, Current} ->
            case same_attempt(R, Current) of
                false -> {skip, receipt_changed};
                true ->
                    GrantId = maps:get(id, Grant), Rev = maps:get(revision, Grant),
                    Key = {retry, GrantId, Rev, Id, Attempt},
                    Ctx = case dets:lookup(Tab, Key) of
                        [{_, #{context := Existing}}] -> Existing;
                        [] ->
                            New = #{action_id => digest({inference_retry, GrantId, Rev, Id, Attempt}),
                                workflow_id => Workflow, incident_id => Id,
                                node => atom_to_binary(node(), utf8),
                                provider_node => maps:get(node_id, R)},
                            save(Tab, Key, #{context => New, phase => planned}), New
                    end,
                    case invoke(policy_reserve, [GrantId, Rev, inference_retry, Ctx], A) of
                        {ok, Permit} ->
                            save(Tab, Key, #{context => Ctx, phase => reserved}),
                            journal(Ctx, #{event => inference_retry_reserved,
                                receipt_id => Id, attempt => Attempt,
                                grant_id => GrantId, grant_revision => Rev}, A),
                            {ok, #{receipt => Current, context => Ctx, key => Key, permit => Permit}};
                        {error, Why} ->
                            policy_denial(R,Ctx,Key,tag(Why),Tab,A),
                            {blocked, tag(Why)};
                        _ -> {blocked, invalid_policy_response}
                    end
            end;
        {error, not_found} -> {skip, receipt_missing};
        {error, Why} -> {blocked, tag(Why)};
        _ -> {blocked, invalid_receipt_response}
    end.

%% Record a policy denial once per receipt/attempt/reason/UTC day. Repeated
%% controller ticks must remain traceable without appending the same denial
%% every 30 seconds. This never reserves authority or changes a receipt.
policy_denial(R,Ctx,Key,Reason,Tab,A) ->
    Entry=#{reason=>Reason,day=>invoke(now_ms,[],A) div 86400000},
    DenialKey={policy_denial,Key},
    case dets:lookup(Tab,DenialKey) of
        [{_,Entry}] -> ok;
        _ ->
            journal(Ctx,#{event=>inference_retry_blocked,phase=>policy,
                receipt_id=>maps:get(request_id,R),attempt=>maps:get(attempt,R,1),
                reason=>Reason},A),
            save(Tab,DenialKey,Entry)
    end.

same_attempt(A, B) ->
    lists:all(fun(K) -> maps:get(K, A, undefined) =:= maps:get(K, B, undefined) end,
              [request_id, status, node_id]) andalso
        maps:get(attempt, A, 1) =:= maps:get(attempt, B, 1).

perform(#{receipt := R, context := Ctx, key := Key}, Grant, Tab, A) ->
    Id = maps:get(request_id, R), Attempt = maps:get(attempt, R, 1),
    GrantId = maps:get(id, Grant), Rev = maps:get(revision, Grant),
    case invoke(policy_check, [GrantId, Rev, inference_retry, Ctx], A) of
        {error, Why} -> result(R, blocked, tag(Why));
        {ok, _} ->
            journal(Ctx, #{event => inference_retry_intent, receipt_id => Id,
                attempt => Attempt, receipt_status => maps:get(status, R)}, A),
            save(Tab, Key, #{context => Ctx, phase => approval_intent}),
            allowed(invoke(policy_check, [GrantId, Rev, inference_retry, Ctx], A)),
            Function = case maps:get(status, R) of
                uncertain -> approve_uncertain;
                _ -> approve_orphaned
            end,
            Reply = invoke(Function, [Id, Attempt, accept_duplicate_inference_cost], A),
            case Reply of
                {ok, Updated} ->
                    save(Tab, Key, #{context => Ctx, phase => approved}),
                    journal(Ctx, #{event => inference_retry_approved, receipt_id => Id,
                        attempt => Attempt, next_attempt => maps:get(attempt, Updated)}, A),
                    result(R, approved, retry_approved);
                {error, Why} ->
                    journal(Ctx, #{event => inference_retry_blocked, receipt_id => Id,
                        attempt => Attempt, reason => tag(Why)}, A),
                    result(R, blocked, tag(Why));
                _ -> fail(ambiguous_retry_approval)
            end;
        _ -> fail(invalid_policy_response)
    end.

drain(Grant, Workflow, Config, Tab, A) ->
    Snap = invoke(settings, [], A),
    Original = normalized_config(maps:get(config, Snap)), Revision = maps:get(revision, Snap),
    Connections = maps:get(<<"connections">>, Original),
    Disabled = Original#{<<"connections">> => [N#{<<"enabled">> => false} || N <- Connections]},
    DrainContext = case Original =:= Disabled of
        true ->
            #{action_id => digest({already_drained, Workflow}), workflow_id => Workflow,
              incident_id => <<"inference-pool">>, node => atom_to_binary(node(), utf8)};
        false ->
            OpId = digest({node(), erlang:unique_integer([positive, monotonic]),
                           crypto:strong_rand_bytes(16)}),
            Actor = <<"autonomy:inference-drain:", OpId/binary>>,
            Ctx = #{action_id => OpId, workflow_id => Workflow,
                incident_id => <<"inference-pool">>, node => atom_to_binary(node(), utf8)},
            GrantId = maps:get(id, Grant), Rev = maps:get(revision, Grant),
            allowed(invoke(policy_reserve, [GrantId, Rev, inference_drain, Ctx], A)),
            Pending = #{context => Ctx, original => Original, disabled => Disabled,
                original_revision => Revision, actor => Actor, phase => planned},
            save(Tab, pending_drain, Pending),
            journal(Ctx, #{event => inference_drain_intent,
                settings_revision => Revision, grant_id => GrantId, grant_revision => Rev}, A),
            allowed(invoke(policy_check, [GrantId, Rev, inference_drain, Ctx], A)),
            case invoke(update_settings, [#{<<"revision">> => Revision, <<"config">> => Disabled}, Actor], A) of
                {ok, Updated} ->
                    require(maps:get(revision, Updated) =:= Revision + 1, unexpected_settings_revision),
                    save(Tab, pending_drain, Pending#{phase => drained}),
                    journal(Ctx, #{event => inference_drain_applied, settings_revision => Revision + 1}, A);
                {error, Why} -> fail({drain_update_failed, tag(Why)});
                _ -> fail(ambiguous_drain_update)
            end,
            Ctx
    end,
    Deadline = invoke(monotonic_ms, [], A) + maps:get(drain_timeout_ms, Config),
    wait_drained(Grant, DrainContext, Config, Deadline, A).

wait_drained(Grant, DrainContext, Config, Deadline, A) ->
    %% A settings edit can re-enable admission while this worker is waiting.
    %% The pool approval checks it again atomically; stop waiting immediately.
    S = invoke(pool_status, [], A),
    require(lists:all(fun(N) -> maps:get(enabled, N, true) =:= false end,
                      maps:get(nodes, S)), inference_admission_changed),
    case maps:get(active_leases, S) of
        0 -> ok;
        _ ->
            require(invoke(monotonic_ms, [], A) < Deadline, inference_drain_timeout),
            allowed(invoke(policy_check, [maps:get(id, Grant), maps:get(revision, Grant),
                                          inference_drain, DrainContext], A)),
            invoke(sleep, [maps:get(poll_interval_ms, Config)], A),
            wait_drained(Grant, DrainContext, Config, Deadline, A)
    end.

reconcile_pending(Tab, A) ->
    case dets:lookup(Tab, pending_drain) of
        [] -> {ok, none};
        [{_, P}] -> restore(P, Tab, A)
    end.

restore(#{context := Ctx, original := Original, disabled := Disabled,
          original_revision := Rev, actor := Actor} = P, Tab, A) ->
    S = invoke(settings, [], A),
    CurrentRev = maps:get(revision, S), Current = normalized_config(maps:get(config, S)),
    CurrentActor = maps:get(updated_by, S, undefined),
    RestoreActor = <<Actor/binary, ":restore">>,
    case {CurrentRev, Current, CurrentActor} of
        {Rev, Original, _} ->
            journal(Ctx, #{event => inference_drain_not_applied}, A),
            forget(Tab, pending_drain), {ok, not_applied};
        {DrainedRev, Disabled, Actor} when DrainedRev =:= Rev + 1 ->
            journal(Ctx, #{event => inference_restore_intent, settings_revision => DrainedRev}, A),
            save(Tab, pending_drain, P#{phase => restoring}),
            case invoke(update_settings,
                [#{<<"revision">> => DrainedRev, <<"config">> => Original}, RestoreActor], A) of
                {ok, New} ->
                    require(maps:get(revision, New) =:= Rev + 2, unexpected_restore_revision),
                    journal(Ctx, #{event => inference_restored, settings_revision => Rev + 2}, A),
                    forget(Tab, pending_drain), {ok, restored};
                {error, Why} -> fail({restore_update_failed, tag(Why)});
                _ -> fail(ambiguous_restore_update)
            end;
        {RestoredRev, Original, RestoreActor} when RestoredRev =:= Rev + 2 ->
            journal(Ctx, #{event => inference_restore_reconciled, settings_revision => RestoredRev}, A),
            forget(Tab, pending_drain), {ok, restored};
        _ ->
            %% Never restore an old full config over an operator's newer edit.
            journal(Ctx, #{event => inference_restore_conflict, settings_revision => CurrentRev}, A),
            save(Tab, {drain_conflict, maps:get(action_id, Ctx)},
                 #{context => Ctx, original_revision => Rev, observed_revision => CurrentRev}),
            forget(Tab, pending_drain),
            fail({settings_changed_during_drain, CurrentRev})
    end.

%% The settings service materializes its existing BDD default on every update.
%% Compare the same semantic snapshot, including that default, at revision zero.
normalized_config(C) ->
    C#{<<"bdd_route">> => maps:get(<<"bdd_route">>, C,
        #{<<"provider">> => <<"any">>, <<"model">> => <<>>})}.

summary(Results, Seen, Filtered) ->
    #{seen => Seen, eligible => length(Results),
      approved => length([ok || #{status := approved} <- Results]),
      blocked => length([ok || #{status := blocked} <- Results]),
      skipped => length([ok || #{status := skipped} <- Results]), results => Results,
      filtered => lists:sum(maps:values(Filtered)), filtered_reasons => Filtered,
      blocked_reasons => lists:foldl(fun(#{reason:=Reason},Acc)->increment(Reason,Acc) end,
          #{},[R || #{status:=blocked}=R <- Results])}.
increment(Key,Map)->Map#{Key=>maps:get(Key,Map,0)+1}.
result(R, Status, Reason) -> #{receipt_id => maps:get(request_id, R),
    attempt => maps:get(attempt, R, 1), status => Status, reason => Reason}.

journal(Ctx, Event, A) ->
    case invoke(journal, [maps:get(workflow_id, Ctx),
                         Event#{action_id => maps:get(action_id, Ctx)}], A) of
        {ok, _} -> ok;
        {error, Why} -> fail({workflow_journal_failed, tag(Why)});
        _ -> fail(invalid_journal_response)
    end.
save(Tab, Key, Value) ->
    require(dets:insert(Tab, {Key, Value}) =:= ok, recovery_store_write_failed),
    require(dets:sync(Tab) =:= ok, recovery_store_sync_failed).
forget(Tab, Key) ->
    require(dets:delete(Tab, Key) =:= ok, recovery_store_write_failed),
    require(dets:sync(Tab) =:= ok, recovery_store_sync_failed).
allowed({ok, _}) -> ok;
allowed({error, Why}) -> fail({policy_denied, tag(Why)});
allowed(_) -> fail(invalid_policy_response).
require(true, _) -> ok;
require(false, Why) -> fail(Why).
fail(Why) -> throw({recovery_error, Why}).
guarded(Fun) ->
    try Fun() catch
        throw:{recovery_error, Why} -> {error, Why};
        Class:Why -> {error, {recovery_exception, Class, tag(Why)}}
    end.
tag(A) when is_atom(A) -> A;
tag({A, _}) when is_atom(A) -> A;
tag({A, _, _}) when is_atom(A) -> A;
tag(_) -> operation_failed.
digest(Term) -> binary:encode_hex(crypto:hash(sha256, term_to_binary(Term, [deterministic]))).
invoke(Key, Args, A) -> erlang:apply(maps:get(Key, A), Args).

adapters() ->
    #{state_dir => fun() ->
          {ok, Root} = ecai_autonomy_store:root(#{}), filename:join(Root, "inference-recovery")
      end,
      list_receipts => fun ecai_ollama_pool:inference_receipts/1,
      inspect => fun ecai_ollama_pool:inference_receipt/1,
      approve_uncertain => fun ecai_ollama_pool:approve_inference_retry/3,
      approve_orphaned => fun ecai_ollama_pool:approve_orphaned_inference_retry/3,
      settings => fun ecai_llm_settings:status/0,
      update_settings => fun ecai_llm_settings:update/2,
      pool_status => fun ecai_ollama_pool:status/0,
      policy_check => fun ecai_autonomy_policy:check/4,
      policy_reserve => fun ecai_autonomy_policy:reserve/4,
      journal => fun ecai_workflow_journal:append/2,
      now_ms => fun() -> erlang:system_time(millisecond) end,
      monotonic_ms => fun() -> erlang:monotonic_time(millisecond) end,
      sleep => fun timer:sleep/1}.
