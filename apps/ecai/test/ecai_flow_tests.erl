-module(ecai_flow_tests).
-include_lib("eunit/include/eunit.hrl").

origin_matching_test() ->
    Req = #{scheme => <<"http">>, host => <<"localhost">>, port => 9003,
            path => <<"/ecai/flow/v1/sessions">>, qs => <<>>,
            headers => #{<<"origin">> => <<"http://localhost:9003">>}},
    ?assert(ecai_flow_http:origin_ok(Req)),
    ?assertNot(ecai_flow_http:origin_ok(Req#{headers => #{<<"origin">> => <<"https://evil.invalid">>}})),
    ?assertNot(ecai_flow_http:origin_ok(Req#{headers => #{<<"sec-fetch-site">> => <<"cross-site">>}})).

fixtures_test() ->
    {_Index, Bundles} = ecai_flow_fixture:load(),
    ?assertEqual(4, map_size(Bundles)),
    maps:foreach(fun(_, B) -> R = ecai_flow_fixture:run(B),
        ?assert(maps:get(<<"baseline_failed">>, R) > 0),
        ?assertEqual(true, maps:get(<<"all_candidate_passed">>, R)) end, Bundles).

sha256_vector_test() ->
    ?assertEqual(<<"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad">>, ecai_flow_fixture:sha256(<<"abc">>)).

practice_review_test() -> with_store(fun() ->
    {T, B} = setup(1), Id = maps:get(<<"id">>, B), Body = bundle_body(B),
    ?assertMatch({error, fresh_run_required}, req({contribute, T, Id, review(B, #{}), key(1)})),
    {ok, Run} = req({run, T, Id, Body, key(2)}),
    ?assertEqual({ok, Run}, req({run, T, Id, Body, key(2)})),
    ?assertMatch({error, scope_acknowledgement_required}, req({contribute, T, Id, (review(B, Run))#{<<"acknowledge_scope">> => false}, key(3)})),
    {ok, Result} = req({contribute, T, Id, review(B, Run), key(4)}),
    ?assertEqual({ok, Result}, req({contribute, T, Id, review(B, Run), key(4)})),
    Session = maps:get(<<"session">>, Result), ?assertEqual(true, maps:get(<<"complete">>, Session)),
    R = maps:get(<<"receipt">>, Result),
    ?assertEqual(<<"none">>, maps:get(<<"authority">>, R)),
    ?assertEqual(ecai_flow_fixture:sha256(maps:get(<<"payload_json">>, R)), maps:get(<<"receipt_sha256">>, R)),
    ?assertMatch({error, session_complete}, req({contribute, T, Id, challenge(B), key(5)}))
end).

stale_evidence_test() -> with_store(fun() ->
    {T, B} = setup(3), Id = maps:get(<<"id">>, B),
    ?assertMatch({error, stale_bundle}, req({run, T, Id, #{<<"bundle_sha256">> => <<"wrong">>}, key(1)})),
    {ok, R} = req({run, T, Id, bundle_body(B), key(2)}),
    {ok, _} = req({run, T, Id, bundle_body(B), key(3)}),
    ?assertMatch({error, fresh_run_required}, req({contribute, T, Id, review(B, R), key(4)}))
end).

isolation_test() -> with_store(fun() ->
    {T, B} = setup(3), {Other, _} = setup(1), Id = maps:get(<<"id">>, B),
    {ok, Run} = req({run, T, Id, bundle_body(B), key(1)}),
    ?assertMatch({error, fresh_run_required}, req({contribute, Other, Id, review(B, Run), key(2)})),
    {ok, Result} = req({contribute, T, Id, challenge(B), key(3)}),
    ReceiptId = maps:get(<<"receipt_id">>, maps:get(<<"receipt">>, Result)),
    ?assertMatch({error, receipt_not_found}, req({receipt, Other, ReceiptId})),
    ?assertMatch({ok, _}, req({receipt, T, ReceiptId})),
    ?assertMatch({error, already_contributed}, req({contribute, T, Id, challenge(B), key(4)})),
    ?assertMatch({error, idempotency_conflict}, req({run, T, Id, bundle_body(B), key(3)}))
end).

reject_production_actions_test() -> with_store(fun() ->
    {T, B} = setup(3), Id = maps:get(<<"id">>, B),
    lists:foreach(fun(Action) ->
        ?assertMatch({error, action_not_permitted}, req({contribute, T, Id, (challenge(B))#{<<"kind">> => Action}, key(1)}))
    end, [<<"merge">>, <<"publish">>, <<"deploy">>, <<"pay">>, <<"approve">>]),
    ?assertMatch({error, unexpected_fields}, req({contribute, T, Id, (challenge(B))#{<<"actor">> => <<"admin">>}, key(2)}))
end).

bounded_replay_test() -> with_store(fun() ->
    {T, B} = setup(3), Id = maps:get(<<"id">>, B),
    lists:foreach(fun(N) -> ?assertMatch({ok, _}, req({run, T, Id, bundle_body(B), key(N)})) end, lists:seq(1, 24)),
    ?assertMatch({error, replay_limit}, req({run, T, Id, bundle_body(B), key(25)}))
end).

scenario_is_only_a_draft_test() -> with_store(fun() ->
    {T, B} = setup(3), Scenario = #{<<"given">> => <<"two concurrent calls">>, <<"when">> => <<"both try to commit">>, <<"then">> => <<"one durable debit exists">>},
    Body = (challenge(B))#{<<"kind">> => <<"propose_scenario">>, <<"scenario">> => Scenario},
    {ok, Result} = req({contribute, T, maps:get(<<"id">>, B), Body, key(1)}),
    R = maps:get(<<"receipt">>, Result),
    ?assertEqual(<<"recorded_for_practice">>, maps:get(<<"status">>, R)),
    ?assertEqual(null, maps:get(<<"run_id">>, R)),
    ?assertEqual(Scenario, maps:get(<<"scenario">>, R))
end).

expiry_test() -> with_store(fun() ->
    {T, _B} = setup(1),
    sys:replace_state(ecai_flow_srv, fun(S) ->
        S#{sessions => maps:map(fun(_, Session) -> Session#{expires => erlang:monotonic_time(millisecond)-1} end, maps:get(sessions, S))}
    end),
    ?assertMatch({error, session_expired}, req({session, T}))
end).

with_store(Fun) ->
    ?assertEqual(undefined, whereis(ecai_flow_srv)),
    Old = application:get_env(ecai, flow_demo_enabled),
    application:set_env(ecai, flow_demo_enabled, true),
    {ok, Pid} = ecai_flow_srv:start_link(), unlink(Pid),
    try Fun() after
        gen_server:stop(Pid),
        case Old of undefined -> application:unset_env(ecai, flow_demo_enabled); {ok, V} -> application:set_env(ecai, flow_demo_enabled, V) end
    end.
req(R) -> ecai_flow_srv:request(R).
setup(Budget) ->
    {ok, Session} = req({create, #{<<"budget">> => Budget}, {127,0,0,1}}),
    {ok, Bundle} = req({bundle, <<"payment-retry">>}),
    {maps:get(<<"token">>, Session), Bundle}.
bundle_body(B) -> #{<<"bundle_sha256">> => maps:get(<<"bundle_sha256">>, B)}.
challenge(B) -> (bundle_body(B))#{<<"kind">> => <<"challenge">>, <<"note">> => <<"Concurrency needs a separate durable-state contract.">>}.
review(B, R) -> (bundle_body(B))#{<<"kind">> => <<"practice_approve">>, <<"note">> => <<"Reviewed fixed examples, not concurrency or durable writes.">>,
    <<"acknowledge_scope">> => true, <<"run_id">> => maps:get(<<"run_id">>, R, <<"missing">>),
    <<"run_sha256">> => maps:get(<<"run_sha256">>, R, <<"missing">>)}.
key(N) -> <<"flow-eunit-key-", (integer_to_binary(N))/binary, "-unique">>.
