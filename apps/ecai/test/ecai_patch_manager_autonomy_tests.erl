-module(ecai_patch_manager_autonomy_tests).
-include_lib("eunit/include/eunit.hrl").

repair() -> #{fingerprint => <<"stable-finding">>, finding_version => <<"source-version-1">>,
    application => ecai, module => fixture, source_path => <<"apps/ecai/src/fixture.erl">>,
    retry_count => 0, attempt => 1}.
grant() -> #{id => <<"owner">>, revision => 1, owner => <<"operator">>, enabled => true,
    scope => #{node => atom_to_binary(node(),utf8), repo_root => <<"/approved/repo">>},
    actions => #{repair => true}, limits => #{repair_per_incident => 2}}.

with_fake(Fun) ->
    put(trace,[]), put(failure,none),
    A = #{enabled => fun() -> true end, active => fun() -> {ok,grant()} end,
        reserve => fun(_,_,repair,C) -> event({reserve,C}), {ok,#{}} end,
        check => fun(_,_,repair,C) -> event({check,C}),
            case get(failure) of check -> {error,grant_inactive}; _ -> {ok,#{}} end end,
        journal => fun(W,E) -> event({journal,W,E}),
            case get(failure) of journal -> {error,offline}; _ -> {ok,E} end end,
        propose => fun(_,_,_,Opts) -> event({propose,Opts}), {ok,self()} end},
    try Fun(A) after erase(trace),erase(failure) end.
event(E) -> put(trace,[E|get(trace)]),ok.
events() -> lists:reverse(get(trace)).
ctx(Opts) -> maps:get(context,maps:get(autonomy_dispatch,Opts)).

feature_disabled_preserves_legacy_options_test() -> with_fake(fun(A) ->
    Opts = #{max_attempts => 3, format_extra_attempts => 1},
    Disabled = A#{enabled => fun() -> false end, active => fun() -> error(unexpected) end},
    ?assertEqual({ok,Opts},ecai_patch_manager:automatic_repair_admission(repair(),Opts,Disabled)),
    ?assertEqual([],events())
end).

policy_startup_failure_parks_without_reserving_test() -> with_fake(fun(A) ->
    ?assertEqual({error,autonomy_authority_unavailable},
        ecai_patch_manager:automatic_repair_admission(repair(),#{},
            A#{active => fun() -> exit({noproc,policy}) end})),
    ?assertEqual([],events())
end).

one_generation_and_granted_repository_are_pinned_test() -> with_fake(fun(A) ->
    R = (repair())#{attempt => 4},
    {ok,Opts} = ecai_patch_manager:automatic_repair_admission(R,#{max_attempts=>8,format_extra_attempts=>2},A),
    ?assertEqual(4,maps:get(max_attempts,Opts)),
    ?assertEqual(0,maps:get(format_extra_attempts,Opts)),
    ?assertEqual(<<"/approved/repo">>,maps:get(repo_root,Opts)),
    ?assertEqual(<<"/approved/repo">>,maps:get(repo_root,maps:get(verifier,Opts))),
    ?assertEqual(<<"stable-finding">>,maps:get(incident_id,ctx(Opts)))
end).

conflicting_repository_never_reserves_test() -> with_fake(fun(A) ->
    ?assertMatch({error,_},ecai_patch_manager:automatic_repair_admission(repair(),
        #{verifier=>#{repo_root=><<"/another/repo">>}},A)),
    ?assertEqual([],events())
end).

reservation_is_stable_across_ticks_but_incident_survives_source_change_test() -> with_fake(fun(A) ->
    {ok,O1}=ecai_patch_manager:automatic_repair_admission(repair(),#{model=><<"one">>},A),
    {ok,O2}=ecai_patch_manager:automatic_repair_admission(repair(),#{model=><<"two">>},A),
    {ok,O3}=ecai_patch_manager:automatic_repair_admission((repair())#{finding_version=><<"source-2">>},#{},A),
    {ok,O4}=ecai_patch_manager:automatic_repair_admission((repair())#{retry_count=>1},#{},A),
    ?assertEqual(ctx(O1),ctx(O2)),
    ?assertNotEqual(maps:get(action_id,ctx(O1)),maps:get(action_id,ctx(O3))),
    ?assertNotEqual(maps:get(action_id,ctx(O1)),maps:get(action_id,ctx(O4))),
    ?assertEqual(maps:get(incident_id,ctx(O1)),maps:get(incident_id,ctx(O3)))
end).

journal_and_fresh_policy_check_precede_worker_start_test() -> with_fake(fun(A) ->
    {ok,O}=ecai_patch_manager:automatic_repair_admission(repair(),#{},A),
    ?assertMatch({ok,_},ecai_patch_manager:automatic_repair_proposal(ecai,fixture,#{},O,A)),
    ?assertEqual([reserve,check,journal,check,propose],[element(1,E)||E<-events()]),
    [{propose,Sent}] = [E||E={propose,_}<-events()],
    ?assertNot(maps:is_key(autonomy_dispatch,Sent))
end).

journal_failure_or_revocation_never_starts_worker_test() -> with_fake(fun(A) ->
    {ok,O}=ecai_patch_manager:automatic_repair_admission(repair(),#{},A),
    put(failure,journal),
    ?assertMatch({deferred,_},ecai_patch_manager:automatic_repair_proposal(ecai,fixture,#{},O,A)),
    put(failure,check),
    ?assertMatch({deferred,_},ecai_patch_manager:automatic_repair_proposal(ecai,fixture,#{},O,A)),
    ?assertEqual([],[E||E={propose,_}<-events()])
end).

real_policy_budget_survives_source_and_retry_changes_test() ->
    with_real(fun(A) ->
        {ok,O1}=ecai_patch_manager:automatic_repair_admission(repair(),#{},A),
        ?assertMatch({ok,_},ecai_patch_manager:automatic_repair_proposal(ecai,fixture,#{},O1,A)),
        ?assertMatch({ok,_},ecai_patch_manager:automatic_repair_admission(repair(),#{},A)),
        ?assertMatch({ok,_},ecai_patch_manager:automatic_repair_admission((repair())#{retry_count=>1},#{},A)),
        ?assertEqual({error,budget_exhausted},ecai_patch_manager:automatic_repair_admission(
            (repair())#{finding_version=><<"new-source">>},#{},A)),
        ?assertEqual(2,maps:get(reservation_count,ecai_autonomy_policy:status())),
        {ok,Journal}=ecai_workflow_journal:events(maps:get(workflow_id,ctx(O1))),
        ?assertEqual(1,length(Journal))
    end).

real_policy_protected_source_is_never_generated_test() ->
    with_real(fun(A) ->
        R = (repair())#{source_path=><<"apps/ecai/src/ecai_autonomy_policy.erl">>},
        ?assertEqual({error,scope_mismatch},ecai_patch_manager:automatic_repair_admission(R,#{},A)),
        ?assertEqual(0,maps:get(reservation_count,ecai_autonomy_policy:status()))
    end).

with_real(Fun) ->
    Dir=filename:join("/tmp","ecai-repair-autonomy-test-"++integer_to_list(erlang:unique_integer([positive]))),
    Token=crypto:strong_rand_bytes(32),
    {ok,_}=ecai_workflow_journal:start_link(#{state_root=>Dir}),
    {ok,_}=ecai_autonomy_policy:start_link(#{state_root=>Dir,owner_token=>Token}),
    try
        {ok,_}=ecai_autonomy_policy:install(grant(),Token),
        Fun(#{enabled=>fun()->true end,active=>fun ecai_autonomy_policy:active/0,
            reserve=>fun ecai_autonomy_policy:reserve/4,check=>fun ecai_autonomy_policy:check/4,
            journal=>fun ecai_workflow_journal:append/2,
            propose=>fun(_,_,_,_)->{ok,self()} end})
    after
        gen_server:stop(ecai_autonomy_policy),gen_server:stop(ecai_workflow_journal),file:del_dir_r(Dir)
    end.
