-module(erm_work_visual_model_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_visual_model, [group/1, stages/1, retryable/1]).

row(State, Label) ->
    #{<<"state">> => State, <<"status_label">> => Label, <<"merge_status">> => <<"unmerged">>,
      <<"main_head">> => <<"m">>, <<"actions">> => []}.

failure() ->
    (row(<<"review">>, <<"Verification failed">>))#{
        <<"repository">> => <<"/project">>, <<"id">> => <<"item">>, <<"candidate">> => <<"c">>,
        <<"patch">> => <<"sha">>, <<"token">> => <<"t">>, <<"actions">> => [<<"log">>, <<"retry">>],
        <<"auto_error">> => <<"Candidate verification failed">>, <<"auto_job">> => null}.

expect(I, Group, Stages) ->
    ?assertEqual(Group, group(I)),
    ?assertEqual(Stages, stages(I)).

queue_test() ->
    expect(row(<<"exported">>, <<"Awaiting patch">>), waiting, [done,current,pending,pending,pending]),
    expect(row(<<"repair">>, <<>>), attention, [done,blocked,pending,pending,pending]),
    expect(row(<<"verification_queued">>, <<>>), waiting, [done,done,current,pending,pending]),
    expect(row(<<"auto_verifying">>, <<>>), running, [done,done,current,pending,pending]),
    expect(row(<<"review">>, <<"Ready for review">>), ready, [done,done,current,pending,pending]),
    expect(row(<<"queued">>, <<"Ready to merge">>), ready, [done,done,done,done,current]),
    expect(row(<<"queued">>, <<"Merge verification failed">>), attention, [done,done,done,done,blocked]),
    expect(failure(), attention, [done,done,blocked,pending,pending]).

check_scope_test() ->
    expect(row(<<"checked">>, <<"Structural check passed">>), ready, [done,done,current,pending,pending]),
    I = (row(<<"verified">>, <<"Merged preview EUnit passed">>))#{
        <<"profile">> => <<"eunit">>, <<"preview_main">> => <<"m">>, <<"preview">> => <<"p">>},
    expect(I, ready, [done,done,done,current,pending]),
    expect(I#{<<"main_head">> => <<"new">>}, attention, [done,done,blocked,pending,pending]),
    R = #{<<"verified">> => true, <<"main">> => <<"m">>, <<"commit">> => <<"p">>},
    expect(I#{<<"resolution">> => R}, ready, [done,done,done,current,pending]),
    expect(I#{<<"resolution">> => R#{<<"commit">> := <<"stale">>}}, attention, [done,done,blocked,pending,pending]).

evidence_test() ->
    I = row(<<"pending_learning">>, <<>>),
    expect(I#{<<"merge_status">> := <<"merged">>}, merged, lists:duplicate(5, done)),
    [expect(I#{<<"merge_status">> := M}, attention, lists:duplicate(5, unknown))
     || M <- [<<"missing">>, <<"unknown">>, <<"candidate_on_main">>, <<"unmerged">>, null]],
    expect(#{<<"state">> => <<"completed">>}, attention, lists:duplicate(5, unknown)),
    expect(row(<<"superseded">>, <<>>), other, lists:duplicate(5, unknown)),
    expect(row(<<"abandoned">>, <<>>), other, lists:duplicate(5, unknown)).

interruption_test() ->
    I = row(<<"verifying">>, <<"Recovery needed">>),
    expect(I, attention, [done,done,blocked,pending,pending]),
    expect(I#{<<"integration">> => <<"c">>}, attention, [done,done,done,done,blocked]),
    expect(row(<<"accepting">>, <<"Recovery needed">>), attention, [done,done,done,blocked,pending]),
    expect(row(<<"active">>, <<"Checkout needs attention">>), attention, [blocked,pending,pending,pending,pending]).

retry_identity_test() ->
    F = failure(),
    ?assert(retryable(F)),
    [?assertNot(retryable(maps:remove(K, F))) || K <- maps:keys(maps:without([<<"auto_error">>,<<"auto_job">>],F))],
    [?assertNot(retryable(F#{K => V})) ||
        K <- [<<"id">>, <<"repository">>, <<"candidate">>, <<"patch">>, <<"main_head">>, <<"token">>],
        V <- [null, <<>>, 1]].

retry_exclusions_test() ->
    F = failure(),
    [?assertNot(retryable(F#{K => <<"active">>})) ||
        K <- [<<"auto_job">>, <<"resolution">>, <<"codex_handoff">>, <<"integration">>,
              <<"job">>, <<"active_job">>, <<"merged_commit">>]],
    [?assertNot(retryable(maps:merge(F, D))) || D <- [
        #{<<"actions">> => [<<"retry">>, <<"abort">>]}, #{<<"actions">> => [<<"verify">>]},
        #{<<"actions">> => null}, #{<<"auto_error">> => <<"Verification aborted">>},
        #{<<"state">> => <<"queued">>}, #{<<"merge_status">> => <<"unknown">>},
        #{<<"status_label">> => <<"Verification aborted">>}, #{<<"resolution">> => #{}}]].

excerpt_test() ->
    Raw = <<"test_case...*failed*\n{expected,workbench},\n {value,terminal}\n"
            "password=private-value\nFailed: 1.  Skipped: 0.  Passed: 42.\n">>,
    Clean = erm_work_info:diagnostic_excerpt(Raw),
    ?assertEqual(nomatch, binary:match(Clean,<<"private-value">>)),
    ?assertEqual(<<"Expected workbench, got terminal     ·     1 failed    42 passed    0 skipped"/utf8>>,
                 erm_work_visual_model:outcome(Clean)),
    ?assertEqual(<<>>, erm_work_visual_model:outcome(<<"unknown format">>)).
