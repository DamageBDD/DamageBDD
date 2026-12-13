-module(ecai_autonomy_delivery_tests).
-include_lib("eunit/include/eunit.hrl").

sealed_package_and_authenticated_handoff_test_() ->
    {timeout,30,fun() -> fixture(fun(Root,G,Build) ->
        W=hex(crypto:hash(sha256,<<"delivery-workflow">>)),
        {ok,P}=ecai_autonomy_delivery:prepare(Build,G,W),
        {ok,P}=ecai_autonomy_delivery:prepare(Build,G,W),
        Id=maps:get(release_id,P),Dir=maps:get(directory,P),
        {ok,JSON}=file:read_file(filename:join(Dir,<<"release.json">>)),
        {ok,E}=ecai_release_package:import(JSON),
        ?assertEqual(Id,maps:get(release_id,E)),
        {ok,_}=ecai_release_package:verify(E,application:get_env(ecai,autonomy_trusted_release_keys,#{})),
        {ok,Req}=ecai_autonomy_delivery:submit(P,G,W),
        RequestFile=filename:join([Root,"inbox",binary_to_list(maps:get(request_id,Req))++".request"]),
        {ok,RequestBytes}=file:read_file(RequestFile),
        {ok,Decoded,_}=erm_maintenance_agent:authenticate(binary_to_term(RequestBytes,[safe]),<<7:256>>),
        ?assertEqual(Id,maps:get(package_id,Decoded)),
        ?assertEqual(pending,ecai_autonomy_delivery:result(Req,G)),
        Receipt=#{request_id=>maps:get(request_id,Req),status=>healthy,release_id=>Id,
                  commit=>maps:get(commit,Build)},
        Payload=term_to_binary(Receipt,[deterministic]),
        Signed=#{payload=>Payload,mac=>crypto:mac(hmac,sha256,<<7:256>>,Payload)},
        Out=filename:join([Root,"outbox",binary_to_list(maps:get(request_id,Req))++".receipt"]),
        ok=file:write_file(Out,term_to_binary(Signed)),
        ?assertEqual({ok,Receipt},ecai_autonomy_delivery:result(Req,G)),
        ok=file:write_file(Out,term_to_binary(Signed#{mac=><<0:256>>})),
        ?assertEqual({error,invalid_receipt},ecai_autonomy_delivery:result(Req,G))
    end) end}.

tampered_artifact_cannot_be_sealed_test() -> fixture(fun(_Root,G,Build) ->
    ok=file:write_file(maps:get(artifact_path,Build),<<"changed">>),
    ?assertEqual({error,artifact_changed},ecai_autonomy_delivery:prepare(Build,G,<<"tamper">>))
end).

revocation_blocks_handoff_test() -> fixture(fun(_Root,G,Build) ->
    W = <<"revoke">>,{ok,P}=ecai_autonomy_delivery:prepare(Build,G,W),
    {ok,_}=ecai_autonomy_policy:revoke(maps:get(id,G),<<9:256>>),
    ?assertEqual({error,grant_inactive},ecai_autonomy_delivery:submit(P,G,W))
end).

fixture(F) ->
    Root=filename:join("/tmp","ecai-delivery-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok=filelib:ensure_dir(filename:join(Root,"keep")),
    lists:foreach(fun(D)->ok=file:make_dir(filename:join(Root,D)) end,["incoming","inbox","outbox"]),
    {Pub,Seed}=crypto:generate_key(eddsa,ed25519),
    SeedFile=filename:join(Root,"release.key"),KeyFile=filename:join(Root,"request.key"),
    ok=file:write_file(SeedFile,Seed),ok=file:change_mode(SeedFile,8#600),
    ok=file:write_file(KeyFile,<<7:256>>),ok=file:change_mode(KeyFile,8#600),
    Keys=[autonomy_delivery,autonomy_trusted_release_keys],
    Old=[{K,application:get_env(ecai,K)}||K<-Keys],
    application:set_env(ecai,autonomy_delivery,#{enabled=>true,signing_key_id=><<"test-owner">>,
        signing_key_file=>SeedFile,incoming_root=>filename:join(Root,"incoming"),
        request_key_file=>KeyFile,inbox=>filename:join(Root,"inbox"),outbox=>filename:join(Root,"outbox")}),
    application:set_env(ecai,autonomy_trusted_release_keys,#{<<"test-owner">>=>Pub}),
    {ok,Journal}=ecai_workflow_journal:start_link(#{state_root=>filename:join(Root,"journal")}),
    {ok,Policy}=ecai_autonomy_policy:start_link(#{state_root=>filename:join(Root,"policy"),owner_token=><<9:256>>}),
    Artifact=filename:join(Root,"artifact.tar.gz"),ok=file:write_file(Artifact,<<"fixture artifact">>),
    {ok,Digest}=ecai_release_package:digest_file(Artifact),H=hex(crypto:hash(sha256,<<"fixture">>)),
    Grant=#{id=><<"delivery-test">>,enabled=>true,owner=><<"owner">>,scope=>#{
        node=>atom_to_binary(node(),utf8),repo_root=>unicode:characters_to_binary(Root),
        remote_url=><<"https://example.invalid/test.git">>,release_root=><<"/opt/test-releases">>},
        actions=>#{seal_release=>true,activate_release=>true,rollback=>true},
        deployment=>#{allow_anchor_pending=>false,compatibility=>#{data_schema_min=>1,
                         data_schema_max=>1,config_schema=>1}}},
    {ok,G}=ecai_autonomy_policy:install(Grant,<<9:256>>),
    Build=#{commit=>binary:part(H,0,40),base_commit=>binary:copy(<<"a">>,40),patch_sha256=>H,
        artifact_path=>Artifact,artifact_sha256=>maps:get(sha256,Digest),lock_sha256=>H,
        platform=>#{os=><<"linux">>,arch=><<"x86_64">>,otp=><<"28">>,nif_abi=><<"2.17">>},
        builder=><<"fixture-builder">>,recipe_sha256=>H,toolchain=>#{otp=><<"28">>},
        checks=>[#{name=>N,status=><<"passed">>,exit_status=>0,evidence_sha256=>H}||N<-[<<"compile">>,<<"eunit">>]]},
    try F(Root,G,Build)
    after gen_server:stop(Policy),gen_server:stop(Journal),
        lists:foreach(fun({K,{ok,V}})->application:set_env(ecai,K,V);({K,undefined})->application:unset_env(ecai,K) end,Old),
        file:del_dir_r(Root)
    end.
hex(B)->string:lowercase(binary:encode_hex(B)).
