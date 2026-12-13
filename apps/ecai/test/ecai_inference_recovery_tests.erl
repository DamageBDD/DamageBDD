-module(ecai_inference_recovery_tests).
-include_lib("eunit/include/eunit.hrl").

-record(state, {nodes=#{}, leases=#{}, seq=0, health_interval_ms=30000,
    health_timeout_ms=5000, failure_threshold=2, last_probe_at=undefined,
    receipt_tab=undefined, receipt_file=undefined, probe_timer=undefined,
    config_revision=0, receipt_counts=#{}, lease_started=#{}, probes=#{}, receipt_cursors=#{}}).

grant() -> #{id => <<"owner-grant">>, revision => 1,
    actions => #{inference_retry => true, inference_drain => true},
    recovery => #{enabled => true, provider_nodes => [<<"ollama_pro">>],
        accept_duplicate_inference_cost => true, drain_orphans => true,
        max_attempts_per_receipt => 2, min_retry_age_ms => 60000,
        drain_timeout_ms => 1000, poll_interval_ms => 100}}.

receipt(Status) -> #{request_id => binary:copy(<<"a">>, 64),
    node_id => <<"ollama_pro">>, status => Status, attempt => 1,
    role => audit, provider => ollama, model => <<"fixture">>, owner_state => legacy,
    claimed_at => <<"2026-12-10T00:00:00Z">>, sent_at => <<"2026-12-10T00:00:00Z">>,
    uncertain_at => <<"2026-12-10T00:03:00Z">>}.

with_fake(Receipts, F) ->
    Dir = filename:join("/tmp", "ecai-auto-recovery-test-" ++
                         integer_to_list(erlang:unique_integer([positive]))),
    C = #{<<"connections">> => [#{<<"id">> => <<"ollama_pro">>, <<"enabled">> => true}],
          <<"runtime">> => #{<<"queue_timeout_ms">> => 900000},
          <<"bdd_route">> => #{<<"provider">> => <<"any">>, <<"model">> => <<>>}},
    put(fake, #{settings => #{revision => 1, config => C, updated_by => <<"operator">>},
                receipts => Receipts, trace => [], reservations => #{}, mono => 0,
                journal_failure => false, active_leases => 0}),
    A = adapters(Dir),
    try F(A, C)
    after erase(fake), file:del_dir_r(Dir) end.

state() -> get(fake).
set(K,V) -> put(fake, (state())#{K => V}), ok.
trace(E) -> set(trace, [E | maps:get(trace,state())]).
events() -> lists:reverse(maps:get(trace,state())).
count(Tag) -> length([ok || E <- events(), element(1,E) =:= Tag]).

adapters(Dir) ->
    #{state_dir => fun() -> Dir end,
      list_receipts => fun(_) -> {ok, #{receipts => maps:get(receipts,state()), continuation => done}} end,
      inspect => fun(Id) ->
          case [R || R <- maps:get(receipts,state()), maps:get(request_id,R) =:= Id] of
              [R] -> {ok,R}; [] -> {error,not_found}
          end
      end,
      approve_uncertain => fun(Id,N,Ack) -> approve(Id,N,Ack,false) end,
      approve_orphaned => fun(Id,N,Ack) -> approve(Id,N,Ack,true) end,
      settings => fun() -> maps:get(settings,state()) end,
      update_settings => fun update/2,
      pool_status => fun() ->
          S = state(), C = maps:get(config,maps:get(settings,S)),
          #{nodes => [#{enabled => maps:get(<<"enabled">>,N)} || N <- maps:get(<<"connections">>,C)],
            active_leases => maps:get(active_leases,S)}
      end,
      policy_check => fun(_,_,Action,Ctx) ->
          trace({check,Action,Ctx}),
          case maps:get(revoked,state(),false) of true -> {error,grant_revoked}; false -> {ok,#{}} end
      end,
      policy_reserve => fun(_,_,Action,Ctx) ->
          trace({reserve,Action,Ctx}),
          case Action =:= inference_retry andalso maps:get(budget_exhausted,state(),false) of
              true -> {error,incident_budget_exhausted};
              false ->
                  Id = maps:get(action_id,Ctx), Rs = maps:get(reservations,state()),
                  case maps:find(Id,Rs) of
                      {ok,Ctx} -> {ok,#{id => Id}};
                      {ok,_} -> {error,action_binding_conflict};
                      error -> set(reservations,Rs#{Id => Ctx}), {ok,#{id => Id}}
                  end
          end
      end,
      journal => fun(W,E) ->
          Event = maps:get(event,E),
          Failure = maps:get(journal_failure,state()),
          case Failure =:= true orelse Failure =:= Event orelse
               (Failure =:= after_drain andalso maps:get(revision,maps:get(settings,state())) >= 2) of
              true -> {error,journal_offline};
              false -> trace({journal,Event,W,E}), {ok,E}
          end
      end,
      now_ms => fun() -> calendar:rfc3339_to_system_time("2026-12-11T12:00:00Z",[{unit,millisecond}]) end,
      monotonic_ms => fun() -> maps:get(mono,state()) end,
      sleep => fun(Ms) -> set(mono,maps:get(mono,state())+Ms) end}.

update(#{<<"revision">> := Rev, <<"config">> := Config}, Actor) ->
    S = state(), Current = maps:get(settings,S),
    case maps:get(revision,Current) =:= Rev of
        false -> {error,stale_revision};
        true ->
            New = Current#{revision => Rev+1, config => Config, updated_by => Actor},
            set(settings,New), trace({update,Rev+1,Actor}),
            Drained = lists:all(fun(N) -> maps:get(<<"enabled">>,N) =:= false end,
                                maps:get(<<"connections">>,Config)),
            case Drained andalso maps:get(operator_edit_on_drain,S,false) of
                true -> set(settings,New#{revision => Rev+2, updated_by => <<"operator">>,
                           config => Config#{<<"runtime">> => #{<<"queue_timeout_ms">> => 1200000}}});
                false -> ok
            end,
            case Drained andalso maps:get(revoke_on_drain,S,false) of
                true -> set(revoked,true); false -> ok
            end,
            {ok,New}
    end.

approve(Id,N,accept_duplicate_inference_cost,Orphan) ->
    case Orphan of
        true ->
            C = maps:get(config,maps:get(settings,state())),
            true = lists:all(fun(X) -> maps:get(<<"enabled">>,X) =:= false end,
                             maps:get(<<"connections">>,C)),
            0 = maps:get(active_leases,state());
        false -> ok
    end,
    trace({approve,Id,N}),
    [R] = [X || X <- maps:get(receipts,state()), maps:get(request_id,X) =:= Id],
    case maps:get(attempt,R) =:= N of
        false -> {error,stale_receipt_attempt};
        true ->
            New = R#{status => retry_approved, attempt => N+1},
            set(receipts,[case maps:get(request_id,X) of Id -> New; _ -> X end
                          || X <- maps:get(receipts,state())]),
            {ok,New}
    end.

uncertain_retry_is_journaled_and_does_not_drain_test() ->
    with_fake([receipt(uncertain)],fun(A,Original) ->
        ?assertMatch({ok,#{approved := 1}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(0,count(update)), ?assertEqual(1,count(approve)),
        ?assertEqual(Original,maps:get(config,maps:get(settings,state()))),
        Tags = [case E of {journal,Event,_,_} -> Event; {approve,_,_} -> approval; _ -> ignored end || E <- events()],
        ?assert(index(inference_retry_intent,Tags) < index(approval,Tags))
    end).

budget_denial_never_drains_or_approves_test() ->
    with_fake([receipt(sent)],fun(A,_) ->
        set(budget_exhausted,true),
        ?assertMatch({ok,#{blocked := 1,approved := 0,
            blocked_reasons:=#{incident_budget_exhausted:=1}}},
            ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(0,count(update)), ?assertEqual(0,count(approve)),
        ?assertMatch({ok,#{blocked:=1}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(1,length([ok || {journal,inference_retry_blocked,_,_}<-events()])),
        Later=A#{now_ms=>fun()->(maps:get(now_ms,A))()+86400000 end},
        ?assertMatch({ok,#{blocked:=1}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,Later)),
        ?assertEqual(2,length([ok || {journal,inference_retry_blocked,_,_}<-events()])),
        ?assertEqual(0,count(approve))
    end).

live_or_unverified_owner_is_not_an_age_based_orphan_test() ->
    Rs = [(receipt(sent))#{owner_state => alive},
          (receipt(sent))#{request_id => binary:copy(<<"b">>,64),owner_state => unverified}],
    with_fake(Rs,fun(A,_) ->
        ?assertMatch({ok,#{eligible := 0}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(0,count(update)), ?assertEqual(0,count(approve))
    end).

orphan_recovery_restores_exact_original_settings_test() ->
    with_fake([receipt(sent)],fun(A,Original) ->
        ?assertMatch({ok,#{approved := 1}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(2,count(update)),
        ?assertEqual(Original,maps:get(config,maps:get(settings,state()))),
        ?assertEqual(3,maps:get(revision,maps:get(settings,state())))
    end).

baseline_settings_default_is_restored_semantically_test() ->
    with_fake([receipt(sent)],fun(A,Original) ->
        S = maps:get(settings,state()),
        set(settings,S#{revision => 0,config => maps:remove(<<"bdd_route">>,Original)}),
        ?assertMatch({ok,#{approved := 1}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(Original,maps:get(config,maps:get(settings,state()))),
        ?assertEqual(2,maps:get(revision,maps:get(settings,state())))
    end).

drain_poll_reuses_reserved_context_test() ->
    with_fake([receipt(sent)],fun(A,_) ->
        set(active_leases,1),
        ?assertEqual({error,inference_drain_timeout},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        [Reserved] = [C || {reserve,inference_drain,C} <- events()],
        Checks = [C || {check,inference_drain,C} <- events()],
        ?assert(length(Checks) > 1),
        ?assert(lists:all(fun(C) -> C =:= Reserved end,Checks))
    end).

failed_pre_effect_journal_reuses_durable_reservation_context_test() ->
    with_fake([receipt(uncertain)],fun(A,_) ->
        set(journal_failure,inference_retry_intent),
        ?assertMatch({error,{workflow_journal_failed,journal_offline}},
                     ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(0,count(approve)),
        set(journal_failure,false),
        ?assertMatch({ok,#{approved := 1}},ecai_inference_recovery:run_with(grant(),<<"wf2">>,A)),
        ?assertEqual(1,map_size(maps:get(reservations,state()))),
        [Ctx] = maps:values(maps:get(reservations,state())),
        ?assertEqual(<<"wf1">>,maps:get(workflow_id,Ctx))
    end).

interrupted_drain_is_restored_without_an_active_grant_test() ->
    with_fake([receipt(sent)],fun(A,Original) ->
        set(journal_failure,after_drain),
        ?assertMatch({error,{restoration_required,_}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(2,maps:get(revision,maps:get(settings,state()))),
        ?assertEqual(0,count(approve)),
        set(journal_failure,false),
        ?assertEqual({ok,restored},ecai_inference_recovery:reconcile_with(A)),
        ?assertEqual(Original,maps:get(config,maps:get(settings,state()))),
        ?assertEqual({ok,none},ecai_inference_recovery:reconcile_with(A))
    end).

operator_configuration_edit_is_never_overwritten_test() ->
    with_fake([receipt(sent)],fun(A,_) ->
        set(operator_edit_on_drain,true),
        ?assertMatch({error,{restoration_required,{settings_changed_during_drain,3}}},
                     ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(1,count(update)),
        S = maps:get(settings,state()),
        ?assertEqual(<<"operator">>,maps:get(updated_by,S)),
        ?assertEqual(1200000,maps:get(<<"queue_timeout_ms">>,maps:get(<<"runtime">>,maps:get(config,S))))
    end).

attempt_limit_and_cooldown_are_independent_bounds_test() ->
    Rs = [(receipt(uncertain))#{attempt => 2},
          (receipt(uncertain))#{request_id => binary:copy(<<"b">>,64),
                               uncertain_at => <<"2026-12-11T11:59:30Z">>}],
    with_fake(Rs,fun(A,_) ->
        ?assertMatch({ok,#{eligible := 0,filtered:=2,
            filtered_reasons:=#{attempt_limit:=1,retry_cooldown:=1}}},
            ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(0,count(reserve)), ?assertEqual(0,count(approve))
    end).

revocation_after_drain_restores_but_does_not_retry_test() ->
    with_fake([receipt(sent)],fun(A,Original) ->
        set(revoke_on_drain,true),
        ?assertMatch({ok,#{approved := 0,blocked := 1}},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(0,count(approve)),
        ?assertEqual(Original,maps:get(config,maps:get(settings,state())))
    end).

drain_timeout_restores_admission_and_never_kills_workers_test() ->
    with_fake([receipt(sent)],fun(A,Original) ->
        set(active_leases,1),
        ?assertEqual({error,inference_drain_timeout},ecai_inference_recovery:run_with(grant(),<<"wf1">>,A)),
        ?assertEqual(0,count(approve)),
        ?assertEqual(Original,maps:get(config,maps:get(settings,state())))
    end).

real_authority_and_journal_bind_recovery_across_restart_test() ->
    with_fake([receipt(sent)],fun(A,Original) ->
        Dir = filename:join((maps:get(state_dir,A))(),"authority"),
        Token = crypto:strong_rand_bytes(32),
        {ok,_} = ecai_workflow_journal:start_link(#{state_root => Dir}),
        try
            {ok,_} = ecai_autonomy_policy:start_link(#{state_root => Dir,owner_token => Token}),
            G0 = grant(), Recovery = maps:get(recovery,G0),
            {ok,G} = ecai_autonomy_policy:install(G0#{owner => <<"local-owner">>,enabled => true,
                scope => #{node => atom_to_binary(node(),utf8)},
                recovery => Recovery#{max_attempts_per_receipt => 3}},Token),
            Actual = A#{policy_check => fun ecai_autonomy_policy:check/4,
                        policy_reserve => fun ecai_autonomy_policy:reserve/4,
                        journal => fun ecai_workflow_journal:append/2},
            ?assertMatch({ok,#{approved := 1}},
                ecai_inference_recovery:run_with(G,<<"actual-recovery">>,Actual)),
            ?assertEqual(1,count(approve)),
            ?assertEqual(2,count(update)),
            ?assertEqual(Original,maps:get(config,maps:get(settings,state()))),
            ?assertEqual(2,maps:get(reservation_count,ecai_autonomy_policy:status())),
            {ok,Audit} = ecai_workflow_journal:export(<<"actual-recovery">>),
            ?assertEqual(ok,ecai_workflow_journal:verify(Audit)),
            Names = [maps:get(<<"event">>,maps:get(event,E),undefined)
                     || E <- maps:get(selected_events,Audit)],
            ?assert(index(<<"inference_drain_intent">>,Names) <
                    index(<<"inference_retry_intent">>,Names)),
            ?assert(index(<<"inference_retry_intent">>,Names) <
                    index(<<"inference_retry_approved">>,Names)),
            ?assert(index(<<"inference_retry_approved">>,Names) <
                    index(<<"inference_restored">>,Names)),
            ok = gen_server:stop(ecai_autonomy_policy),
            ok = gen_server:stop(ecai_workflow_journal),
            {ok,_} = ecai_workflow_journal:start_link(#{state_root => Dir}),
            {ok,_} = ecai_autonomy_policy:start_link(#{state_root => Dir,owner_token => Token}),
            %% A new uncertain attempt remains blocked by the consumed incident
            %% budget even after both durable authority services restart.
            set(receipts,[(receipt(uncertain))#{attempt => 2}]),
            ?assertMatch({ok,#{approved := 0,blocked := 1}},
                ecai_inference_recovery:run_with(G,<<"after-restart">>,Actual)),
            ?assertEqual(1,count(approve)),
            ?assertEqual(2,count(update))
        after
            stop_authority(ecai_autonomy_policy),
            stop_authority(ecai_workflow_journal)
        end
    end).

stop_authority(Name) ->
    case whereis(Name) of undefined -> ok; _ -> gen_server:stop(Name) end.

index(Item,List) -> index(Item,List,1).
index(Item,[Item|_],N) -> N;
index(Item,[_|Rest],N) -> index(Item,Rest,N+1).

pool_discovery_is_bounded_filtered_and_redacted_test() ->
    Dir = filename:join("/tmp","ecai-discovery-test-" ++ integer_to_list(erlang:unique_integer([positive]))),
    File = filename:join(Dir,"test.dets"), ok = filelib:ensure_dir(File),
    Tab = ecai_discovery_test_dets, {ok,Tab} = dets:open_file(Tab,[{file,File},{type,set}]),
    Token = make_ref(),
    try
        [ok = dets:insert(Tab,{{inference_receipt,Id},(receipt(Status))#{request_id => Id,
            receipt_owner => self(),receipt_token => Token,value => <<"secret output">>,
            prompt => <<"secret prompt">>}})
         || {Id,Status} <- [{binary:copy(<<"a">>,64),sent},
                           {binary:copy(<<"b">>,64),uncertain},
                           {binary:copy(<<"c">>,64),completed}]],
        S = #state{receipt_tab = Tab},
        Rows = pages(start,S,[]),
        ?assertEqual([sent,uncertain],lists:sort([maps:get(status,R) || R <- Rows])),
        ?assertEqual([alive,alive],[maps:get(owner_state,R) || R <- Rows]),
        ?assertEqual(nomatch,binary:match(term_to_binary(Rows),<<"secret">>)),
        ?assert(lists:all(fun(R) -> not maps:is_key(receipt_owner,R) andalso
                                  not maps:is_key(receipt_token,R) end,Rows)),
        ?assertMatch({reply,{error,invalid_receipt_query},S},
            ecai_ollama_pool:handle_call({inference_receipts,#{limit => 101}},{self(),make_ref()},S))
    after dets:close(Tab),file:del_dir_r(Dir) end.

pages(done,_,Acc) -> Acc;
pages('$end_of_table',_,Acc) -> Acc;
pages(Cursor,S,Acc) ->
    {reply,{ok,#{receipts := Rs,continuation := Next}},S1} = ecai_ollama_pool:handle_call(
        {inference_receipts,#{limit => 1,statuses => [sent,uncertain],continuation => Cursor}},
        {self(),make_ref()},S),
    ?assert(length(Rs) =< 1), pages(Next,S1,Acc++Rs).

paginated_overflow_is_durable_and_not_skipped_test() ->
    Rows0=[pagination_receipt(N)||N<-lists:seq(1,10)],
    Rows=[case N of 5->R#{attempt=>2};_->R end||{N,R}<-lists:zip(lists:seq(1,10),Rows0)],
    with_fake(Rows,fun(A,_) ->
        set(budget_exhausted,true),
        Paged=A#{list_receipts=>fun(Q)->
            Cursor=maps:get(continuation,Q),trace({list,Cursor,maps:get(limit,Q)}),
            case Cursor of
                start->{ok,#{receipts=>lists:sublist(Rows,5),continuation=>second_page}};
                second_page->
                    %% A DETS continuation keeps its first page size. The
                    %% caller needs one row, but receives all five here.
                    ?assertEqual(1,maps:get(limit,Q)),
                    {ok,#{receipts=>lists:nthtail(5,Rows),continuation=>done}}
            end
        end},
        G0=grant(),G=G0#{recovery=>(maps:get(recovery,G0))#{max_per_run=>5}},
        {ok,First}=ecai_inference_recovery:run_with(G,<<"page-first">>,Paged),
        ?assertMatch(#{eligible:=5,blocked:=5,approved:=0,seen:=6},First),
        ?assertEqual(2,count(list)),
        with_discovery_checkpoint(A,fun(T)->
            [{_,Checkpoint}]=dets:lookup(T,discovery_state),
            ?assertEqual(done,maps:get(cursor,Checkpoint)),
            ?assertEqual(lists:nthtail(6,Rows),maps:get(pending,Checkpoint))
        end),
        %% run_with closes/reopens the actual checkpoint DETS between workers.
        %% The first candidates remain blocked, so only preserving overflow
        %% can reach every later candidate instead of replaying the same five.
        {ok,Second}=ecai_inference_recovery:run_with(G,<<"page-restarted">>,Paged),
        ?assertMatch(#{eligible:=4,blocked:=4,approved:=0,seen:=4},Second),
        ?assertEqual(2,count(list)),
        SeenIds=[maps:get(receipt_id,R)||R<-maps:get(results,First)++maps:get(results,Second)],
        Expected=[maps:get(request_id,R)||R<-Rows,maps:get(attempt,R)=:=1],
        ?assertEqual(Expected,SeenIds),
        ?assertEqual(0,count(approve)),?assertEqual(0,count(update))
    end).

legacy_cursor_overflow_respects_scan_bound_and_new_scope_test() ->
    Rows=[pagination_receipt(N)||N<-lists:seq(1,5)],
    with_fake(Rows,fun(A,_) ->
        set(budget_exhausted,true),
        with_discovery_checkpoint(A,fun(T)->
            ok=dets:insert(T,{discovery_cursor,legacy_page}),ok=dets:sync(T)
        end),
        Paged=A#{list_receipts=>fun(Q)->
            trace({list,maps:get(continuation,Q),maps:get(limit,Q)}),
            ?assertEqual(legacy_page,maps:get(continuation,Q)),
            ?assertEqual(2,maps:get(limit,Q)),
            {ok,#{receipts=>Rows,continuation=>done}}
        end},
        G0=grant(),RC=(maps:get(recovery,G0))#{max_per_run=>5,max_scan_per_run=>2},
        G=G0#{recovery=>RC},
        ?assertMatch({ok,#{seen:=2,eligible:=2,blocked:=2}},
            ecai_inference_recovery:run_with(G,<<"bounded-first">>,Paged)),
        Changed=G#{recovery=>RC#{provider_nodes=>[<<"different-provider">>]}},
        ?assertMatch({ok,#{seen:=2,eligible:=0,filtered:=2,filtered_reasons:=#{provider_out_of_scope:=2}}},
            ecai_inference_recovery:run_with(Changed,<<"changed-scope">>,Paged)),
        {ok,Last}=ecai_inference_recovery:run_with(G,<<"bounded-last">>,Paged),
        ?assertMatch(#{seen:=1,eligible:=1,blocked:=1},Last),
        ?assertEqual(maps:get(request_id,lists:last(Rows)),
            maps:get(receipt_id,hd(maps:get(results,Last)))),
        ?assertEqual(1,count(list)),
        ?assertEqual(0,count(approve)),?assertEqual(0,count(update))
    end).

expired_cursor_restarts_after_preserving_pending_rows_test() ->
    Rows=[pagination_receipt(N)||N<-lists:seq(1,2)],
    with_fake(Rows,fun(A,_) ->
        set(budget_exhausted,true),
        with_discovery_checkpoint(A,fun(T)->
            ok=dets:insert(T,{discovery_state,#{cursor=>expired,pending=>[hd(Rows)]}}),
            ok=dets:sync(T)
        end),
        Paged=A#{list_receipts=>fun(Q)->
            Cursor=maps:get(continuation,Q),trace({list,Cursor,maps:get(limit,Q)}),
            case Cursor of
                expired->{error,invalid_or_expired_receipt_cursor};
                start->{ok,#{receipts=>Rows,continuation=>done}}
            end
        end},
        {ok,Summary}=ecai_inference_recovery:run_with(grant(),<<"expired-cursor">>,Paged),
        ?assertMatch(#{seen:=3,eligible:=2,blocked:=2,filtered:=1,filtered_reasons:=#{duplicate_receipt:=1}},Summary),
        ?assertEqual([maps:get(request_id,R)||R<-Rows],
            [maps:get(receipt_id,R)||R<-maps:get(results,Summary)]),
        ?assertEqual(2,count(list)),?assertEqual(0,count(approve))
    end).

actual_pool_restart_recovers_checkpoint_without_losing_pending_rows_test() ->
    Rows=[pagination_receipt(N)||N<-lists:seq(1,6)],
    with_fake(Rows,fun(A,_) ->
        Root=filename:join((maps:get(state_dir,A))(),"pool"),
        Opts=#{state_root=>Root,nodes=>[]},
        {ok,P0}=ecai_ollama_pool:start_link(Opts),unlink(P0),
        try
            [ok=dets:insert(ecai_inference_receipts_dets,
                {{inference_receipt,maps:get(request_id,R)},R})||R<-Rows],
            {ok,#{receipts:=Pending,continuation:=Cursor}}=
                ecai_ollama_pool:inference_receipts(#{limit=>2,statuses=>[uncertain,sent,claimed]}),
            ?assertEqual(2,length(Pending)),
            with_discovery_checkpoint(A,fun(T)->
                ok=dets:insert(T,{discovery_state,#{cursor=>Cursor,pending=>Pending}}),
                ok=dets:sync(T)
            end),
            ok=gen_server:stop(P0),
            {ok,P1}=ecai_ollama_pool:start_link(Opts),unlink(P1),
            set(budget_exhausted,true),
            Actual=A#{list_receipts=>fun(Q)->
                trace({list,maps:get(continuation,Q),maps:get(limit,Q)}),
                ecai_ollama_pool:inference_receipts(Q)
            end},
            G0=grant(),G=G0#{recovery=>(maps:get(recovery,G0))#{max_per_run=>5}},
            {ok,First}=ecai_inference_recovery:run_with(G,<<"pool-restarted-first">>,Actual),
            {ok,Second}=ecai_inference_recovery:run_with(G,<<"pool-restarted-second">>,Actual),
            ?assertMatch(#{eligible:=5,blocked:=5,approved:=0},First),
            ?assertMatch(#{eligible:=1,blocked:=1,approved:=0},Second),
            ?assertEqual(2,maps:get(duplicate_receipt,maps:get(filtered_reasons,First))),
            Seen=[maps:get(receipt_id,R)||R<-maps:get(results,First)++maps:get(results,Second)],
            ?assertEqual(lists:sort([maps:get(request_id,R)||R<-Rows]),lists:sort(Seen)),
            ?assertEqual(0,count(approve)),?assertEqual(0,count(update)),
            ?assertEqual(#{uncertain=>6},maps:get(statuses,maps:get(inference_receipts,ecai_ollama_pool:status())))
        after case whereis(ecai_ollama_pool) of undefined->ok;P->gen_server:stop(P) end end
    end).

pagination_receipt(N) ->
    (receipt(uncertain))#{request_id=>list_to_binary(io_lib:format("~64.16.0b",[N]))}.

with_discovery_checkpoint(A,F) ->
    File=filename:join((maps:get(state_dir,A))(),"recovery.dets"),
    ok=filelib:ensure_dir(File),
    Tab=ecai_recovery_pagination_checkpoint,
    {ok,Tab}=dets:open_file(Tab,[{file,File},{type,set}]),
    try F(Tab) after dets:close(Tab) end.
