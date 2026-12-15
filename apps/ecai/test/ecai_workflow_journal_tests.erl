-module(ecai_workflow_journal_tests).
-include_lib("eunit/include/eunit.hrl").

chain_export_test() -> with_journal(#{},fun(_Dir) ->
    {ok,A}=ecai_workflow_journal:append(<<"w1">>,#{type=>intent,action_id=><<"a">>}),
    {ok,B}=ecai_workflow_journal:append(<<"w2">>,#{type=>completed,action_id=><<"b">>}),
    ?assertEqual(maps:get(event_id,A),maps:get(previous_hash,B)),
    {ok,Bundle}=ecai_workflow_journal:export(<<"w1">>),
    ?assertEqual(ok,ecai_workflow_journal:verify(Bundle)),
    ?assertEqual([A],maps:get(selected_events,Bundle)),
    ?assertEqual([A,B],maps:get(events,Bundle)),
    ?assertEqual({ok,[<<"w1">>,<<"w2">>]},ecai_workflow_journal:workflows())
end).

tamper_and_gap_test() -> with_journal(#{},fun(_Dir) ->
    {ok,A}=ecai_workflow_journal:append(<<"w">>,#{type=>intent}),
    {ok,B}=ecai_workflow_journal:append(<<"w">>,#{type=>completed}),
    ?assertEqual({error,invalid_workflow_chain},ecai_workflow_journal:verify([A#{event=>#{}},B])),
    ?assertEqual({error,invalid_workflow_chain},ecai_workflow_journal:verify([B])),
    {ok,Export}=ecai_workflow_journal:export(<<"w">>),
    ?assertEqual({error,invalid_workflow_chain},ecai_workflow_journal:verify(Export#{events=>[A]}))
end).

sensitive_and_executable_payload_rejected_test() -> with_journal(#{},fun(_Dir) ->
    ?assertMatch({error,_},ecai_workflow_journal:append(<<"w">>,#{nested=>#{owner_token=><<"secret">>}})),
    ?assertMatch({error,_},ecai_workflow_journal:append(<<"w">>,#{pid=>self()})),
    ?assertMatch({error,_},ecai_workflow_journal:append(<<"w">>,#{f=>fun()->ok end})),
    ?assertMatch({error,_},ecai_workflow_journal:append(<<"w">>,#{type=>x,<<"type">>=>y})),
    ?assertEqual(0,maps:get(sequence,ecai_workflow_journal:status()))
end).

restart_replays_chain_test() -> with_journal(#{},fun(Dir) ->
    {ok,A}=ecai_workflow_journal:append(<<"w">>,#{type=>intent}),
    ok=gen_server:stop(ecai_workflow_journal),
    {ok,_}=ecai_workflow_journal:start_link(#{state_root=>Dir}),
    {ok,B}=ecai_workflow_journal:append(<<"w">>,#{type=>completed}),
    ?assertEqual(maps:get(event_id,A),maps:get(previous_hash,B)),
    ?assertEqual(2,maps:get(sequence,B)),
    ?assertEqual({ok,[A,B]},ecai_workflow_journal:events(<<"w">>))
end).

signed_checkpoint_test() ->
    {Public,Private}=crypto:generate_key(eddsa,ed25519),
    with_journal(#{signing_key=>Private,key_id=><<"operator-key">>},fun(_Dir) ->
        {ok,_}=ecai_workflow_journal:append(<<"w">>,#{type=>intent}),
        {ok,C}=ecai_workflow_journal:checkpoint(),
        ?assertEqual(ok,ecai_workflow_journal:verify_checkpoint(C,Public)),
        ?assertEqual({error,invalid_checkpoint_signature},
            ecai_workflow_journal:verify_checkpoint(C#{sequence=>99},Public))
    end).

unsigned_checkpoint_explicit_test() -> with_journal(#{},fun(_Dir) ->
    {ok,C}=ecai_workflow_journal:checkpoint(),
    ?assertEqual(<<"unsigned">>,maps:get(algorithm,C)),
    ?assertEqual({error,signed_checkpoint_required},ecai_workflow_journal:verify_checkpoint(C,<<0:256>>))
end).

file_backed_signing_key_permissions_test() -> with_journal(#{},fun(Dir) ->
    ok=gen_server:stop(ecai_workflow_journal),
    {Public,Private}=crypto:generate_key(eddsa,ed25519),
    File=filename:join(Dir,"journal.key"),
    ok=file:write_file(File,Private),ok=file:change_mode(File,8#600),
    Opts=#{state_root=>Dir,signing_key_file=>File,key_id=><<"protected-journal-key">>},
    {ok,_}=ecai_workflow_journal:start_link(Opts),
    ?assertEqual(true,maps:get(signing_enabled,ecai_workflow_journal:status())),
    {ok,C}=ecai_workflow_journal:checkpoint(),
    ?assertEqual(ok,ecai_workflow_journal:verify_checkpoint(C,Public)),
    ok=gen_server:stop(ecai_workflow_journal),
    ok=file:change_mode(File,8#644),
    ?assertEqual({error,{error,unsafe_journal_key_file}},
        gen_server:start({local,ecai_workflow_journal},ecai_workflow_journal,Opts,[])),
    ok=file:change_mode(File,8#600),ok=file:write_file(File,<<1,2,3>>),
    ?assertEqual({error,{error,invalid_journal_key_file}},
        gen_server:start({local,ecai_workflow_journal},ecai_workflow_journal,Opts,[]))
end).

truncated_frame_refuses_restart_test() -> with_journal(#{},fun(Dir) ->
    {ok,_}=ecai_workflow_journal:append(<<"w">>,#{type=>intent}),
    ok=gen_server:stop(ecai_workflow_journal),
    ok=file:write_file(filename:join(Dir,"workflows.log"),<<0,0,1,0,1,2,3>>,[append]),
    ?assertMatch({error,{error,truncated_workflow_journal}},
        gen_server:start({local,ecai_workflow_journal},ecai_workflow_journal,#{state_root=>Dir},[]))
end).

corrupt_authority_snapshot_rejected_test() -> with_journal(#{},fun(Dir) ->
    File=filename:join(Dir,"snapshot.test"),
    ok=ecai_autonomy_store:write(File,#{count=>1}),
    {ok,B}=file:read_file(File),
    <<Prefix:6/binary,Byte,Rest/binary>>=B,
    ok=file:write_file(File,<<Prefix/binary,(Byte bxor 1),Rest/binary>>),
    ?assertEqual({error,corrupt_authority_state},ecai_autonomy_store:read(File,#{}))
end).

with_journal(Opts,Fun) ->
    Dir=filename:join("/tmp","ecai-journal-test-"++integer_to_list(erlang:unique_integer([positive]))),
    {ok,_}=ecai_workflow_journal:start_link(Opts#{state_root=>Dir}),
    try Fun(Dir)
    after
        case whereis(ecai_workflow_journal) of undefined->ok; _->gen_server:stop(ecai_workflow_journal) end,
        file:del_dir_r(Dir)
    end.
