-module(ecai_autonomy_operator_policy_tests).
-include_lib("eunit/include/eunit.hrl").

owner_authentication_precedes_operator_changes_test()->fixture(fun(_Dir,Token)->
    Before=sys:get_state(ecai_autonomy_policy),
    ?assertEqual(ok,ecai_autonomy_policy:owner_authorized(Token)),
    ?assertEqual({error,owner_capability_required},ecai_autonomy_policy:owner_authorized(<<"wrong">>)),
    ?assertEqual({error,owner_capability_required},
        ecai_autonomy_policy:install_if_revision(grant(),0,<<"wrong">>)),
    ?assertEqual({error,owner_capability_required},
        ecai_autonomy_policy:update_limits(<<"operator">>,1,#{inference_retry_daily=>100},<<"wrong">>)),
    ?assertEqual({error,owner_capability_required},
        ecai_autonomy_policy:revoke_if_revision(<<"operator">>,1,<<"wrong">>)),
    ?assertEqual(Before,sys:get_state(ecai_autonomy_policy)),
    ?assertEqual({error,no_active_grant},ecai_autonomy_policy:active())
end).

owner_capability_is_redacted_from_status_and_crash_format_test()->fixture(fun(_Dir,Token)->
    {ok,_}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),
    Public=term_to_binary(ecai_autonomy_policy:status()),
    ?assertEqual(nomatch,binary:match(Public,Token)),
    ?assertEqual(nomatch,binary:match(Public,crypto:hash(sha256,Token))),
    Formatted=ecai_autonomy_policy:format_status(#{
        state=>#{owner_hash=>crypto:hash(sha256,Token)},
        message=>{update_limits,<<"operator">>,1,#{},Token},
        reason=>{crashed,Token},log=>[{received,Token}],system_state=>running}),
    ?assertEqual(#{state=>redacted,message=>redacted,reason=>redacted,log=>[],
                  system_state=>running},Formatted),
    ?assertEqual(nomatch,binary:match(term_to_binary(Formatted),Token)),
    ?assertEqual(nomatch,binary:match(term_to_binary(sys:get_status(ecai_autonomy_policy)),Token))
end).

profile_approval_checks_revision_and_reuses_identical_live_grant_test()->fixture(fun(_Dir,Token)->
    ?assertEqual({error,invalid_expected_revision},
        ecai_autonomy_policy:install_if_revision(grant(),undefined,Token)),
    ?assertEqual({error,stale_grant_revision},
        ecai_autonomy_policy:install_if_revision(grant(),1,Token)),
    {ok,G}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),
    ?assertEqual(1,maps:get(revision,G)),
    Before=sys:get_state(ecai_autonomy_policy),Journal=events(),
    ?assertEqual({error,stale_grant_revision},
        ecai_autonomy_policy:install_if_revision(grant(),0,Token)),
    ?assertEqual({ok,G},ecai_autonomy_policy:install_if_revision(grant(),1,Token)),
    ?assertEqual(Before,sys:get_state(ecai_autonomy_policy)),
    ?assertEqual(Journal,events())
end).

profile_approval_cannot_create_second_active_identity_test()->fixture(fun(_Dir,Token)->
    {ok,G}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),
    ?assertEqual({error,different_active_grant},ecai_autonomy_policy:install_if_revision(
        (grant())#{id=><<"second-owner">>},0,Token)),
    ?assertEqual({ok,G},ecai_autonomy_policy:active()),
    ?assertEqual({error,grant_not_found},ecai_autonomy_policy:get(<<"second-owner">>))
end).

limits_are_allowlisted_bounded_and_may_pause_new_reservations_test()->fixture(fun(_Dir,Token)->
    {ok,G}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),Id=maps:get(id,G),
    Before=sys:get_state(ecai_autonomy_policy),
    Invalid=[#{},#{daily_actions=>-1},#{inference_retry_daily=>1000001},
        #{inference_retry_daily=><<"100">>},#{inference_retry_per_incident=>5},
        #{enabled=>true},#{daily_actions=>100,actions=>#{repair=>true}}],
    [?assertEqual({error,invalid_limit_patch},ecai_autonomy_policy:update_limits(Id,1,P,Token))||P<-Invalid],
    ?assertEqual(Before,sys:get_state(ecai_autonomy_policy)),
    {ok,Paused}=ecai_autonomy_policy:update_limits(Id,1,#{inference_retry_daily=>0},Token),
    ?assertEqual(2,maps:get(revision,Paused)),
    ?assertEqual({error,budget_exhausted},reserve(Paused,<<"new">>)),
    ?assertEqual(true,maps:get(enabled,Paused))
end).

concurrent_operator_edits_compare_inside_authority_test()->fixture(fun(_Dir,Token)->
    {ok,G}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),Id=maps:get(id,G),
    Parent=self(),
    [spawn(fun()->Parent!{edit_result,ecai_autonomy_policy:update_limits(
        Id,1,#{inference_retry_daily=>N},Token)} end)||N<-[20,30]],
    Results=[receive {edit_result,R}->R after 5000->error(edit_timeout) end||_<-[1,2]],
    ?assertEqual(1,length([ok||{ok,#{revision:=2}}<-Results])),
    ?assertEqual(1,length([ok||{error,stale_grant_revision}<-Results])),
    {ok,Live}=ecai_autonomy_policy:active(),?assertEqual(2,maps:get(revision,Live)),
    ?assertEqual(4,length(events()))
end).

budget_edit_preserves_scope_usage_and_restart_state_test()->fixture(fun(Dir,Token)->
    {ok,G}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),Id=maps:get(id,G),
    [{ok,_}=reserve(G,integer_to_binary(N))||N<-lists:seq(1,10)],
    #{data:=D}=sys:get_state(ecai_autonomy_policy),
    ?assertEqual({error,budget_exhausted},reserve(G,<<"eleven">>)),
    {ok,Edited}=ecai_autonomy_policy:update_limits(Id,1,
        #{inference_retry_daily=>100,daily_actions=>200},Token),
    ?assertEqual(2,maps:get(revision,Edited)),
    ?assertEqual(maps:with([scope,actions,recovery,protected_paths,expires_at_ms],G),
                 maps:with([scope,actions,recovery,protected_paths,expires_at_ms],Edited)),
    ?assertEqual(1,maps:get(inference_retry_per_incident,maps:get(limits,Edited))),
    #{data:=D2}=sys:get_state(ecai_autonomy_policy),
    ?assertEqual(maps:get(counters,D),maps:get(counters,D2)),
    ?assertEqual(maps:get(reservations,D),maps:get(reservations,D2)),
    #{budgets:=[Budget]}=ecai_autonomy_policy:status(),
    ?assertEqual(#{used=>10,limit=>100,remaining=>90},maps:get(inference_retry_daily,Budget)),
    Before=sys:get_state(ecai_autonomy_policy),Journal=events(),
    ?assertEqual({ok,Edited},ecai_autonomy_policy:update_limits(Id,2,
        #{inference_retry_daily=>100,daily_actions=>200},Token)),
    ?assertEqual(Before,sys:get_state(ecai_autonomy_policy)),?assertEqual(Journal,events()),
    ok=gen_server:stop(ecai_autonomy_policy),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Dir,owner_token=>Token}),
    ?assertEqual({ok,Edited},ecai_autonomy_policy:active()),
    ?assertEqual([Budget],maps:get(budgets,ecai_autonomy_policy:status())),
    ?assertEqual({error,stale_grant_revision},
        ecai_autonomy_policy:update_limits(Id,1,#{inference_retry_daily=>10},Token))
end).

revoked_grant_cannot_be_reenabled_by_budget_editor_test()->fixture(fun(_Dir,Token)->
    {ok,G}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),Id=maps:get(id,G),
    ?assertEqual({error,stale_grant_revision},ecai_autonomy_policy:revoke_if_revision(Id,2,Token)),
    {ok,Revoked}=ecai_autonomy_policy:revoke_if_revision(Id,1,Token),
    ?assertEqual(false,maps:get(enabled,Revoked)),
    ?assertEqual({error,grant_inactive},
        ecai_autonomy_policy:update_limits(Id,2,#{inference_retry_daily=>100},Token)),
    ?assertEqual({error,stale_grant_revision},
        ecai_autonomy_policy:install_if_revision(grant(),1,Token)),
    ?assertEqual({ok,Revoked},ecai_autonomy_policy:revoke_if_revision(Id,2,Token)),
    {ok,Reauthorized}=ecai_autonomy_policy:install_if_revision(grant(),2,Token),
    ?assertEqual(3,maps:get(revision,Reauthorized)),?assertEqual(true,maps:get(enabled,Reauthorized))
end).

expired_grant_cannot_be_renewed_by_budget_editor_test()->fixture(fun(_Dir,Token)->
    {ok,G}=ecai_autonomy_policy:install_if_revision(
        (grant())#{expires_at_ms=>erlang:system_time(millisecond)-1000},0,Token),
    ?assertEqual({error,grant_inactive},ecai_autonomy_policy:update_limits(
        maps:get(id,G),1,#{daily_actions=>200},Token)),
    ?assertEqual({error,no_active_grant},ecai_autonomy_policy:active())
end).

pending_audit_cannot_be_bypassed_by_budget_editor_test()->fixture(fun(_Dir,Token)->
    {ok,G}=ecai_autonomy_policy:install_if_revision(grant(),0,Token),Id=maps:get(id,G),
    sys:replace_state(ecai_autonomy_policy,fun(S)->
        D=maps:get(data,S),S#{data=>D#{pending_audit=>#{Id=>1}}}
    end),
    ?assertEqual({error,grant_inactive},
        ecai_autonomy_policy:update_limits(Id,1,#{daily_actions=>200},Token)),
    ?assertEqual(2,length(events()))
end).

grant()->#{id=><<"operator">>,owner=><<"local-owner">>,enabled=>true,
    scope=>#{node=>atom_to_binary(node(),utf8)},
    actions=>#{inference_retry=>true,inference_drain=>true},
    limits=>#{daily_actions=>100,inference_retry_daily=>10,inference_retry_per_incident=>1},
    recovery=>#{enabled=>true,provider_nodes=>[<<"ollama_pro">>],
        accept_duplicate_inference_cost=>true,drain_orphans=>true,max_attempts_per_receipt=>2}}.
reserve(G,I)->ecai_autonomy_policy:reserve(maps:get(id,G),maps:get(revision,G),inference_retry,
    #{action_id=>I,workflow_id=>I,incident_id=>I,node=>atom_to_binary(node(),utf8),
      provider_node=><<"ollama_pro">>}).
events()->{ok,Events}=ecai_workflow_journal:events(<<"owner-grant:operator">>),Events.
fixture(F)->
    Root=filename:join("/tmp","ecai-operator-policy-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Token=crypto:strong_rand_bytes(32),Old=application:get_env(ecai,autonomy_delivery),
    application:set_env(ecai,autonomy_delivery,#{enabled=>false}),
    {ok,_}=ecai_workflow_journal:start_link(#{state_root=>Root}),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Root,owner_token=>Token}),
    try F(Root,Token)
    after
        [case whereis(M) of undefined->ok;_->gen_server:stop(M) end||M<-[ecai_autonomy_policy,ecai_workflow_journal]],
        case Old of {ok,V}->application:set_env(ecai,autonomy_delivery,V);undefined->application:unset_env(ecai,autonomy_delivery) end,
        file:del_dir_r(Root)
    end.
