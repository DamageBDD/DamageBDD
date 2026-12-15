-module(ecai_autonomy_policy_tests).
-include_lib("eunit/include/eunit.hrl").

owner_capability_test() -> with_policy(fun(_Dir,_Token) ->
    ?assertEqual({error,no_active_grant},ecai_autonomy_policy:active()),
    ?assertEqual({error,owner_capability_required},ecai_autonomy_policy:install(grant(),<<"actor:admin">>)),
    ?assertEqual({error,grant_not_found},ecai_autonomy_policy:get(<<"owner">>))
end).

standing_grant_audited_test() -> with_policy(fun(_Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    ?assertEqual(1,maps:get(revision,G)),
    ?assert(lists:member(<<"apps/ecai/src/ecai_autonomy_policy.erl">>,maps:get(protected_paths,G))),
    {ok,Events}=ecai_workflow_journal:events(<<"owner-grant:owner">>),
    ?assertEqual(2,length(Events)),
    ?assertEqual(<<"completed">>,maps:get(<<"phase">>,maps:get(event,lists:last(Events)))),
    ?assertEqual({ok,G},ecai_autonomy_policy:active())
end).

scope_and_revision_test() -> with_policy(fun(_Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    C=context(<<"a">>,<<"incident">>),
    ?assertEqual({error,stale_grant_revision},reserve(G#{revision=>2},C)),
    ?assertEqual({error,scope_mismatch},reserve(G,maps:remove(node,C))),
    ?assertEqual({error,scope_mismatch},reserve(G,C#{provider_node=><<"ungranted">>})),
    ?assertEqual({error,scope_mismatch},reserve(G,C#{node=><<"other@host">>})),
    ?assertMatch({ok,_},reserve(G,C))
end).

reservation_idempotent_and_bound_test() -> with_policy(fun(_Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    C=context(<<"once">>,<<"incident">>),
    {ok,Permit}=reserve(G,C),
    ?assertEqual({ok,Permit},reserve(G,C)),
    ?assertEqual({error,action_id_conflict},reserve(G,C#{workflow_id=><<"changed">>})),
    ?assertEqual({error,budget_exhausted},reserve(G,C#{action_id=><<"second">>}))
end).

check_does_not_reserve_test() -> with_policy(fun(_Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    C=context(<<"a">>,<<"incident">>),
    {ok,P}=ecai_autonomy_policy:check(maps:get(id,G),maps:get(revision,G),inference_retry,C),
    ?assertEqual(false,maps:get(reserved,P)),
    ?assertEqual(0,maps:get(reservation_count,ecai_autonomy_policy:status())),
    ?assertMatch({ok,_},reserve(G,C))
end).

budget_status_is_read_only_and_distinguishes_action_counts_test() -> with_policy(fun(_Dir,Token) ->
    G0=grant(),
    {ok,G}=ecai_autonomy_policy:install(G0#{
        actions=>#{inference_retry=>true,inference_drain=>true},
        recovery=>(maps:get(recovery,G0))#{drain_orphans=>true},
        limits=>#{daily_actions=>3,inference_retry_daily=>2}},Token),
    Before=sys:get_state(ecai_autonomy_policy),
    JournalBefore=ecai_workflow_journal:status(),
    #{budgets:=[B0],budgets_truncated:=false,reservation_count:=0}=ecai_autonomy_policy:status(),
    ?assertEqual(#{used=>0,limit=>2,remaining=>2},maps:get(inference_retry_daily,B0)),
    ?assertEqual(Before,sys:get_state(ecai_autonomy_policy)),
    ?assertEqual(JournalBefore,ecai_workflow_journal:status()),
    C=context(<<"once">>,<<"receipt">>),
    {ok,P}=reserve(G,C),?assertEqual({ok,P},reserve(G,C)),
    {ok,_}=action(G,inference_drain,context(<<"drain">>,<<"pool">>)),
    #{budgets:=[B1],reservation_count:=2}=ecai_autonomy_policy:status(),
    ?assertEqual(#{used=>1,limit=>2,remaining=>1},maps:get(inference_retry_daily,B1)),
    ?assertEqual(#{used=>2,limit=>3,remaining=>1},maps:get(daily_actions,B1)),
    ?assertEqual(maps:get(id,G),maps:get(grant_id,B1)),
    ?assertEqual(maps:get(revision,G),maps:get(revision,B1)),
    ?assertEqual((maps:get(effective_utc_day,B1)+1)*86400000,maps:get(next_reset_at_ms,B1)),
    ?assertEqual(maps:get(next_reset_at_ms,B1),calendar:rfc3339_to_system_time(
        binary_to_list(maps:get(next_reset_at,B1)),[{unit,millisecond}])),
    After=sys:get_state(ecai_autonomy_policy),
    ?assertEqual(B1,hd(maps:get(budgets,ecai_autonomy_policy:status()))),
    ?assertEqual(After,sys:get_state(ecai_autonomy_policy))
end).

budget_status_uses_persisted_monotonic_day_test() -> with_policy(fun(Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    ok=gen_server:stop(ecai_autonomy_policy),
    File=filename:join(Dir,"owner-policy.state"),
    {ok,Data}=ecai_autonomy_store:read(File,#{}),
    FutureDay=erlang:system_time(second) div 86400+2,
    Id=maps:get(id,G),
    Counters=#{ecai_autonomy_store:digest([Id,daily,FutureDay])=>4,
        ecai_autonomy_store:digest([Id,inference_retry,FutureDay])=>3},
    ok=ecai_autonomy_store:write(File,Data#{last_day=>FutureDay,counters=>Counters}),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Dir,owner_token=>Token}),
    #{budgets:=[B]}=ecai_autonomy_policy:status(),
    ?assertEqual(FutureDay,maps:get(effective_utc_day,B)),
    ?assertEqual(#{used=>3,limit=>10,remaining=>7},maps:get(inference_retry_daily,B)),
    ?assertEqual(#{used=>4,limit=>100,remaining=>96},maps:get(daily_actions,B)),
    {ok,_}=reserve(G,context(<<"new">>,<<"new-receipt">>)),
    #{budgets:=[B2]}=ecai_autonomy_policy:status(),
    ?assertEqual(#{used=>4,limit=>10,remaining=>6},maps:get(inference_retry_daily,B2))
end).

budget_survives_restart_and_grant_revision_test() -> with_policy(fun(Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    C=context(<<"a">>,<<"incident">>),
    {ok,P}=reserve(G,C),
    #{budgets:=[Before]}=ecai_autonomy_policy:status(),
    ok=gen_server:stop(ecai_autonomy_policy),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Dir,owner_token=>Token}),
    ?assertEqual({ok,P},reserve(G,C)),
    ?assertEqual([Before],maps:get(budgets,ecai_autonomy_policy:status())),
    {ok,G2}=ecai_autonomy_policy:install(grant(),Token),
    ?assertEqual(2,maps:get(revision,G2)),
    ?assertEqual([Before#{revision=>2}],maps:get(budgets,ecai_autonomy_policy:status())),
    ?assertEqual({error,budget_exhausted},reserve(G2,C#{action_id=><<"new-after-revision">>}))
end).

revocation_blocks_old_permit_test() -> with_policy(fun(_Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    C=context(<<"a">>,<<"incident">>),
    {ok,_}=reserve(G,C),
    {ok,_}=ecai_autonomy_policy:revoke(maps:get(id,G),Token),
    ?assertEqual({error,grant_inactive},reserve(G,C)),
    ?assertEqual({error,no_active_grant},ecai_autonomy_policy:active())
end).

external_revocation_transport_test() -> with_policy(fun(Dir,Token) ->
    Inbox=filename:join(Dir,"executor-inbox"),ok=file:make_dir(Inbox),
    KeyFile=filename:join(Dir,"executor.key"),ok=file:write_file(KeyFile,crypto:strong_rand_bytes(32)),
    ok=file:change_mode(KeyFile,8#600),
    with_delivery(#{enabled=>true,inbox=>Inbox,request_key_file=>KeyFile},fun()->
        {ok,G}=ecai_autonomy_policy:install(grant(),Token),
        ?assertEqual({ok,[]},file:list_dir(Inbox)),
        ?assertEqual({error,owner_capability_required},ecai_autonomy_policy:revoke(maps:get(id,G),<<"wrong">>)),
        ?assertEqual({ok,[]},file:list_dir(Inbox)),
        {ok,G2}=ecai_autonomy_policy:install(grant(),Token),
        ?assertEqual(submitted,maps:get(external_revocation,G2)),
        {ok,[Name]}=file:list_dir(Inbox),
        {ok,Bytes}=file:read_file(filename:join(Inbox,Name)),
        Envelope=binary_to_term(Bytes,[safe]),Payload=binary_to_term(maps:get(payload,Envelope),[safe]),
        ?assertEqual(1,maps:get(grant_revision,Payload)),
        {ok,Revoked}=ecai_autonomy_policy:revoke(maps:get(id,G2),Token),
        ?assertEqual(submitted,maps:get(external_revocation,Revoked)),
        ?assertEqual(false,maps:get(enabled,Revoked)),
        {ok,Names}=file:list_dir(Inbox),?assertEqual(2,length(Names)),
        {ok,Events}=ecai_workflow_journal:events(<<"owner-grant:owner">>),
        ?assertEqual(<<"submitted">>,maps:get(<<"external_revocation">>,maps:get(event,lists:last(Events))))
    end)
end).

external_transport_failure_still_revokes_test() -> with_policy(fun(_Dir,Token) ->
    with_delivery(#{enabled=>true},fun()->
        {ok,G}=ecai_autonomy_policy:install(grant(),Token),
        {ok,Revoked}=ecai_autonomy_policy:revoke(maps:get(id,G),Token),
        ?assertEqual(pending,maps:get(external_revocation,Revoked)),
        ?assertEqual(false,maps:get(enabled,Revoked)),
        ?assertEqual({error,grant_inactive},reserve(G,context(<<"a">>,<<"incident">>)))
    end)
end).

unavailable_journal_does_not_prevent_revocation_test() -> with_policy(fun(_Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    ok=gen_server:stop(ecai_workflow_journal),
    {ok,Revoked}=ecai_autonomy_policy:revoke(maps:get(id,G),Token),
    ?assertEqual(false,maps:get(enabled,Revoked)),
    ?assertEqual(pending,maps:get(audit_status,Revoked)),
    ?assertEqual({error,grant_inactive},reserve(G,context(<<"a">>,<<"incident">>)))
end).

protected_path_and_git_ref_test() -> with_policy(fun(_Dir,Token) ->
    G0=grant(), Scope=maps:get(scope,G0),
    {ok,G}=ecai_autonomy_policy:install(G0#{actions=>#{build_patch=>true,push_review=>true,promote_ref=>true},
        scope=>Scope#{repo_root=><<"/srv/damage-source">>,remote_url=><<"git@example:damage.git">>,
            review_prefix=><<"refs/heads/ecai/reviews/">>,canonical_ref=><<"refs/heads/main">>}},Token),
    C=(context(<<"build">>,<<"patch">>))#{repo_root=><<"/srv/damage-source">>,
        paths=>[<<"apps/ecai/src/ecai_autonomy_policy.erl">>]},
    ?assertEqual({error,scope_mismatch},action(G,build_patch,C)),
    ?assertEqual({error,scope_mismatch},action(G,build_patch,C#{paths=>[<<"../escape">>]})),
    ?assertMatch({ok,_},action(G,build_patch,C#{paths=>[<<"apps/ecai/src/ecai_math.erl">>]})),
    Push=(maps:remove(paths,C))#{action_id=><<"push">>,remote_url=><<"git@example:damage.git">>,
        ref=><<"refs/heads/main">>},
    ?assertEqual({error,scope_mismatch},action(G,push_review,Push)),
    ?assertMatch({ok,_},action(G,push_review,Push#{ref=><<"refs/heads/ecai/reviews/a">>})),
    ?assertEqual({error,scope_mismatch},action(G,promote_ref,Push#{ref=><<"refs/heads/other">>}))
end).

mint_fee_reserved_once_test() -> with_policy(fun(_Dir,Token) ->
    G0=grant(),Scope=maps:get(scope,G0),
    NFT=#{network_id=><<"ae_mainnet">>,contract_id=><<"ct_release">>,recipient=><<"ak_owner">>,issuer=><<"ak_issuer">>},
    {ok,G}=ecai_autonomy_policy:install(G0#{actions=>#{mint_release=>true},scope=>Scope#{nft=>NFT},
        nft=>#{max_fee_aettos=>100},limits=>#{mint_release_daily_fee_aettos=>100}},Token),
    C=maps:merge(context(<<"mint">>,<<"release">>),NFT#{release_id=><<"digest">>,
        manifest_uri=><<"ipfs://manifest">>,fee_max_aettos=>100}),
    {ok,P}=action(G,mint_release,C),
    ?assertEqual({ok,P},action(G,mint_release,C)),
    ?assertEqual({error,budget_exhausted},action(G,mint_release,C#{action_id=><<"mint-2">>})),
    ?assertEqual({error,scope_mismatch},action(G,mint_release,C#{recipient=><<"ak_other">>}))
end).

no_journal_no_grant_test() -> with_policy(fun(_Dir,Token) ->
    ok=gen_server:stop(ecai_workflow_journal),
    ?assertEqual({error,grant_journal_unavailable},ecai_autonomy_policy:install(grant(),Token)),
    ?assertEqual({error,no_active_grant},ecai_autonomy_policy:active())
end).

concurrent_budget_reservations_test() -> with_policy(fun(_Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    Parent=self(),
    [spawn(fun()->Parent!{reservation,reserve(G,context(integer_to_binary(N),<<"same-incident">>))} end)
        ||N<-lists:seq(1,12)],
    Results=[receive {reservation,R}->R after 5000->error(timeout) end||_<-lists:seq(1,12)],
    ?assertEqual(1,length([ok||{ok,_}<-Results])),
    ?assertEqual(11,length([ok||{error,budget_exhausted}<-Results]))
end).

interrupted_audit_stays_blocked_test() -> with_policy(fun(Dir,Token) ->
    {ok,G}=ecai_autonomy_policy:install(grant(),Token),
    ok=gen_server:stop(ecai_autonomy_policy),
    File=filename:join(Dir,"owner-policy.state"),
    {ok,Data}=ecai_autonomy_store:read(File,#{}),
    ok=ecai_autonomy_store:write(File,Data#{pending_audit=>#{maps:get(id,G)=>maps:get(revision,G)}}),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Dir,owner_token=>Token}),
    ?assertEqual({error,no_active_grant},ecai_autonomy_policy:active()),
    ?assertEqual({error,grant_inactive},reserve(G,context(<<"a">>,<<"incident">>))),
    {ok,_}=ecai_autonomy_policy:install((grant())#{id=><<"other">>},Token),
    ?assertEqual({error,grant_inactive},reserve(G,context(<<"b">>,<<"incident">>))),
    {ok,G2}=ecai_autonomy_policy:install(grant(),Token),
    ?assertMatch({ok,_},reserve(G2,context(<<"c">>,<<"incident">>)))
end).

local_seal_separate_from_publication_test() -> with_policy(fun(_Dir,Token) ->
    G0=grant(), Scope=maps:get(scope,G0),
    Local=G0#{actions=>#{seal_release=>true},scope=>Scope#{repo_root=><<"/srv/source">>}},
    {ok,G}=ecai_autonomy_policy:install(Local,Token),
    C=(context(<<"seal">>,<<"release">>))#{repo_root=><<"/srv/source">>},
    ?assertMatch({ok,_},ecai_autonomy_policy:check(maps:get(id,G),maps:get(revision,G),seal_release,C)),
    ?assertEqual({error,scope_mismatch},action(G,seal_release,C)),
    Bound=C#{release_id=>binary:copy(<<"a">>,64),commit=>binary:copy(<<"b">>,40)},
    ?assertMatch({ok,_},action(G,seal_release,Bound)),
    ?assertEqual({error,action_not_granted},action(G,publish_package,Bound)),
    ?assertEqual({error,invalid_grant},ecai_autonomy_policy:validate(Local#{actions=>#{publish_package=>true}}))
end).

grant_validation_test() ->
    G=grant(), R=maps:get(recovery,G),
    ?assertEqual({error,invalid_grant},ecai_autonomy_policy:validate(G#{recovery=>R#{provider_nodes=>[]}})),
    ?assertEqual({error,invalid_grant},ecai_autonomy_policy:validate(G#{recovery=>R#{accept_duplicate_inference_cost=>false}})),
    ?assertEqual({error,invalid_grant},ecai_autonomy_policy:validate(G#{actions=>#{arbitrary_shell=>true}})),
    ?assertEqual({error,invalid_grant},ecai_autonomy_policy:validate(G#{limits=>#{daily_actions=>-1}})).

grant() -> #{id=><<"owner">>,owner=><<"local-owner">>,enabled=>true,
    scope=>#{node=>atom_to_binary(node(),utf8)},actions=>#{inference_retry=>true},
    recovery=>#{provider_nodes=>[<<"ollama_pro">>],accept_duplicate_inference_cost=>true}}.
context(Action,Incident) -> #{action_id=>Action,workflow_id=><<"workflow">>,incident_id=>Incident,
    node=>atom_to_binary(node(),utf8),provider_node=><<"ollama_pro">>}.
reserve(G,C) -> action(G,inference_retry,C).
action(G,A,C) -> ecai_autonomy_policy:reserve(maps:get(id,G),maps:get(revision,G),A,C).

with_policy(Fun) ->
    Dir=filename:join("/tmp","ecai-authority-test-"++integer_to_list(erlang:unique_integer([positive]))),
    Token=crypto:strong_rand_bytes(32),
    {ok,_}=ecai_workflow_journal:start_link(#{state_root=>Dir}),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Dir,owner_token=>Token}),
    try Fun(Dir,Token)
    after
        stop(ecai_autonomy_policy),stop(ecai_workflow_journal),file:del_dir_r(Dir)
    end.
stop(Name) -> case whereis(Name) of undefined->ok; _->gen_server:stop(Name) end.
with_delivery(Config,Fun) ->
    Old=application:get_env(ecai,autonomy_delivery),
    application:set_env(ecai,autonomy_delivery,Config),
    try Fun()
    after case Old of
        {ok,V}->application:set_env(ecai,autonomy_delivery,V);
        undefined->application:unset_env(ecai,autonomy_delivery)
    end end.
