-module(ecai_autonomy_controller_tests).
-include_lib("eunit/include/eunit.hrl").

workflow_identity_test() ->
    A=ecai_autonomy_controller:workflow_id(<<"grant">>,<<"review">>),
    ?assertEqual(64,byte_size(A)),
    ?assertEqual(A,ecai_autonomy_controller:workflow_id(<<"grant">>,<<"review">>)),
    ?assertNotEqual(A,ecai_autonomy_controller:workflow_id(<<"other">>,<<"review">>)),
    ?assertNotEqual(ecai_autonomy_controller:workflow_id(<<"grant">>,1,<<"review">>),
                    ecai_autonomy_controller:workflow_id(<<"grant">>,2,<<"review">>)).

human_rejected_candidates_never_auto_selected_test() ->
    ?assert(ecai_autonomy_controller:eligible(#{status=>pending})),
    [?assertNot(ecai_autonomy_controller:eligible(#{status=>Status})) ||
        Status<-[rejected,published,publishing,reconcile_required,approved]].

recovery_status_preserves_denials_instead_of_reporting_ok_test() ->
    Ref=make_ref(),Mon=erlang:monitor(process,self()),
    S=#{recovery=>#{ref=>Ref,monitor=>Mon},last_recovery=>undefined},
    Summary=#{seen=>5,eligible=>5,approved=>0,blocked=>5,skipped=>0,
        filtered=>0,filtered_reasons=>#{},blocked_reasons=>#{budget_exhausted=>5},
        results=>[#{receipt_id=>binary:copy(<<"a">>,64),attempt=>1,
            status=>blocked,reason=>budget_exhausted,unexpected_body=><<"private">>}],
        unexpected_prompt=><<"private">>},
    {noreply,Updated}=ecai_autonomy_controller:handle_info(
        {worker_result,Ref,recovery,{ok,Summary}},S),
    Report=maps:get(last_recovery,Updated),
    ?assertEqual(blocked,maps:get(status,Report)),
    ?assertEqual(#{budget_exhausted=>5},maps:get(blocked_reasons,Report)),
    ?assertEqual(0,maps:get(approved,Report)),
    ?assertEqual(false,maps:is_key(unexpected_prompt,Report)),
    [R]=maps:get(results,Report),?assertEqual(false,maps:is_key(unexpected_body,R)),
    ?assertEqual(undefined,maps:get(recovery,Updated)),
    ?assert(is_integer(maps:get(last_recovery_at_ms,Updated))).

recovery_status_distinguishes_filtered_receipts_from_idle_test() ->
    Ref=make_ref(),Mon=erlang:monitor(process,self()),
    S=#{recovery=>#{ref=>Ref,monitor=>Mon}},
    Summary=#{seen=>2,eligible=>0,approved=>0,blocked=>0,skipped=>0,
        filtered=>2,filtered_reasons=>#{attempt_limit=>1,retry_cooldown=>1},
        blocked_reasons=>#{},results=>[]},
    {noreply,Updated}=ecai_autonomy_controller:handle_info(
        {worker_result,Ref,recovery,{ok,Summary}},S),
    ?assertMatch(#{status:=deferred,filtered_reasons:=#{attempt_limit:=1,retry_cooldown:=1}},
        maps:get(last_recovery,Updated)).

restart_preserves_pause_and_exact_build_checkpoint_test() ->
    Root=filename:join("/tmp","ecai-controller-"++integer_to_list(erlang:unique_integer([positive]))),
    Opts=#{state_root=>Root,interval_ms=>60000},
    {ok,P}=ecai_autonomy_controller:start_link(Opts),
    try
        ok=ecai_autonomy_controller:pause(),
        J=#{id=><<"job">>,state=>building,grant_id=><<"grant">>,grant_revision=>2,
            review_id=><<"review">>,created_at=>1,build_commit=><<"exact-commit">>},
        ok=dets:insert(ecai_autonomy_jobs,{{job,<<"job">>},J}),ok=dets:sync(ecai_autonomy_jobs),
        ?assertEqual({error,not_current_worker},
            ecai_autonomy_controller:checkpoint(<<"job">>,#{build_commit=><<"unowned-change">>})),
        gen_server:stop(P),
        {ok,P2}=ecai_autonomy_controller:start_link(Opts),
        try
            ?assertEqual(true,maps:get(paused,ecai_autonomy_controller:status())),
            {ok,Saved}=ecai_autonomy_controller:job(<<"job">>),
            ?assertEqual(building,maps:get(state,Saved)),
            ?assertEqual(<<"exact-commit">>,maps:get(build_commit,Saved)),
            ?assertEqual({error,not_current_worker},ecai_autonomy_controller:checkpoint(<<"missing">>,#{}))
        after gen_server:stop(P2) end
    after case is_process_alive(P) of true->gen_server:stop(P);false->ok end,file:del_dir_r(Root) end.

monitoring_receipts_coalesce_then_retry_finalization_test() ->
    with_receipt_controller(fun(C) ->
        Id=maps:get(id,C), Future=erlang:system_time(millisecond)+60000,
        write_receipt(C,healthy,Future,true),
        cycle_to(Id,monitoring),
        ?assertEqual(1,event_count(Id,<<"deployment_result">>)),
        ?assertEqual(0,event_count(Id,<<"source_sync_pending">>)),
        cycle_to(Id,monitoring),
        ?assertEqual(1,event_count(Id,<<"deployment_result">>)),
        write_receipt(C,healthy,0,true),
        cycle_to(Id,finalizing),
        ?assertEqual(2,event_count(Id,<<"deployment_result">>)),
        %% Unavailable release-memory and source-sync services must not replace
        %% an authenticated healthy outcome with an orchestration exception.
        ?assertEqual(1,event_count(Id,<<"release_baseline_pending">>)),
        ?assertEqual(1,event_count(Id,<<"source_sync_pending">>)),
        {ok,Pending}=ecai_autonomy_controller:job(Id),
        ?assert(maps:get(next_at,Pending)>erlang:system_time(second)),
        ?assertEqual(healthy,maps:get(status,maps:get(deployment_receipt,Pending))),
        {ok,_}=ecai_autonomy_policy:revoke(maps:get(grant_id,C),maps:get(owner_token,C)),
        save_fixture_job(Pending#{next_at=>0}),
        cycle_to(Id,finalizing),
        ?assertEqual(2,event_count(Id,<<"release_baseline_pending">>)),
        ?assertEqual(2,event_count(Id,<<"source_sync_pending">>)),
        ?assertEqual(2,event_count(Id,<<"deployment_result">>)),
        {ok,Audit}=ecai_workflow_journal:export(Id),
        ?assertEqual(ok,ecai_workflow_journal:verify(Audit))
    end).

durable_finalization_checkpoints_survive_controller_restart_test() ->
    with_receipt_controller(fun(C) ->
        Id=maps:get(id,C),write_receipt(C,healthy,0,true),
        cycle_to(Id,finalizing),
        {ok,J}=ecai_autonomy_controller:job(Id),
        %% Crash boundary after both side effects were durably checkpointed,
        %% before the final healthy state was written.
        save_fixture_job(J#{baseline_recorded=>true,source_synced=>true,next_at=>0}),
        ok=gen_server:stop(ecai_autonomy_controller),
        {ok,_}=ecai_autonomy_controller:start_link(maps:get(controller_options,C)),
        cycle_to(Id,healthy),
        ?assertEqual(1,event_count(Id,<<"release_finalized">>)),
        ?assertEqual(1,event_count(Id,<<"release_baseline_pending">>)),
        ?assertEqual(1,event_count(Id,<<"source_sync_pending">>))
    end).

controller_crash_does_not_leave_authority_workers_running_test() ->
    with_receipt_controller(fun(_C) ->
        ok=sys:suspend(ecai_autonomy_policy),
        try
            ecai_autonomy_controller:run_now(),
            S=await_workers(100),
            Workers=[maps:get(pid,maps:get(K,S))||K<-[worker,recovery]],
            Monitors=[{P,erlang:monitor(process,P)}||P<-Workers],
            Controller=whereis(ecai_autonomy_controller),unlink(Controller),
            CMon=erlang:monitor(process,Controller),exit(Controller,kill),
            receive {'DOWN',CMon,process,Controller,killed}->ok after 1000->error(controller_survived) end,
            lists:foreach(fun({P,Mon})->
                receive {'DOWN',Mon,process,P,_}->ok after 1000->error(worker_outlived_controller) end,
                ?assertNot(is_process_alive(P))
            end,Monitors)
        after sys:resume(ecai_autonomy_policy) end
    end).

revocation_and_pause_still_collect_monitoring_rollback_test() ->
    with_receipt_controller(fun(C) ->
        Id=maps:get(id,C),
        write_receipt(C,healthy,erlang:system_time(millisecond)+60000,true),
        cycle_to(Id,monitoring),
        {ok,_}=ecai_autonomy_policy:revoke(maps:get(grant_id,C),maps:get(owner_token,C)),
        ?assertEqual({error,no_active_grant},ecai_autonomy_policy:active()),
        ?assertEqual(true,maps:get(paused,ecai_autonomy_controller:status())),
        write_receipt(C,rolled_back,0,true),
        cycle_to(Id,rolled_back),
        {ok,J}=ecai_autonomy_controller:job(Id),
        ?assertEqual(rolled_back,maps:get(status,maps:get(deployment_receipt,J))),
        ?assertEqual(2,event_count(Id,<<"deployment_result">>)),
        ?assertEqual(0,event_count(Id,<<"source_sync_pending">>))
    end).

forged_outcome_never_marks_deployment_healthy_test() ->
    with_receipt_controller(fun(C) ->
        Id=maps:get(id,C),write_receipt(C,healthy,0,false),
        cycle_to(Id,reconcile_required),
        {ok,J}=ecai_autonomy_controller:job(Id),
        ?assertEqual(invalid_receipt,maps:get(error,J)),
        ?assertEqual(0,event_count(Id,<<"deployment_result">>)),
        ?assertEqual(0,event_count(Id,<<"source_sync_pending">>))
    end).

with_receipt_controller(Fun) ->
    Root=filename:join("/tmp","ecai-controller-outcome-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Out=filename:join(Root,"outbox"),ok=filelib:ensure_dir(filename:join(Out,"keep")),
    KeyFile=filename:join(Root,"request.key"),Key=crypto:strong_rand_bytes(32),
    ok=file:write_file(KeyFile,Key),ok=file:change_mode(KeyFile,8#600),
    Env=[autonomy_state_root,autonomy_git,autonomy_delivery],
    Old=[{K,application:get_env(ecai,K)}||K<-Env],
    application:set_env(ecai,autonomy_state_root,filename:join(Root,"recovery")),
    application:set_env(ecai,autonomy_git,#{enabled=>false}),
    application:set_env(ecai,autonomy_delivery,#{enabled=>false}),
    Owner=crypto:strong_rand_bytes(32),GrantId = <<"controller-owner">>,Id = <<"controller-job">>,
    RequestId=binary:copy(<<"a">>,64),
    try
        {ok,_}=ecai_workflow_journal:start_link(#{state_root=>filename:join(Root,"journal")}),
        {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>filename:join(Root,"policy"),owner_token=>Owner}),
        Grant=#{id=>GrantId,owner=><<"owner">>,enabled=>true,actions=>#{sync_repository=>true},
            scope=>#{node=>atom_to_binary(node(),utf8),repo_root=>unicode:characters_to_binary(Root),
                remote_url=><<"https://example.invalid/fixture.git">>,canonical_ref=><<"refs/heads/main">>}},
        {ok,G}=ecai_autonomy_policy:install(Grant,Owner),
        ControllerOpts=#{state_root=>filename:join(Root,"controller"),interval_ms=>60000},
        {ok,_}=ecai_autonomy_controller:start_link(ControllerOpts),
        ok=ecai_autonomy_controller:pause(),
        Request=#{request_id=>RequestId,outbox=>Out,request_key_file=>KeyFile},
        J=#{id=>Id,state=>submitted,grant_id=>GrantId,grant_revision=>maps:get(revision,G),
            repo_root=>unicode:characters_to_binary(Root),request=>Request,created_at=>1},
        ok=dets:insert(ecai_autonomy_jobs,{{job,Id},J}),ok=dets:sync(ecai_autonomy_jobs),
        Fun(#{id=>Id,grant_id=>GrantId,owner_token=>Owner,request_id=>RequestId,key=>Key,
            outbox=>Out,controller_options=>ControllerOpts})
    after
        lists:foreach(fun stop/1,[ecai_autonomy_controller,ecai_autonomy_policy,ecai_workflow_journal]),
        lists:foreach(fun({K,{ok,V}})->application:set_env(ecai,K,V);
                         ({K,undefined})->application:unset_env(ecai,K) end,Old),
        file:del_dir_r(Root)
    end.

write_receipt(C,Status,Until,Valid) ->
    R=#{request_id=>maps:get(request_id,C),status=>Status,monitor_until=>Until,
        release_id=>binary:copy(<<"b">>,64),commit=>binary:copy(<<"c">>,40)},
    Payload=term_to_binary(R,[deterministic]),
    Mac=case Valid of true->crypto:mac(hmac,sha256,maps:get(key,C),Payload);false-><<0:256>> end,
    File=filename:join(maps:get(outbox,C),binary_to_list(maps:get(request_id,C))++".receipt"),
    ok=file:write_file(File,term_to_binary(#{payload=>Payload,mac=>Mac})).
cycle_to(Id,Expected) -> ecai_autonomy_controller:run_now(),await_state(Id,Expected,200).
await_state(Id,Expected,0) ->
    erlang:error({controller_state_timeout,Expected,ecai_autonomy_controller:job(Id)});
await_state(Id,Expected,N) ->
    {ok,J}=ecai_autonomy_controller:job(Id),S=ecai_autonomy_controller:status(),
    case {maps:get(state,J),maps:get(release_busy,S),maps:get(recovery_busy,S)} of
        {Expected,false,false}->ok;
        _->timer:sleep(10),await_state(Id,Expected,N-1)
    end.
event_count(Id,Type) ->
    {ok,Events}=ecai_workflow_journal:events(Id),
    length([ok||E<-Events,maps:get(<<"type">>,maps:get(event,E),undefined)=:=Type]).
stop(Name) -> case whereis(Name) of undefined->ok;_->gen_server:stop(Name) end.
save_fixture_job(J) ->
    ok=dets:insert(ecai_autonomy_jobs,{{job,maps:get(id,J)},J}),ok=dets:sync(ecai_autonomy_jobs).
await_workers(0) -> error(workers_not_started);
await_workers(N) ->
    S=sys:get_state(ecai_autonomy_controller),
    case {maps:get(worker,S),maps:get(recovery,S)} of
        {#{pid:=_},#{pid:=_}}->S;
        _->timer:sleep(10),await_workers(N-1)
    end.
