%% Owner-delegated orchestration. The existing human review path is unchanged.
%% Blocking work is monitored; recovery has its own worker so a release build
%% cannot prevent receipt reconciliation. Jobs survive restart in DETS.
-module(ecai_autonomy_controller).
-behaviour(gen_server).
-export([start_link/0, start_link/1, status/0, run_now/0, pause/0, resume/0,
         jobs/0, job/1, checkpoint/2, workflow_id/2, workflow_id/3, eligible/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-define(TAB, ecai_autonomy_jobs).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).
status() -> gen_server:call(?MODULE, status).
jobs() -> gen_server:call(?MODULE, jobs).
job(Id) -> gen_server:call(?MODULE, {job, Id}).
run_now() -> gen_server:cast(?MODULE, tick).
pause() -> gen_server:call(?MODULE, {pause, true}).
resume() -> gen_server:call(?MODULE, {pause, false}).
checkpoint(Id, Changes) -> gen_server:call(?MODULE, {checkpoint, Id, Changes}, 30000).

init(Opts) ->
    process_flag(trap_exit,true),
    {ok, Root} = ecai_autonomy_store:root(Opts),
    File = filename:join(Root, "controller.dets"),
    ok = filelib:ensure_dir(File),
    case dets:open_file(?TAB, [{file, File}, {type, set}, {repair, false}]) of
        {ok, ?TAB} ->
            ok = file:change_mode(File, 8#600),
            Paused = case dets:lookup(?TAB, paused) of [{paused, V}] -> V; [] -> false end,
            erlang:send_after(1000, self(), tick),
            {ok, #{paused => Paused, worker => undefined, recovery => undefined, anchors=>undefined,
                   interval => maps:get(interval_ms, Opts,
                       application:get_env(ecai, autonomy_interval_ms, 30000)),
                   last_recovery => undefined, last_error => undefined}};
        Error -> {stop, Error}
    end.

handle_call(status, _, S) ->
    {reply, (maps:without([worker, recovery,anchors], S))#{
        release_busy => maps:get(worker,S) =/= undefined,
        recovery_busy => maps:get(recovery,S) =/= undefined,
        anchor_reconciliation_busy => maps:get(anchors,S) =/= undefined,
        jobs => counts(all_jobs()), authorization => authority_status()}, S};
handle_call(jobs, _, S) -> {reply, {ok, [public(J) || J <- all_jobs()]}, S};
handle_call({job, Id}, _, S) -> {reply, lookup(Id), S};
handle_call({pause, Value}, _, S) when is_boolean(Value) ->
    ok = dets:insert(?TAB, {paused, Value}), ok = dets:sync(?TAB),
    {reply, ok, S#{paused => Value}};
handle_call({checkpoint, Id, Changes}, {Caller,_}, S) ->
    case maps:get(worker,S) of
        #{pid:=Caller} -> checkpoint_reply(Id,Changes,S);
        _ -> {reply,{error,not_current_worker},S}
    end;
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.

checkpoint_reply(Id,Changes,S) ->
    case lookup(Id) of
        {ok, J} ->
            J1 = maps:merge(J, Changes#{updated_at => erlang:system_time(second)}),
            {reply, save(J1), S};
        Error -> {reply, Error, S}
    end.

handle_cast(tick, S) -> {noreply, cycle(S)};
handle_cast(_, S) -> {noreply, S}.
handle_info(tick, S) ->
    erlang:send_after(max(1000, maps:get(interval,S)), self(), tick),
    {noreply, cycle(S)};
handle_info({worker_result, Ref, Kind, Result}, S) ->
    case maps:get(Kind, S) of
        #{ref := Ref, monitor := Mon} ->
            erlang:demonitor(Mon, [flush]),
            S1 = S#{Kind => undefined},
            {noreply, case Kind of recovery -> S1#{last_recovery => recovery_report(Result),
                                      last_recovery_at_ms => erlang:system_time(millisecond)};
                                  _ -> S1 end};
        _ -> {noreply, S}
    end;
handle_info({'DOWN', Mon, process, _, Reason}, S) ->
    {noreply, worker_down(Mon, Reason, S)};
handle_info(_, S) -> {noreply, S}.
terminate(_, S) ->
    lists:foreach(fun(K)->case maps:get(K,S,undefined) of
        #{pid:=Pid}->exit(Pid,kill);_->ok end end,[worker,recovery,anchors]),
    dets:sync(?TAB), dets:close(?TAB), ok.
code_change(_, S, _) -> {ok, S}.

cycle(S) ->
    %% Restoring our own interrupted temporary drain remains necessary even
    %% when the grant has since been revoked. Recovery never overwrites edits.
    S1 = maybe_anchors(maybe_recovery(S)),
    try
        %% Read a submitted operation's signed outcome even after pause/revoke.
        case {maps:get(worker,S1), submitted_job()} of
            {undefined, J} when is_map(J) ->
                start_worker(worker, fun() -> collect_outcome(J) end, S1);
            _ -> cycle_admitted(S1)
        end
    catch _:_ -> S1#{last_error => controller_cycle_failed} end.

cycle_admitted(S) ->
        case {maps:get(paused,S), maps:get(worker,S), ecai_autonomy_policy:active()} of
            {false, undefined, {ok, Grant}} ->
                case maps:get(build_patch, maps:get(actions, Grant, #{}), false) of
                    false -> S;
                    true ->
                        ok = ingest(Grant),
                        case next_job(Grant) of
                            none -> S;
                            J -> start_worker(worker, fun() -> execute(J, Grant) end, S)
                        end
                end;
            _ -> S
        end.

submitted_job() ->
    case [J || J<-all_jobs(), lists:member(maps:get(state,J),[submitted,monitoring,finalizing]),
               maps:get(next_at,J,0)=<erlang:system_time(second)] of
        []->none;[J|_]->J end.

collect_outcome(J) ->
    case ecai_autonomy_policy:get(maps:get(grant_id,J)) of
        {ok,G} -> execute(J,G);
        _ -> execute(J,#{deployment=>#{}})
    end.

maybe_recovery(#{recovery := undefined} = S) ->
    Paused = maps:get(paused,S),
    start_worker(recovery, fun() ->
        Cleanup = ecai_inference_recovery:reconcile(),
        case {Paused, ecai_autonomy_policy:active()} of
            {false, {ok, G}} ->
                W = <<"recovery-", (maps:get(id,G))/binary>>,
                ecai_inference_recovery:run(G, W);
            _ -> Cleanup
        end
    end, S);
maybe_recovery(S) -> S.

maybe_anchors(#{anchors:=undefined}=S) ->
    start_worker(anchors,fun()->ecai_autonomy_delivery:reconcile_anchors() end,S);
maybe_anchors(S)->S.

start_worker(Kind, Fun, S) ->
    Parent = self(), Ref = make_ref(),
    {Pid, Mon} = spawn_opt(fun() ->
        Result = try Fun() catch _:_ -> {error, worker_exception} end,
        Parent ! {worker_result, Ref, Kind, Result}
    end,[link,monitor]),
    S#{Kind => #{ref => Ref, monitor => Mon, pid => Pid}}.

worker_down(Mon, Reason, S) ->
    lists:foldl(fun(Kind, Acc) ->
        case maps:get(Kind, Acc) of
            #{monitor := Mon} -> Acc#{Kind => undefined,
                                      last_error => {worker_interrupted, compact(Reason)}};
            _ -> Acc
        end
    end, S, [worker,recovery,anchors]).

ingest(G) ->
    %% list/0 imports validated repair candidates; this no longer needs a UI visit.
    case ecai_code_review_queue:list() of
        {ok, Reviews} ->
            lists:foreach(fun(R) ->
                Id = workflow_id(maps:get(id,G),maps:get(revision,G),maps:get(id,R)),
                Previous=[J || J<-all_jobs(),maps:get(review_id,J)=:=maps:get(id,R),
                    maps:get(grant_id,J)=:=maps:get(id,G)],
                Finished=lists:any(fun(J)->lists:member(maps:get(state,J),
                    [healthy,finalizing,submitted,monitoring,published,rolled_back]) end,Previous),
                case {eligible(R) andalso not Finished, lookup(Id)} of
                    {true, {error, not_found}} ->
                        lists:foreach(fun(Old)->
                            ok=save(Old#{state=>superseded,previous_state=>maps:get(state,Old),
                                         superseded_by=>Id})
                        end,Previous),
                        ok = save(#{id => Id, review_id => maps:get(id,R),
                            grant_id => maps:get(id,G), grant_revision => maps:get(revision,G),
                            repo_root => maps:get(repo_root,maps:get(scope,G),undefined),
                            environment => maps:get(environment,maps:get(deployment,G,#{}),<<"local">>),
                            supersedes => [maps:get(id,J)||J<-Previous],
                            state => queued, created_at => erlang:system_time(second)});
                    _ -> ok
                end
            end, Reviews), ok;
        {error, _} = Error -> Error
    end.

eligible(#{status := pending}) -> true;
eligible(_) -> false.

next_job(G) ->
    Pending = [J || J <- all_jobs(), maps:get(grant_id,J) =:= maps:get(id,G),
        maps:get(grant_revision,J) =:= maps:get(revision,G),
        lists:member(maps:get(state,J), [queued, building, built, packaged, waiting,finalizing]),
        maps:get(next_at,J,0)=<erlang:system_time(second)],
    case lists:sort(fun(A,B) -> maps:get(created_at,A) =< maps:get(created_at,B) end, Pending) of
        [] -> none; [J|_] -> J
    end.

execute(J, G) ->
    Id = maps:get(id,J),
    try execute_stage(J,G) of
        {ok, _} = Result -> Result;
        pending -> pending;
        {error, Reason} -> case transient(Reason) of
            true -> defer(J,Reason);
            false -> park(Id, Reason)
        end
    catch _:_ -> park(Id, action_exception) end.

execute_stage(#{state:=waiting,resume_state:=Previous}=J,G) ->
    execute_stage(J#{state=>Previous},G);
execute_stage(#{state:=finalizing}=J,G) -> finalize(J,G);

execute_stage(#{state := Stage} = J, G) when Stage =:= queued; Stage =:= building ->
    Id = maps:get(id,J),
    {ok, Review} = ecai_code_review_queue:get(maps:get(review_id,J)),
    true = eligible(Review),
    ok = checkpoint(Id, #{state => building}),
    case ecai_autonomy_git:run(Review, G, Id) of
        {ok, Build} ->
            ok = checkpoint(Id, #{state => built, build => Build}),
            execute_stage(J#{state => built, build => Build}, G);
        Error -> Error
    end;
execute_stage(#{state := built} = J, G) ->
    case ecai_autonomy_delivery:prepare(maps:get(build,J), G, maps:get(id,J)) of
        {ok, Package} ->
            ok = checkpoint(maps:get(id,J), #{state => packaged, package => Package}),
            execute_stage(J#{state => packaged, package => Package}, G);
        Error -> Error
    end;
execute_stage(#{state := packaged} = J, G) ->
    case ecai_autonomy_delivery:submit(maps:get(package,J), G, maps:get(id,J)) of
        {ok, Request} ->
            ok = checkpoint(maps:get(id,J), #{state => submitted, request => Request}),
            pending;
        {ok, publication_only, Details} ->
            ok = checkpoint(maps:get(id,J), #{state => published, publication => Details}),
            {ok, published};
        Error -> Error
    end;
execute_stage(#{state := Stage} = J, G) when Stage=:=submitted; Stage=:=monitoring ->
    case ecai_autonomy_delivery:result(maps:get(request,J), G) of
        pending -> pending;
        {ok, Receipt} ->
            Outcome = maps:get(outcome,Receipt,maps:get(status,Receipt,unknown)),
            HealthyState = case maps:get(monitor_until,Receipt,0)>erlang:system_time(millisecond) of
                true->monitoring;false->finalizing end,
            State = case Outcome of healthy -> HealthyState; deployed -> HealthyState;
                       rolled_back -> rolled_back; _ -> reconcile_required end,
            case maps:get(deployment_receipt,J,undefined)=:=Receipt andalso Stage=:=State of
                true->ok;
                false->{ok,_} = ecai_workflow_journal:append(maps:get(id,J),
                    #{type => deployment_result, state => State, receipt => Receipt})
            end,
            ok = checkpoint(maps:get(id,J), #{state => State, deployment_receipt => Receipt}),
            case State of
                finalizing -> finalize(J#{state=>finalizing,deployment_receipt=>Receipt},G);
                rolled_back -> mark_baseline(J,G,Receipt);
                _ -> ok
            end,
            {ok, State};
        Error -> Error
    end.

finalize(J,G) ->
    Id=maps:get(id,J), Receipt=maps:get(deployment_receipt,J),
    Baseline=case maps:get(baseline_recorded,J,false) of true->ok;false->mark_baseline(J,G,Receipt) end,
    case Baseline of
        ok->ok=checkpoint(Id,#{baseline_recorded=>true});_->ok end,
    Sync=case maps:get(source_synced,J,false) of true->ok;false->sync_source(J,G) end,
    case Sync of ok->ok=checkpoint(Id,#{source_synced=>true});_->ok end,
    case {Baseline,Sync} of
        {ok,ok}->
            {ok,_}=ecai_workflow_journal:append(Id,#{type=>release_finalized,state=>healthy}),
            ok=checkpoint(Id,#{state=>healthy,next_at=>0}),{ok,healthy};
        _->
            %% Deployment is healthy; durable bookkeeping remains retryable.
            ok=checkpoint(Id,#{state=>finalizing,next_at=>erlang:system_time(second)+60}),pending
    end.

sync_source(J,G) ->
    case maps:get(sync_repository,maps:get(actions,G,#{}),false) of
        true ->
            Result=try ecai_autonomy_git:sync_repository(G,maps:get(id,J))
                   catch _:_->{error,source_sync_unavailable} end,
            case Result of
                {ok,_}->ok;
                {error,R}->ecai_workflow_journal:append(maps:get(id,J),
                    #{type=>source_sync_pending,reason=>compact(R)}),{error,source_sync_pending}
            end;
        false->ok
    end.

mark_baseline(J,_G,Receipt) ->
    Commit = maps:get(commit,Receipt),
    Result=try ecai_release_memory:mark_deployed(maps:get(environment,J,<<"local">>), Commit,
             #{repo_root => maps:get(repo_root,J)})
           catch _:_->{error,baseline_store_unavailable} end,
    case Result of
        {ok,_} -> ok;
        _ -> ecai_workflow_journal:append(maps:get(id,J),
                 #{type => release_baseline_pending, commit => Commit}), {error,release_baseline_pending}
    end.

transient(nft_anchor_pending)->true;
transient(anchor_reconciliation_busy)->true;
transient(ipfs_publish_failed)->true;
transient(ipfs_pin_registration_failed)->true;
transient(build_still_running)->true;
transient({push_reconcile_required,_})->true;
transient({promotion_reconcile_required,_})->true;
transient({build_state_unknown,_})->true;
transient(_)->false.

defer(J,Reason) ->
    Id=maps:get(id,J),N=maps:get(reconcile_attempts,J,0)+1,
    case N=<20 of
        false -> park(Id,reconciliation_exhausted);
        true ->
            {ok,Latest}=job(Id),
            Previous=case maps:get(state,Latest) of waiting->maps:get(resume_state,Latest);
                                                   Stage->Stage end,
            Delay=min(900,30*(1 bsl min(N-1,5))),
            ok=checkpoint(Id,#{state=>waiting,resume_state=>Previous,reconcile_attempts=>N,
                next_at=>erlang:system_time(second)+Delay,last_reconcile_error=>compact(Reason)}),
            pending
    end.

park(Id, Reason) ->
    Safe = compact(Reason),
    case ecai_workflow_journal:append(Id, #{type => exception, reason => Safe}) of
        {ok,_} -> checkpoint(Id, #{state => reconcile_required, error => Safe});
        _ -> checkpoint(Id, #{state => reconcile_required, error => journal_unavailable})
    end,
    {error, Safe}.

lookup(Id) -> case dets:lookup(?TAB, {job,Id}) of
    [{{job,Id},J}] -> {ok,J}; [] -> {error,not_found} end.
save(J) -> ok = dets:insert(?TAB, {{job,maps:get(id,J)},J}), dets:sync(?TAB).
all_jobs() -> dets:foldl(fun({{job,_},J},A)->[J|A];(_,A)->A end, [], ?TAB).
public(J) -> maps:without([build,package],J).
counts(Jobs) -> lists:foldl(fun(J,A)->K=maps:get(state,J),A#{K=>maps:get(K,A,0)+1} end,#{},Jobs).
authority_status() -> try ecai_autonomy_policy:status() catch _:_ -> unavailable end.
workflow_id(GrantId,ReviewId) ->
    list_to_binary(string:lowercase(binary_to_list(binary:encode_hex(
        crypto:hash(sha256, <<GrantId/binary,0,ReviewId/binary>>))))).
workflow_id(GrantId,Revision,ReviewId) ->
    workflow_id(<<GrantId/binary,0,(integer_to_binary(Revision))/binary>>,ReviewId).
%% Successful execution of the worker does not mean any retry was admitted.
%% Preserve the bounded recovery counts/reasons for doctor/0 and ERM status.
recovery_report({ok,#{approved:=Approved,blocked:=Blocked,filtered:=Filtered}=Summary}) ->
    Status=case {Blocked>0,Approved>0,Filtered>0} of
        {true,_,_}->blocked; {_,true,_}->recovered; {_,_,true}->deferred; _->idle end,
    Public=maps:with([seen,eligible,approved,blocked,skipped,filtered,
                     filtered_reasons,blocked_reasons],Summary),
    Results=[maps:with([receipt_id,attempt,status,reason],R) ||
             R<-lists:sublist(maps:get(results,Summary,[]),100),is_map(R)],
    Public#{status=>Status,results=>Results};
recovery_report({ok,Summary}) when is_map(Summary) ->
    %% Tolerate an older recovery worker during a coordinated code upgrade.
    recovery_report({ok,Summary#{filtered=>maps:get(filtered,Summary,0),
        approved=>maps:get(approved,Summary,0),blocked=>maps:get(blocked,Summary,0)}});
recovery_report({ok,Cleanup}) -> #{status=>cleanup,result=>compact(Cleanup)};
recovery_report({error,Reason}) -> #{status=>error,reason=>compact(Reason)};
recovery_report(_) -> #{status=>error,reason=>invalid_recovery_result}.

compact(T) when is_atom(T); is_integer(T); is_binary(T) -> T;
compact({error,R}) -> compact(R);
compact({A,_}) when is_atom(A) -> A;
compact(_) -> operation_failed.
