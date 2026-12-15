-module(ecai_autonomy_console_tests).
-include_lib("eunit/include/eunit.hrl").

snapshot_redacts_credentials_and_keeps_budget_and_inactive_grant_test()->fixture(fun()->
    S=getv(settings),C=maps:get(config,S),[N]=maps:get(<<"connections">>,C),
    putv(settings,S#{config=>C#{<<"connections">>=>[N#{<<"api_key">>=><<"NEVER-SHOW">>} ]}}),
    Snapshot=ecai_autonomy_console:snapshot(),
    P=maps:get(providers,Snapshot),[Public]=maps:get(connections,P),
    ?assertNot(maps:is_key(<<"api_key">>,Public)),
    ?assertNot(maps:is_key(<<"credential_ref">>,Public)),
    ?assertEqual(<<"vault">>,maps:get(<<"auth_type">>,Public)),
    [PoolNode]=maps:get(nodes,maps:get(pool,P)),
    ?assertEqual(#{code=>ollama_request_failed,phase=>response_headers,reason=>timeout},
        maps:get(last_request_error,PoolNode)),
    Controller=maps:get(controller,maps:get(doctor,Snapshot)),
    ?assertMatch([#{revision:=4,enabled:=false}],maps:get(grants,maps:get(authorization,Controller))),
    ?assertEqual(#{inference_retry_daily=>#{used=>10,limit=>10,remaining=>0}},
        hd(maps:get(budgets,maps:get(authorization,Controller)))),
    B=term_to_binary(Snapshot),?assertEqual(nomatch,binary:match(B,<<"NEVER-SHOW">>)),
    ?assertEqual(nomatch,binary:match(B,<<"SECRET-REF">>)),
    putv(fail_status,true),
    ?assertMatch(#{providers:={error,operator_service_unavailable}},ecai_autonomy_console:snapshot())
end).

owner_proof_is_required_before_effects_test()->fixture(fun()->
    ?assertEqual({error,owner_capability_required},ecai_autonomy_console:update_provider(
        <<"local">>,7,#{<<"enabled">>=>true},<<"wrong">>)),
    ?assertEqual({error,owner_capability_required},ecai_autonomy_console:probe_provider(<<"local">>,7,<<"wrong">>)),
    ?assertEqual({error,owner_capability_required},ecai_autonomy_console:control(pause,<<"wrong">>)),
    ?assertEqual([],getv(events)),?assertEqual(0,getv(updates)),?assertEqual(0,getv(probes))
end).

provider_edit_preserves_endpoint_credentials_and_unedited_fields_test()->fixture(fun()->
    Before=getv(settings),C0=maps:get(config,Before),[N0]=maps:get(<<"connections">>,C0),
    Edit=#{<<"default_model">>=><<"new-model">>,<<"max_inflight">>=>3},
    ?assertEqual({ok,#{id=><<"local">>,revision=>8,reused=>false,reconciled=>false}},
        ecai_autonomy_console:update_provider(<<"local">>,7,Edit,proof())),
    New=getv(settings),[N1]=maps:get(<<"connections">>,maps:get(config,New)),
    ?assertEqual(maps:merge(N0,Edit),N1),
    ?assertEqual(maps:without([<<"connections">>],C0),
        maps:without([<<"connections">>],maps:get(config,New))),
    [Intent,Done]=getv(events),?assertEqual(intent,maps:get(phase,Intent)),
    ?assertEqual(completed,maps:get(phase,Done)),
    ?assertEqual(nomatch,binary:match(term_to_binary(getv(events)),<<"SECRET-REF">>)),
    ?assertEqual({ok,#{id=><<"local">>,revision=>8,reused=>true,reconciled=>false}},
        ecai_autonomy_console:update_provider(<<"local">>,8,Edit,proof())),
    ?assertEqual(1,getv(updates))
end).

stale_and_invalid_provider_edits_have_no_effect_test()->fixture(fun()->
    ?assertEqual({error,stale_revision},ecai_autonomy_console:update_provider(
        <<"local">>,6,#{<<"enabled">>=>true},proof())),
    [?assertEqual({error,unexpected_fields},ecai_autonomy_console:update_provider(
        <<"local">>,7,#{K=><<"forbidden">>},proof())) || K<-
        [<<"host">>,<<"api_key">>,<<"auth_type">>,<<"credential_ref">>,<<"provider">>]],
    ?assertEqual({error,integer_out_of_range},ecai_autonomy_console:update_provider(
        <<"local">>,7,#{<<"max_inflight">>=>1000},proof())),
    ?assertEqual({error,invalid_roles},ecai_autonomy_console:update_provider(
        <<"local">>,7,#{<<"roles">>=>[<<"shell">>]},proof())),
    ?assertEqual([],getv(events)),?assertEqual(0,getv(updates))
end).

provider_edit_waits_for_active_or_interrupted_recovery_drain_test()->fixture(fun()->
    putv(recovery_busy,true),
    Edit=#{<<"enabled">>=>true},
    ?assertEqual({error,recovery_in_progress},ecai_autonomy_console:update_provider(<<"local">>,7,Edit,proof())),
    putv(recovery_busy,false),S=getv(settings),
    Actor= <<"autonomy:inference-drain:",(binary:copy(<<"a">>,64))/binary>>,
    putv(settings,S#{updated_by=>Actor}),
    ?assertEqual({error,recovery_restoration_pending},ecai_autonomy_console:update_provider(<<"local">>,7,Edit,proof())),
    putv(settings,S#{updated_by=><<Actor/binary,":restore">>}),
    ?assertMatch({ok,#{revision:=8}},ecai_autonomy_console:update_provider(<<"local">>,7,Edit,proof()))
end).

lost_reply_is_reconciled_only_against_exact_durable_operation_test()->fixture(fun()->
    putv(update_mode,commit_then_exit),
    ?assertMatch({ok,#{revision:=8,reconciled:=true}},
        ecai_autonomy_console:update_provider(<<"local">>,7,#{<<"enabled">>=>true},proof())),
    ?assertEqual(completed,maps:get(phase,lists:last(getv(events))))
end).

another_writers_state_is_not_claimed_as_success_test()->fixture(fun()->
    putv(update_mode,other_commit_then_exit),
    ?assertEqual({error,update_outcome_unknown},
        ecai_autonomy_console:update_provider(<<"local">>,7,#{<<"enabled">>=>true},proof())),
    ?assertEqual(unknown,maps:get(phase,lists:last(getv(events))))
end).

unavailable_registry_after_lost_reply_is_journaled_as_unknown_test()->fixture(fun()->
    putv(update_mode,exit_with_unavailable_status),
    ?assertEqual({error,update_outcome_unknown},ecai_autonomy_console:update_provider(
        <<"local">>,7,#{<<"enabled">>=>true},proof())),
    ?assertEqual(unknown,maps:get(phase,lists:last(getv(events))))
end).

unexpected_success_reply_is_journaled_as_unknown_test()->fixture(fun()->
    putv(update_mode,unexpected_success),
    ?assertEqual({error,update_outcome_unknown},ecai_autonomy_console:update_provider(
        <<"local">>,7,#{<<"enabled">>=>true},proof())),
    ?assertEqual(unknown,maps:get(phase,lists:last(getv(events))))
end).

post_commit_audit_failure_is_reported_explicitly_test()->fixture(fun()->
    putv(journal_failure,completed),
    ?assertEqual({error,provider_change_committed_audit_pending},
        ecai_autonomy_console:update_provider(<<"local">>,7,#{<<"enabled">>=>true},proof())),
    ?assertEqual(8,maps:get(revision,getv(settings)))
end).

intent_audit_failure_prevents_provider_write_test()->fixture(fun()->
    putv(journal_failure,intent),
    ?assertEqual({error,operator_journal_unavailable},
        ecai_autonomy_console:update_provider(<<"local">>,7,#{<<"enabled">>=>true},proof())),
    ?assertEqual(0,getv(updates)),?assertEqual(7,maps:get(revision,getv(settings)))
end).

probe_displays_discovery_result_without_secret_or_generation_claim_test()->fixture(fun()->
    {ok,R}=ecai_autonomy_console:probe_provider(<<"local">>,7,proof()),
    ?assertEqual(false,maps:get(generation_tested,R)),
    ?assertEqual([<<"test-model">>],maps:get(models,R)),
    ?assertNot(maps:is_key(api_key,R)),?assertNot(maps:is_key(response_body,R)),
    ?assertEqual(1,getv(probes)),?assertEqual(0,getv(updates))
end).

grant_preview_rejects_unknown_and_wrong_node_scope_test()->fixture(fun()->
    G=grant(),?assertMatch({ok,_},ecai_autonomy_console:preview_grant(G)),
    ?assertEqual({error,unexpected_fields},ecai_autonomy_console:preview_grant(G#{secret=><<"NEVER-SHOW">>})),
    ?assertEqual({error,unexpected_fields},ecai_autonomy_console:preview_grant(G#{recovery=>
        (maps:get(recovery,G))#{api_key=><<"NEVER-SHOW">>}})),
    ?assertEqual({error,node_scope_mismatch},ecai_autonomy_console:preview_grant(G#{scope=>#{node=><<"wrong@host">>}}))
end).

fixed_owner_commands_delegate_without_returning_proof_test()->fixture(fun()->
    ?assertEqual(ok,ecai_autonomy_console:owner_status(proof())),
    ?assertEqual({error,unsupported_action},ecai_autonomy_console:control(arbitrary_mfa,proof())),
    ?assertEqual({ok,#{action=>pause,status=>requested}},ecai_autonomy_console:control(pause,proof())),
    ?assertEqual({ok,#{action=>resume,status=>requested}},ecai_autonomy_console:control(resume,proof())),
    {ok,B}=ecai_autonomy_console:update_budget(<<"owner">>,1,#{inference_retry_daily=>100},proof()),
    ?assertEqual(2,maps:get(revision,B)),
    {ok,A}=ecai_autonomy_console:approve(grant(),1,proof()),?assertEqual(2,maps:get(revision,A)),
    {ok,R}=ecai_autonomy_console:revoke(<<"owner">>,1,proof()),?assertEqual(false,maps:get(enabled,R)),
    ?assertEqual(nomatch,binary:match(term_to_binary([B,A,R]),proof()))
end).

workflow_projection_is_bounded_and_redacts_nested_diagnostics_test()->fixture(fun()->
    {ok,Events}=ecai_autonomy_console:workflow(<<"test-workflow">>),
    ?assertEqual(200,length(Events)),
    ?assertEqual(nomatch,binary:match(term_to_binary(Events),<<"NEVER-SHOW">>)),
    ?assertMatch({error,invalid_workflow_id},ecai_autonomy_console:workflow(<<>>))
end).

workflow_preserves_release_rollback_and_nft_evidence_without_opaque_payloads_test()->fixture(fun()->
    Payload=#{<<"type">>=><<"deployment_result">>,<<"state">>=><<"rolled_back">>,
        <<"artifact_sha256">>=><<"artifact-hash">>,<<"manifest_sha256">>=><<"manifest-hash">>,
        <<"cid">>=><<"bafy-public">>,<<"tx_hash">>=><<"th_public">>,
        <<"manifest_uri">>=><<"ipfs://bafy-public">>,<<"previous_release">>=><<"healthy-release">>,
        <<"receipt">>=>#{<<"status">>=><<"rolled_back">>,<<"release_id">>=><<"healthy-release">>,
            <<"journal_hash">>=><<"checkpoint">>,<<"token_id">>=>27,<<"confirmations">>=>6,
            <<"required_confirmations">>=>3,<<"transaction">>=><<"NEVER-SHOW">>,
            <<"mac">>=><<"NEVER-SHOW">>,<<"response_body">>=><<"NEVER-SHOW">>},
        <<"request">>=>#{<<"request_id">>=><<"request">>,<<"package_id">>=><<"candidate">>,
            <<"key_file">>=><<"NEVER-SHOW">>},
        <<"checks">>=>[#{<<"name">>=><<"eunit">>,<<"status">>=><<"passed">>,
            <<"evidence_sha256">>=><<"test-hash">>,<<"output">>=><<"NEVER-SHOW">>}],
        <<"transaction">>=><<"NEVER-SHOW">>},
    ok=meck:expect(ecai_workflow_journal,events,fun(_)->{ok,[#{event=>Payload}]} end),
    {ok,[#{event:=E}]}=ecai_autonomy_console:workflow(<<"release-workflow">>),
    ?assertEqual(<<"rolled_back">>,maps:get(<<"state">>,E)),
    [?assertEqual(maps:get(K,Payload),maps:get(K,E))||K<-[<<"artifact_sha256">>,
        <<"manifest_sha256">>,<<"cid">>,<<"tx_hash">>,<<"manifest_uri">>,<<"previous_release">>]],
    R=maps:get(<<"receipt">>,E),?assertEqual(27,maps:get(<<"token_id">>,R)),
    ?assertEqual(6,maps:get(<<"confirmations">>,R)),
    ?assertEqual(<<"checkpoint">>,maps:get(<<"journal_hash">>,R)),
    ?assertEqual(<<"request">>,maps:get(<<"request_id">>,maps:get(<<"request">>,E))),
    ?assertEqual(nomatch,binary:match(term_to_binary(E),<<"NEVER-SHOW">>))
end).

real_disabled_provider_edit_is_persisted_without_network_test_()->{timeout,30,fun()->
    Root="/tmp/ecai-console-registry-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    Old=application:get_env(ecai,code_model_nodes),TermKey={ecai_llm_settings,active},
    OldTerm=persistent_term:get(TermKey,absent),
    application:set_env(ecai,code_model_nodes,[#{id=><<"local">>,provider=>ollama,
        enabled=>false,host=>"127.0.0.1",port=>11434,default_model=><<"fixture">>}]),
    ok=meck:new(ecai_autonomy_policy,[passthrough,non_strict,no_link]),
    ok=meck:expect(ecai_autonomy_policy,owner_authorized,fun(P)->
        case P=:=proof() of true->ok;false->{error,owner_capability_required} end end),
    ok=meck:new(ecai_autonomy_controller,[passthrough,non_strict,no_link]),
    ok=meck:expect(ecai_autonomy_controller,status,fun()->#{recovery_busy=>false} end),
    File=filename:join(Root,"registry/settings.json"),
    try
        {ok,_}=ecai_workflow_journal:start_link(#{state_root=>Root}),
        {ok,_}=ecai_llm_settings:start_link(#{file=>File}),
        {ok,_}=ecai_ollama_pool:start_link(#{state_root=>Root}),
        #{revision:=0,config:=Initial}=ecai_llm_settings:status(),
        [Before]=maps:get(<<"connections">>,Initial),
        Edit=#{<<"timeout_ms">>=>600000,<<"max_inflight">>=>3},
        ?assertMatch({ok,#{revision:=1}},ecai_autonomy_console:update_provider(<<"local">>,0,Edit,proof())),
        #{config:=Current}=ecai_llm_settings:status(),
        [After]=maps:get(<<"connections">>,Current),
        ?assertEqual(maps:merge(Before,Edit),After),
        ?assertEqual(false,maps:get(<<"enabled">>,After)),
        ?assertEqual({error,stale_revision},ecai_autonomy_console:update_provider(<<"local">>,0,Edit,proof())),
        #{nodes:=[PoolNode],active_leases:=0}=ecai_ollama_pool:status(),
        ?assertEqual(false,maps:get(enabled,PoolNode)),
        ?assertEqual(0,maps:get(selections,PoolNode)),
        ok=gen_server:stop(ecai_llm_settings),
        {ok,_}=ecai_llm_settings:start_link(#{file=>File}),
        #{revision:=1,config:=Restored}=ecai_llm_settings:status(),
        ?assertEqual(Current,Restored),
        {ok,Ws}=ecai_workflow_journal:workflows(),[W]=Ws,
        {ok,Events}=ecai_workflow_journal:events(W),
        ?assertEqual([<<"intent">>,<<"completed">>],
            [maps:get(<<"phase">>,maps:get(event,E))||E<-Events])
    after
        [case whereis(M) of undefined->ok;_->gen_server:stop(M) end || M<-
            [ecai_ollama_pool,ecai_llm_settings,ecai_workflow_journal]],
        meck:unload(ecai_autonomy_controller),meck:unload(ecai_autonomy_policy),
        case Old of {ok,V}->application:set_env(ecai,code_model_nodes,V);
            undefined->application:unset_env(ecai,code_model_nodes) end,
        case OldTerm of absent->persistent_term:erase(TermKey);_->persistent_term:put(TermKey,OldTerm) end,
        file:del_dir_r(Root)
    end
end}.

proof()-> <<"owner-capability-for-console-tests">>.
grant()->#{id=><<"owner">>,owner=><<"operator">>,enabled=>true,
    scope=>#{node=>atom_to_binary(node(),utf8)},
    actions=>#{inference_retry=>true,inference_drain=>true},
    limits=>#{daily_actions=>100,inference_retry_daily=>10,inference_retry_per_incident=>1},
    recovery=>#{enabled=>true,provider_nodes=>[<<"local">>],accept_duplicate_inference_cost=>true,
        drain_orphans=>true,max_attempts_per_receipt=>2}}.
connection()->#{<<"id">>=><<"local">>,<<"provider">>=><<"ollama">>,<<"enabled">>=>false,
    <<"host">>=><<"127.0.0.1">>,<<"port">>=>11434,<<"transport">>=><<"tcp">>,
    <<"default_model">>=><<"test-model">>,<<"models">>=><<"all">>,<<"roles">>=>[<<"audit">>],
    <<"weight">>=>1,<<"max_inflight">>=>1,<<"timeout_ms">>=>600000,<<"connect_timeout_ms">>=>1000,
    <<"max_output_tokens">>=>null,<<"temperature">>=>null,
    <<"auth_type">>=><<"vault">>,<<"credential_ref">>=><<"SECRET-REF">>}.
settings()->#{revision=>7,updated_by=><<"operator">>,config=>#{<<"connections">>=>[connection()],
    <<"remote_roles">>=>[],<<"route_chat">>=>false,
    <<"runtime">>=>#{<<"health_interval_ms">>=>30000,<<"health_timeout_ms">>=>5000,
        <<"failure_threshold">>=>3,<<"queue_timeout_ms">>=>900000,<<"cluster_attempts">>=>3}},
    pool=>#{available=>true,active_leases=>0,nodes=>[
        #{id=><<"local">>,health=>healthy,inflight=>0,client_options=>#{auth=><<"NEVER-SHOW">>},
          last_request_error=>#{code=>ollama_request_failed,phase=>response_headers,
              reason=>timeout,response_body=><<"NEVER-SHOW">>}}]}}.
getv(K)->[{_,V}]=ets:lookup(console_fixture,K),V.
putv(K,V)->ets:insert(console_fixture,{K,V}),ok.
fixture(F)->
    T=ets:new(console_fixture,[named_table,public,set]),
    [putv(K,V)||{K,V}<-[{settings,settings()},{events,[]},{updates,0},{probes,0},
        {update_mode,normal},{recovery_busy,false},{journal_failure,none},{fail_status,false}]],
    Modules=[ecai_autonomy_policy,ecai_llm_settings,ecai_autonomy_controller,
        ecai_autonomy_setup,ecai_workflow_journal],
    [ok=meck:new(M,[passthrough,non_strict,no_link])||M<-Modules],
    try
        ok=meck:expect(ecai_autonomy_policy,owner_authorized,fun(P)->
            case P=:=proof() of true->ok;false->{error,owner_capability_required} end end),
        ok=meck:expect(ecai_autonomy_policy,active,fun()->{ok,(grant())#{revision=>1}} end),
        ok=meck:expect(ecai_autonomy_policy,update_limits,fun(Id,Rev,Patch,P)->
            true=P=:=proof(),<<"owner">>=Id,1=Rev,
            {ok,(grant())#{revision=>2,limits=>maps:merge(maps:get(limits,grant()),Patch)}} end),
        ok=meck:expect(ecai_autonomy_policy,install_if_revision,fun(G,1,P)->
            true=P=:=proof(),{ok,G#{revision=>2}} end),
        ok=meck:expect(ecai_autonomy_policy,revoke_if_revision,fun(<<"owner">>,1,P)->
            true=P=:=proof(),{ok,(grant())#{revision=>2,enabled=>false}} end),
        ok=meck:expect(ecai_llm_settings,status,fun()->
            case getv(fail_status) of true->error({upstream,<<"NEVER-SHOW">>});false->getv(settings) end end),
        ok=meck:expect(ecai_llm_settings,update,fun(Body,Actor)->
            putv(updates,getv(updates)+1),S=getv(settings),
            case maps:get(<<"revision">>,Body)=:=maps:get(revision,S) of
                false->{error,stale_revision};
                true->New=S#{revision=>maps:get(revision,S)+1,config=>maps:get(<<"config">>,Body),updated_by=>Actor},
                    case getv(update_mode) of
                        normal->putv(settings,New),{ok,New};
                        commit_then_exit->putv(settings,New),exit({timeout,<<"NEVER-SHOW">>});
                        other_commit_then_exit->putv(settings,New#{updated_by=><<"other">>}),exit(timeout);
                        exit_with_unavailable_status->putv(fail_status,true),exit(timeout);
                        unexpected_success->{ok,#{revision=>-1}}
                    end
            end end),
        ok=meck:expect(ecai_llm_settings,probe,fun(#{<<"revision">>:=7,<<"id">>:=Id})->
            putv(probes,getv(probes)+1),{ok,#{id=>Id,revision=>7,models=>[<<"test-model">>],
                generation_tested=>false,elapsed_ms=>5,api_key=><<"NEVER-SHOW">>,response_body=><<"NEVER-SHOW">>}} end),
        ok=meck:expect(ecai_autonomy_controller,status,fun()->#{recovery_busy=>getv(recovery_busy)} end),
        ok=meck:expect(ecai_autonomy_controller,pause,fun()->ok end),
        ok=meck:expect(ecai_autonomy_controller,run_now,fun()->ok end),
        ok=meck:expect(ecai_autonomy_controller,jobs,fun()->{ok,[#{id=><<"job">>,state=>waiting,
            request=>#{request_key_file=><<"NEVER-SHOW">>},error=>{timeout,<<"NEVER-SHOW">>}}]} end),
        ok=meck:expect(ecai_autonomy_setup,resume,fun()->{ok,running} end),
        ok=meck:expect(ecai_autonomy_setup,doctor,fun()->#{node=>node(),services=>#{},
            active_leases=>0,startup_config=>{ok,<<"NEVER-SHOW">>},controller=>#{
                last_error=>{upstream,<<"NEVER-SHOW">>},authorization=>#{
                    owner_token=><<"NEVER-SHOW">>,grants=>[#{id=><<"old">>,revision=>4,enabled=>false}],
                    budgets=>[#{inference_retry_daily=>#{used=>10,limit=>10,remaining=>0}}]}}} end),
        ok=meck:expect(ecai_workflow_journal,status,fun()->#{sequence=>10,head=><<"hash">>,signing_enabled=>true,key=><<"NEVER-SHOW">>} end),
        ok=meck:expect(ecai_workflow_journal,append,fun(_W,E)->
            case maps:get(phase,E,none)=:=getv(journal_failure) of
                true->{error,{journal_unavailable,<<"NEVER-SHOW">>}};
                false->putv(events,getv(events)++[E]),{ok,E}
            end end),
        ok=meck:expect(ecai_workflow_journal,events,fun(_)->{ok,[#{sequence=>N,event=>#{
            type=>inference_retry_blocked,reason=>#{code=>timeout,response_body=><<"NEVER-SHOW">>},
            unexpected_body=><<"NEVER-SHOW">>}}||N<-lists:seq(1,300)]} end),
        F()
    after [meck:unload(M)||M<-lists:reverse(Modules)],ets:delete(T) end.
