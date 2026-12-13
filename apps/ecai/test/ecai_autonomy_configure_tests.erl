-module(ecai_autonomy_configure_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

prepare_matching_configuration_test_()->{timeout,30,fun()->fixture(fun(Root,O)->
    Source=maps:get(source_repo,O),
    ok=file:write_file(filename:join(Source,"source.txt"),<<"operator uncommitted edit\n">>),
    {ok,S}=ecai_autonomy_configure:prepare(O),
    ?assertEqual(full,maps:get(mode,S)),?assertEqual(true,maps:get(source_dirty,S)),
    {ok,<<"committed source\n">>}=file:read_file(filename:join(maps:get(managed_repo,S),<<"source.txt">>)),
    {ok,<<"operator uncommitted edit\n">>}=file:read_file(filename:join(Source,"source.txt")),
    {ok,[G]}=file:consult(maps:get(grant_file,S)),
    {ok,[B]}=file:consult(maps:get(build_file,S)),
    {ok,[Coordinator]}=file:consult(maps:get(coordinator_file,S)),
    [{ecai,Env}]=Coordinator,
    {ok,[[{erm,[{maintenance,M}]}]]}=file:consult(maps:get(maintenance_file,S)),
    ?assertEqual(ecai_autonomy_builder:recipe_hash(B),maps:get(recipe_sha256,maps:get(build,G))),
    ?assertEqual(maps:get(platform,B),maps:with([os,arch,otp,nif_abi],maps:get(runtime,M))),
    ?assertEqual(false,maps:get(enabled,M)),?assertEqual(false,maps:get(allow_initial_install,M)),
    ?assertEqual(proplists:get_value(autonomy_trusted_release_keys,Env),maps:get(trusted_keys,M)),
    ?assertEqual(maps:get(selector,M),maps:get(selector,proplists:get_value(autonomy_delivery,Env))),
    ?assertEqual(maps:get(owner_token_file,S),proplists:get_value(autonomy_owner_token_file,Env)),
    ?assertEqual(maps:get(managed_repo,S),maps:get(repo_root,maps:get(scope,G))),
    ?assertNot(filelib:is_file(filename:join(maps:get(output_dir,S),<<"authorization.term">>))),
    ?assertEqual({ok,S},ecai_autonomy_configure:inspect(maps:get(output_dir,S))),
    {ok,#file_info{mode=Mode}}=file:read_link_info(maps:get(owner_token_file,S)),
    ?assertEqual(0,Mode band 8#077),
    {ok,Unit}=file:read_file(filename:join(maps:get(output_dir,S),<<"damage-ecai-build@.service">>)),
    ?assertNotEqual(nomatch,binary:match(Unit,list_to_binary(maps:get(erl,O)))),
    User=maps:get(coordinator_user,S),
    {ok,PolicyRule}=file:read_file(filename:join(maps:get(output_dir,S),<<"ecai-autonomy-build.rules">>)),
    ?assertNotEqual(nomatch,binary:match(PolicyRule,<<"subject.user === \"",User/binary,"\"">>)),
    {ok,RuntimeUnit}=file:read_file(filename:join(maps:get(output_dir,S),<<"damage-service.example.conf">>)),
    ?assertNotEqual(nomatch,binary:match(RuntimeUnit,<<"\nUser=",User/binary,"\n">>)),
    ?assertNot(filelib:is_dir(filename:join(Root,"authority")))
end) end}.

repeat_reuses_keys_and_checkout_test_()->{timeout,30,fun()->fixture(fun(_Root,O)->
    {ok,S}=ecai_autonomy_configure:prepare(O),
    {ok,Key}=file:read_file(maps:get(owner_token_file,S)),
    ?assertEqual({ok,S},ecai_autonomy_configure:prepare(O)),
    Source=maps:get(source_repo,O),
    ok=file:write_file(filename:join(Source,"source.txt"),<<"next committed source\n">>),
    git(Source,["add","source.txt"]),git(Source,["-c","user.name=Test","-c","user.email=test@localhost","commit","-m","advance"]),
    ?assertEqual({ok,S},ecai_autonomy_configure:prepare(O)),
    ?assertEqual({ok,Key},file:read_file(maps:get(owner_token_file,S))),
    ?assertEqual({ok,<<"committed source\n">>},file:read_file(filename:join(maps:get(managed_repo,S),<<"source.txt">>))),
    ?assertEqual({error,configuration_changed},ecai_autonomy_configure:prepare(O#{version_url=><<"http://localhost:9999/version">>}))
end) end}.

key_reuse_and_tamper_detection_test_()->{timeout,30,fun()->fixture(fun(Root,O)->
    {ok,S1}=ecai_autonomy_configure:prepare(O),
    {ok,Key}=file:read_file(maps:get(owner_token_file,S1)),
    O2=O#{output_dir=>filename:join(Root,"second"),existing_key_directory=>maps:get(key_directory,S1)},
    {ok,S2}=ecai_autonomy_configure:prepare(O2),
    ?assertEqual(maps:get(owner_token_file,S1),maps:get(owner_token_file,S2)),
    ?assertEqual({ok,Key},file:read_file(maps:get(owner_token_file,S2))),
    ok=file:write_file(maps:get(build_file,S2),<<"#{tampered => true}.\n">>),
    ?assertEqual({error,generated_file_changed},ecai_autonomy_configure:prepare(O2))
end) end}.

required_operator_facts_test_()->{timeout,30,fun()->fixture(fun(_Root,O)->
    ?assertEqual({error,{required_option,version_url}},ecai_autonomy_configure:prepare(maps:remove(version_url,O))),
    ?assertEqual({error,current_data_schema_required},ecai_autonomy_configure:prepare(
        O#{compatibility=>#{data_schema_min=>1,data_schema_max=>2,config_schema=>1}})),
    ?assertEqual({error,local_version_url_required},ecai_autonomy_configure:prepare(
        O#{version_url=><<"https://example.invalid/version">>})),
    ?assertNot(filelib:is_dir(maps:get(output_dir,O)))
end) end}.

authorization_uses_actual_accepted_revision_test_()->{timeout,30,fun()->fixture(fun(Root,O)->
    {ok,S}=ecai_autonomy_configure:prepare(O),
    {ok,[G]}=file:consult(maps:get(grant_file,S)),
    {ok,Cap}=file:read_file(maps:get(owner_token_file,S)),
    {ok,J}=ecai_workflow_journal:start_link(#{state_root=>filename:join(Root,"journal")}),
    {ok,P}=ecai_autonomy_policy:start_link(#{state_root=>filename:join(Root,"policy"),owner_token=>Cap}),
    try
        ?assertEqual({error,grant_not_found},ecai_autonomy_configure:authorization(maps:get(output_dir,S))),
        {ok,_}=ecai_autonomy_policy:install(G,Cap),
        {ok,Live}=ecai_autonomy_policy:install(G,Cap),
        ?assertEqual(2,maps:get(revision,Live)),
        {ok,A}=ecai_autonomy_configure:authorization(maps:get(output_dir,S)),
        ?assertEqual(2,maps:get(grant_revision,A)),
        {ok,B}=file:read_file(maps:get(file,A)),
        ?assertEqual(2,maps:get(grant_revision,binary_to_term(B,[safe]))),
        {ok,[[{erm,[{maintenance,MC}]}]]}=file:consult(maps:get(maintenance_file,A)),
        ?assertEqual(true,maps:get(enabled,MC)),
        ?assertEqual(false,maps:get(allow_initial_install,MC)),
        {ok,_}=ecai_autonomy_policy:revoke(maps:get(id,G),Cap),
        ?assertEqual({error,approved_profile_differs},ecai_autonomy_configure:authorization(maps:get(output_dir,S)))
    after gen_server:stop(P),gen_server:stop(J) end
end) end}.

nft_chain_values_are_explicit_and_consistent_test_()->{timeout,30,fun()->fixture(fun(_Root,O)->
    Scope=#{network_id=><<"ae_uat">>,contract_id=><<"ct_test">>,issuer=><<"ak_test">>,recipient=><<"ak_test">>},
    N=#{scope=>Scope,publish_public=>true,max_fee_aettos=>1000,daily_fee_aettos=>5000,
        chain=>#{confirmations=>3,gas_limit=>100,gas_price=>2,tx_fee_aettos=>10}},
    {ok,S}=ecai_autonomy_configure:prepare(O#{nft=>N}),
    {ok,[[{ecai,Env}]]}=file:consult(maps:get(coordinator_file,S)),
    Chain=proplists:get_value(release_nft,Env),
    ?assertEqual(true,maps:get(enabled,Chain)),
    ?assertEqual(Scope,maps:with(maps:keys(Scope),Chain)),
    ?assertEqual(100,maps:get(gas_limit,Chain))
end) end}.

recovery_upgrade_preserves_authority_and_persists_full_configuration_test_()->
{timeout,60,fun()->fixture(fun(Root,O)->
    upgrade_fixture(Root,O,fun()->
        {ok,Recovery}=ecai_autonomy_setup:recovery(),
        {ok,#{revision:=1,reused:=false,status:=running}}=
            ecai_autonomy_setup:enable(Recovery,accept_duplicate_inference_cost),
        Authority=whereis(ecai_autonomy_policy),Journal=whereis(ecai_workflow_journal),
        KeyDir=maps:get(key_directory,Recovery),Keys=key_snapshot(KeyDir),
        %% Full preparation discovers the repository/provider and inherits the
        %% running recovery identity, state root, capability and signing keys.
        FullOptions=maps:without([output_dir,state_root,provider_nodes,source_repo],O),
        {ok,Full}=ecai_autonomy_setup:full(FullOptions),
        ?assertEqual(path_binary(KeyDir),maps:get(key_directory,Full)),
        ?assertEqual(path_binary(maps:get(owner_token_file,Recovery)),maps:get(owner_token_file,Full)),
        ?assertEqual(maps:get(grant_id,Recovery),maps:get(grant_id,Full)),
        ?assertEqual([<<"ollama_pro">>],maps:get(provider_nodes,Full)),
        ?assertEqual(Keys,key_snapshot(KeyDir)),
        {ok,[Prepared]}=file:consult(maps:get(grant_file,Full)),
        {ok,RecoveryGrant}=ecai_autonomy_policy:active(),
        ?assertEqual(maps:get(owner,RecoveryGrant),maps:get(owner,Prepared)),
        ?assertEqual({error,approved_profile_differs},
            ecai_autonomy_configure:authorization(maps:get(output_dir,Full))),
        {ok,#{revision:=2,reused:=false,status:=configured_paused}}=
            ecai_autonomy_setup:enable(Full,approve_standing_policy),
        ?assertEqual(Authority,whereis(ecai_autonomy_policy)),
        ?assertEqual(Journal,whereis(ecai_workflow_journal)),
        ?assert(is_pid(whereis(ecai_code_review_queue))),
        ?assertEqual(true,maps:get(paused,ecai_autonomy_controller:status())),
        ?assertEqual(Keys,key_snapshot(KeyDir)),
        {ok,Boot}=ecai_autonomy_bootstrap:read(),
        ?assertEqual(true,maps:get(autonomy_enabled,Boot)),
        ?assertEqual(false,maps:get(autonomy_recovery_enabled,Boot)),
        ?assertEqual(path_binary(maps:get(state_root,Recovery)),maps:get(autonomy_state_root,Boot)),
        ?assertEqual(maps:get(owner_token_file,Full),maps:get(autonomy_owner_token_file,Boot)),
        {ok,[Runtime]}=file:consult(maps:get(runtime_repository_file,Full)),
        ?assertEqual(Runtime,application:get_env(ecai,configure_test_runtime,undefined)),
        Managed=maps:get(managed_repo,Full),
        ?assertEqual(Managed,maps:get(working_root,ecai_code_runtime_config:repository_config())),
        ?assertEqual(Managed,application:get_env(ecai,code_review_repo_root,undefined)),
        ?assertEqual({ok,Full},ecai_autonomy_setup:full(FullOptions)),
        ?assertEqual({error,configuration_changed},ecai_autonomy_setup:full(
            FullOptions#{version_url=><<"http://localhost:8081/version">>})),
        {ok,Authorized}=ecai_autonomy_configure:authorization(maps:get(output_dir,Full)),
        ?assertEqual(2,maps:get(grant_revision,Authorized)),
        {ok,AuthorizationBytes}=file:read_file(maps:get(file,Authorized)),
        ?assertEqual(2,maps:get(grant_revision,binary_to_term(AuthorizationBytes,[safe]))),
        Workflow= <<"owner-grant:",(maps:get(grant_id,Full))/binary>>,
        {ok,BeforeEvents}=ecai_workflow_journal:events(Workflow),
        {ok,BeforeGrant}=ecai_autonomy_policy:active(),
        ?assertEqual(1,meck:num_calls(ecai_autonomy_delivery,revoke_external,'_')),
        {ok,#{revision:=2,reused:=true,status:=configured_paused}}=
            ecai_autonomy_setup:enable(Full,approve_standing_policy),
        ?assertEqual({ok,BeforeGrant},ecai_autonomy_policy:active()),
        ?assertEqual({ok,BeforeEvents},ecai_workflow_journal:events(Workflow)),
        ?assertEqual(1,meck:num_calls(ecai_autonomy_delivery,revoke_external,'_')),
        ?assertEqual(true,maps:get(paused,ecai_autonomy_controller:status())),
        ?assertEqual(Keys,key_snapshot(KeyDir)),
        ?assertEqual({ok,Boot},ecai_autonomy_bootstrap:read())
    end)
end) end}.

direct_full_repeat_uses_original_resolution_after_enable_test_()->
{timeout,60,fun()->fixture(fun(Root,O)->
    upgrade_fixture(Root,O,fun()->
        Options=maps:without([output_dir,state_root,provider_nodes,source_repo],O),
        {ok,Full}=ecai_autonomy_setup:full(Options),
        KeyDir=maps:get(key_directory,Full),Keys=key_snapshot(KeyDir),
        ?assertEqual({ok,Full},ecai_autonomy_setup:full(Options)),
        {ok,#{revision:=1,status:=configured_paused}}=
            ecai_autonomy_setup:enable(Full,approve_standing_policy),
        ?assertEqual(maps:get(managed_repo,Full),
            maps:get(working_root,ecai_code_runtime_config:repository_config())),
        ?assertEqual(maps:get(owner_token_file,Full),
            application:get_env(ecai,autonomy_owner_token_file,undefined)),
        ?assertEqual({ok,Full},ecai_autonomy_setup:full(Options)),
        ?assertEqual(Keys,key_snapshot(KeyDir)),
        ?assertEqual({error,configuration_changed},ecai_autonomy_setup:full(
            Options#{source_repo=>maps:get(managed_repo,Full)})),
        ?assertEqual({error,configuration_changed},ecai_autonomy_setup:full(
            Options#{valid_days=>31})),
        ?assertMatch({ok,#{revision:=1}},ecai_autonomy_policy:active()),
        ?assertEqual(0,meck:num_calls(ecai_autonomy_delivery,revoke_external,'_'))
    end)
end) end}.

upgrade_fixture(Root,O,F)->
    Old=application:get_all_env(ecai),
    Priv=maps:with([autonomy_ecai_priv_dir,autonomy_erm_priv_dir],maps:from_list(Old)),
    [application:unset_env(ecai,K)||{K,_}<-Old],
    maps:foreach(fun(K,V)->application:set_env(ecai,K,V) end,Priv),
    application:set_env(ecai,autonomy_enabled,false),
    application:set_env(ecai,autonomy_delivery,#{enabled=>false}),
    application:set_env(ecai,autonomy_state_root,maps:get(state_root,O)),
    application:set_env(ecai,code_repo_root,maps:get(source_repo,O)),
    ok=filelib:ensure_dir(filename:join([Root,"runtime","keep"])),
    ok=filelib:ensure_dir(filename:join([Root,"dets","keep"])),
    Mocks=[ecai_code_paths,ecai_ollama_pool,ecai_code_runtime_config,ecai_autonomy_delivery],
    [ok=meck:new(M,case M of ecai_code_runtime_config->[non_strict,no_link];_->[passthrough,no_link] end)||M<-Mocks],
    ok=meck:expect(ecai_code_paths,state_root,fun()->{ok,Root} end),
    ok=meck:expect(ecai_ollama_pool,status,fun()->#{active_leases=>0,nodes=>[
        #{id=><<"ollama_pro">>,enabled=>true,health=>healthy,inflight=>0},
        #{id=><<"disabled_local">>,enabled=>false,health=>unknown,inflight=>0}]} end),
    ok=meck:expect(ecai_ollama_pool,inference_receipts,fun(_)->
        {ok,#{receipts=>[],continuation=>done}} end),
    ok=meck:expect(ecai_code_runtime_config,repository_config,fun()->
        #{working_root=>application:get_env(ecai,code_repo_root,undefined)} end),
    ok=meck:expect(ecai_code_runtime_config,update,fun(Config)->
        Repo=maps:get(repository,Config),Review=maps:get(review,Config),
        application:set_env(ecai,configure_test_runtime,Config),
        application:set_env(ecai,code_repo_root,maps:get(working_root,Repo)),
        application:set_env(ecai,code_review_repo_root,maps:get(repo_root,Review)),
        {ok,Config}
    end),
    %% Exercise the real policy change and audit journal without writing to a
    %% host maintenance inbox which this test intentionally has not installed.
    ok=meck:expect(ecai_autonomy_delivery,revoke_external,fun(_,_) ->ok end),
    {ok,Sup}=supervisor:start_link({local,ecai_code_security_sup},ecai_autonomy_supervision_tests,[]),
    unlink(Sup),
    try F()
    after
        Ref=monitor(process,Sup),exit(Sup,shutdown),
        receive {'DOWN',Ref,process,Sup,_}->ok after 5000->error(supervisor_did_not_stop) end,
        [meck:unload(M)||M<-lists:reverse(Mocks)],
        [application:unset_env(ecai,K)||{K,_}<-application:get_all_env(ecai)],
        [application:set_env(ecai,K,V)||{K,V}<-Old]
    end.

key_snapshot(Dir)->[{N,file:read_file(filename:join(Dir,N))}||N<-
    ["owner.cap","request.key","release.key","journal.key","public-keys.config"]].
path_binary(P)->unicode:characters_to_binary(P).

fixture(F)->
    Root="/tmp/ecai-configure-"++binary_to_list(string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Source=filename:join(Root,"developer"),ok=filelib:ensure_dir(filename:join(Source,"source.txt")),
    {ok,Cwd}=file:get_cwd(),
    Old=[{K,application:get_env(ecai,K)}||K<-[autonomy_ecai_priv_dir,autonomy_erm_priv_dir,autonomy_delivery]],
    application:set_env(ecai,autonomy_ecai_priv_dir,filename:join(Cwd,"apps/ecai/priv")),
    application:set_env(ecai,autonomy_erm_priv_dir,filename:join(Cwd,"apps/erm/priv")),
    application:set_env(ecai,autonomy_delivery,#{enabled=>false}),
    try
        git(Source,["init","-b","main"]),ok=file:write_file(filename:join(Source,"source.txt"),<<"committed source\n">>),
        git(Source,["add","source.txt"]),git(Source,["-c","user.name=Test","-c","user.email=test@localhost","commit","-m","base"]),
        git(Source,["remote","add","origin","https://example.invalid/damage.git"]),
        Rebar=filename:join(Root,"rebar3"),ok=file:write_file(Rebar,<<"#!/bin/sh\nprintf 'rebar3 fixture\\n'\n">>),ok=file:change_mode(Rebar,8#755),
        Erl=filename:join([code:root_dir(),"bin","erl"]),
        O=#{output_dir=>filename:join(Root,"prepared"),source_repo=>Source,
            git=>"/usr/bin/git",tar=>"/usr/bin/tar",erl=>Erl,rebar3=>Rebar,
            state_root=>filename:join(Root,"authority"),provider_nodes=>[<<"ollama_pro">>],
            version_url=><<"http://127.0.0.1:8080/version">>,
            compatibility=>#{data_schema_min=>1,data_schema_max=>1,config_schema=>1}},
        F(Root,O)
    after
        lists:foreach(fun({K,{ok,V}})->application:set_env(ecai,K,V);({K,undefined})->application:unset_env(ecai,K) end,Old),
        file:del_dir_r(Root)
    end.
git(Dir,Args)->{ok,B}=ecai_autonomy_command:run("/usr/bin/git",Args,#{cwd=>Dir}),B.
