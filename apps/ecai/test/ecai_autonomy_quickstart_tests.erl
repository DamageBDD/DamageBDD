-module(ecai_autonomy_quickstart_tests).
-include_lib("eunit/include/eunit.hrl").

prepare_discovers_enabled_providers_without_granting_test()->fixture(fun(_Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    ?assertEqual([<<"ollama_pro">>],maps:get(providers,S)),
    ?assertEqual(undefined,whereis(ecai_autonomy_policy)),
    ?assertEqual({ok,S},ecai_autonomy_setup:recovery()),
    {ok,[G]}=file:consult(maps:get(grant_file,S)),
    ?assertEqual(false,maps:get(build_patch,maps:get(actions,G),false)),
    ?assertEqual(#{node=>atom_to_binary(node(),utf8)},maps:get(scope,G)),
    ?assertMatch({error,_},ecai_autonomy_setup:enable(S,yes)),
    ?assertEqual(undefined,whereis(ecai_autonomy_policy))
end).

enable_is_supervised_persistent_and_reuses_revision_test()->fixture(fun(_Root,Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,#{revision:=1,reused:=false,status:=running}}=
        ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    Policy=whereis(ecai_autonomy_policy),Journal=whereis(ecai_workflow_journal),
    ?assertEqual(false,application:get_env(ecai,autonomy_enabled,false)),
    ?assertEqual(true,application:get_env(ecai,autonomy_recovery_enabled,false)),
    ?assertEqual(undefined,whereis(ecai_code_review_queue)),
    {ok,#{revision:=1,reused:=true}}=ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    ?assertEqual(Policy,whereis(ecai_autonomy_policy)),
    ?assertEqual(Journal,whereis(ecai_workflow_journal)),
    ?assertEqual(true,maps:get(startup_saved,ecai_autonomy_setup:doctor())),
    ok=ecai_autonomy_controller:pause(),
    %% Reconstruct services with only the fixed persisted startup file.
    stop(Sup),
    [application:unset_env(ecai,K)||K<-[autonomy_recovery_enabled,autonomy_state_root,
        autonomy_owner_token_file,autonomy_journal_signing_key_file,autonomy_journal_key_id]],
    ok=ecai_autonomy_bootstrap:load(),
    {ok,Sup2}=supervisor:start_link({local,ecai_code_security_sup},ecai_autonomy_supervision_tests,[]),
    unlink(Sup2),
    try ok=ecai_code_security_sup:sync_autonomy(),
        ?assertMatch({ok,#{revision:=1}},ecai_autonomy_policy:active()),
        ?assertEqual(true,maps:get(paused,ecai_autonomy_controller:status()))
    after stop(Sup2) end
end).

invalid_journal_key_is_rejected_before_persisting_startup_test()->fixture(fun(_Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    Journal=filename:join(maps:get(key_directory,S),"journal.key"),
    ok=file:write_file(Journal,<<"truncated">>),
    ?assertEqual({error,private_key_file_required},
        ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost)),
    ?assertEqual({ok,absent},ecai_autonomy_bootstrap:read()),
    ?assertEqual(undefined,whereis(ecai_autonomy_policy)),
    ?assertEqual(false,application:get_env(ecai,autonomy_enabled,false))
end).

old_recovery_profile_cannot_restore_a_pre_ui_budget_test()->fixture(fun(_Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,_}=ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    {ok,Token}=file:read_file(maps:get(owner_token_file,S)),
    {ok,Edited}=ecai_autonomy_policy:update_limits(maps:get(grant_id,S),1,
        #{inference_retry_daily=>100,daily_actions=>200},Token),
    {ok,Boot}=ecai_autonomy_bootstrap:read(),Env=application:get_all_env(ecai),
    ?assertEqual({error,stale_recovery_profile},
        ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost)),
    ?assertEqual({ok,Edited},ecai_autonomy_policy:active()),
    ?assertEqual({ok,Boot},ecai_autonomy_bootstrap:read()),
    ?assertEqual(lists:sort(Env),lists:sort(application:get_all_env(ecai))),
    ?assertEqual(100,maps:get(inference_retry_daily,maps:get(limits,Edited)))
end).

old_recovery_profile_cannot_disable_full_maintenance_mode_test()->fixture(fun(Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,_}=ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    {ok,Token}=file:read_file(maps:get(owner_token_file,S)),
    {ok,G}=ecai_autonomy_policy:active(),Actions=maps:get(actions,G),Scope=maps:get(scope,G),
    Full=G#{actions=>Actions#{build_patch=>true},scope=>Scope#{repo_root=>list_to_binary(Root)}},
    {ok,Installed}=ecai_autonomy_policy:install_if_revision(Full,1,Token),
    {ok,Boot0}=ecai_autonomy_bootstrap:read(),
    Boot=Boot0#{autonomy_enabled=>true,autonomy_recovery_enabled=>false},
    ok=ecai_autonomy_bootstrap:save(Boot),ok=ecai_autonomy_bootstrap:apply_config(Boot),
    ?assertEqual({error,stale_recovery_profile},ecai_autonomy_setup:initialize(S)),
    ?assertEqual(true,application:get_env(ecai,autonomy_enabled,false)),
    ?assertEqual(false,application:get_env(ecai,autonomy_recovery_enabled,true)),
    ?assertEqual({ok,Boot},ecai_autonomy_bootstrap:read()),
    ?assertEqual({ok,Installed},ecai_autonomy_policy:active())
end).

full_upgrade_cannot_overwrite_an_interleaved_budget_edit_test()->fixture(fun(Root,_Sup)->
    ok=filelib:ensure_dir(filename:join([Root,"dets","keep"])),
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,_}=ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    {ok,Token}=file:read_file(maps:get(owner_token_file,S)),
    {ok,G}=ecai_autonomy_policy:active(),Id=maps:get(id,G),
    Actions=maps:get(actions,G),Scope=maps:get(scope,G),
    FullGrant=G#{actions=>Actions#{build_patch=>true},scope=>Scope#{repo_root=>list_to_binary(Root)}},
    GrantFile=filename:join(Root,"full-grant.config"),
    RuntimeFile=filename:join(Root,"runtime-repository.config"),
    ok=file:write_file(GrantFile,io_lib:format("~tp.~n",[FullGrant])),
    ok=file:write_file(RuntimeFile,io_lib:format("~tp.~n",[#{repository=>#{working_root=>list_to_binary(Root)}}])),
    Full=S#{mode=>full,grant_file=>GrantFile,runtime_repository_file=>RuntimeFile},
    ok=meck:new(ecai_code_runtime_config,[non_strict,no_link]),
    ok=meck:expect(ecai_code_runtime_config,update,fun(C)->{ok,C} end),
    ok=meck:new(ecai_autonomy_policy,[passthrough,no_link]),
    ok=meck:expect(ecai_autonomy_policy,get,fun(GrantId)->
        {ok,Displayed}=meck:passthrough([GrantId]),
        %% A second operator submits after setup has read its revision but
        %% before setup can install its prepared upgrade. The CAS must reject.
        {ok,_}=ecai_autonomy_policy:update_limits(GrantId,maps:get(revision,Displayed),
            #{inference_retry_daily=>100,daily_actions=>200},Token),
        {ok,Displayed}
    end),
    try
        ?assertEqual({error,stale_grant_revision},
            ecai_autonomy_setup:enable(Full,approve_standing_policy)),
        {ok,Live}=ecai_autonomy_policy:active(),
        ?assertEqual(Id,maps:get(id,Live)),?assertEqual(2,maps:get(revision,Live)),
        ?assertEqual(100,maps:get(inference_retry_daily,maps:get(limits,Live))),
        ?assertEqual(false,maps:get(build_patch,maps:get(actions,Live),false)),
        ?assertEqual(true,maps:get(paused,ecai_autonomy_controller:status()))
    after meck:unload(ecai_autonomy_policy),meck:unload(ecai_code_runtime_config) end
end).

recovery_enable_rechecks_the_freshly_read_live_profile_test()->fixture(fun(_Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,_}=ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    {ok,Token}=file:read_file(maps:get(owner_token_file,S)),
    ok=meck:new(ecai_autonomy_policy,[passthrough,no_link]),
    ok=meck:expect(ecai_autonomy_policy,get,fun(GrantId)->
        {ok,Old}=meck:passthrough([GrantId]),
        %% The editor wins after initialize's preflight, before enable's final
        %% live-profile read. A current revision does not make the old file new.
        ecai_autonomy_policy:update_limits(GrantId,maps:get(revision,Old),
            #{inference_retry_daily=>100,daily_actions=>200},Token)
    end),
    try
        ?assertEqual({error,stale_recovery_profile},
            ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost)),
        {ok,Live}=ecai_autonomy_policy:active(),
        ?assertEqual(2,maps:get(revision,Live)),
        ?assertEqual(100,maps:get(inference_retry_daily,maps:get(limits,Live)))
    after meck:unload(ecai_autonomy_policy) end
end).

conflicting_live_authority_configuration_is_not_replaced_test()->fixture(fun(_Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,_}=ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    {ok,[C]}=file:consult(maps:get(coordinator_file,S)),
    Altered=filename:join(filename:dirname(maps:get(coordinator_file,S)),"conflicting.config"),
    ok=file:write_file(Altered,io_lib:format("~tp.~n",[C#{autonomy_state_root=>"/different-root"}])),
    ?assertEqual({error,{live_configuration_conflict,autonomy_state_root}},
        ecai_autonomy_setup:initialize(S#{coordinator_file=>Altered})),
    ?assertMatch({ok,#{revision:=1}},ecai_autonomy_policy:active())
end).

different_live_grant_is_rejected_before_configuration_changes_test()->fixture(fun(_Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,_}=ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost),
    {ok,Before}=ecai_autonomy_bootstrap:read(),
    {ok,[G]}=file:consult(maps:get(grant_file,S)),
    {ok,[C]}=file:consult(maps:get(coordinator_file,S)),
    Dir=filename:dirname(maps:get(grant_file,S)),
    GrantFile=filename:join(Dir,"different-grant.config"),
    ConfigFile=filename:join(Dir,"different-coordinator.config"),
    ok=file:write_file(GrantFile,io_lib:format("~tp.~n",[G#{id=><<"different-owner-grant">>} ])),
    ok=file:write_file(ConfigFile,io_lib:format("~tp.~n",[C#{autonomy_interval_ms=>12345}])),
    Changed=S#{grant_file=>GrantFile,coordinator_file=>ConfigFile},
    ?assertEqual({error,different_active_grant_use_its_id},
        ecai_autonomy_setup:enable(Changed,accept_duplicate_inference_cost)),
    ?assertEqual({ok,Before},ecai_autonomy_bootstrap:read()),
    ?assertEqual(maps:get(autonomy_interval_ms,Before),application:get_env(ecai,autonomy_interval_ms,undefined)),
    ?assertMatch({ok,#{id:= <<"owner-local-maintenance">>,revision:=1}},ecai_autonomy_policy:active())
end).

recovery_approval_cannot_install_build_authority_test()->fixture(fun(Root,_Sup)->
    {ok,S}=ecai_autonomy_setup:recovery(),
    {ok,[G]}=file:consult(maps:get(grant_file,S)),
    Actions=maps:get(actions,G),Scope=maps:get(scope,G),
    Expanded=G#{actions=>Actions#{build_patch=>true},scope=>Scope#{repo_root=>list_to_binary(Root)}},
    ?assertMatch({ok,_},ecai_autonomy_policy:validate(Expanded)),
    ok=file:write_file(maps:get(grant_file,S),io_lib:format("~tp.~n",[Expanded])),
    ?assertEqual({error,recovery_profile_must_only_authorize_inference_recovery},
        ecai_autonomy_setup:enable(S,accept_duplicate_inference_cost)),
    ?assertEqual({ok,absent},ecai_autonomy_bootstrap:read()),
    ?assertEqual(undefined,whereis(ecai_autonomy_policy)),
    ?assertEqual(false,application:get_env(ecai,autonomy_recovery_enabled,false))
end).

fixture(F)->
    Root="/tmp/ecai-quickstart-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    ok=filelib:ensure_dir(filename:join([Root,"runtime","keep"])),
    Old=application:get_all_env(ecai),
    [application:unset_env(ecai,K)||{K,_}<-Old],
    application:set_env(ecai,autonomy_enabled,false),application:set_env(ecai,autonomy_interval_ms,60000),
    application:set_env(ecai,autonomy_state_root,filename:join(Root,"autonomy")),
    ok=meck:new(ecai_code_paths,[passthrough,no_link]),
    ok=meck:expect(ecai_code_paths,state_root,fun()->{ok,Root} end),
    ok=meck:new(ecai_ollama_pool,[passthrough,no_link]),
    ok=meck:expect(ecai_ollama_pool,status,fun()->#{active_leases=>0,
        nodes=>[#{id=><<"ollama_pro">>,enabled=>true,health=>healthy,inflight=>0},
                #{id=><<"local_disabled">>,enabled=>false,health=>unknown,inflight=>0}]} end),
    ok=meck:expect(ecai_ollama_pool,inference_receipts,fun(_)->
        {ok,#{receipts=>[],continuation=>done}} end),
    {ok,Sup}=supervisor:start_link({local,ecai_code_security_sup},ecai_autonomy_supervision_tests,[]),unlink(Sup),
    try F(Root,Sup)
    after stop(Sup),meck:unload(ecai_ollama_pool),meck:unload(ecai_code_paths),
        [application:unset_env(ecai,K)||{K,_}<-application:get_all_env(ecai)],
        [application:set_env(ecai,K,V)||{K,V}<-Old],file:del_dir_r(Root)
    end.
stop(P) -> case is_process_alive(P) of
    true->Ref=monitor(process,P),exit(P,shutdown),receive {'DOWN',Ref,process,P,_}->ok after 5000->error(stop_timeout) end;
    false->ok end.
