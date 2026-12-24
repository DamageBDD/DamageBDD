-module(erm_work_support_tests).
-include_lib("eunit/include/eunit.hrl").

sample() ->
    Head = binary:copy(<<"a">>, 40),
    Repo = <<"/private/repo">>,
    Learner = #{<<"source_commit">> => Head, <<"ready">> => true, <<"phase">> => <<"idle">>,
                <<"completed">> => 8, <<"total">> => 8, <<"queued">> => 0,
                <<"inflight_count">> => 0, <<"failed_count">> => 0},
    #{target => Repo, job => idle, confirm => none, conflict => none,
      item => #{<<"repository">> => Repo, <<"main_head">> => Head, <<"integration">> => Head,
                <<"merge_status">> => <<"merged">>, <<"state">> => <<"pending_learning">>,
                <<"actions">> => [<<"history">>, <<"learned">>]},
      ecai => #{<<"connected">> => true, <<"current">> => true, <<"head">> => Head,
                <<"created_at">> => erlang:system_time(second), <<"learner">> => Learner,
                <<"unavailable">> => []}}.

text(S) -> erm_work_support:summary(erm_work_support:context(S)).
has(S, Part) -> binary:match(text(S), Part) =/= nomatch.

projection_test() ->
    #{item := I, ecai := E} = S = sample(),
    Secret = <<"private">>,
    Extra = maps:from_keys([<<"title">>, <<"token">>, <<"path">>, <<"hint">>,
                           <<"detail">>, <<"status_label">>, <<"command">>], Secret),
    Input = S#{item := maps:merge(I, Extra), ecai := E#{<<"repairs">> => [Secret]}},
    ?assertEqual(text(S), text(Input)),
    ?assertNot(has(Input, Secret)),
    ?assertNot(has(Input, maps:get(<<"main_head">>, I))),
    ?assertNot(has(S#{item := I#{<<"state">> := Secret, <<"actions">> := [Secret]}}, Secret)).

selection_test() ->
    S = sample(),
    ?assert(has(#{}, <<"Trust & open">>)),
    ?assert(has(S#{target := <<"/other">>}, <<"No work item selected">>)),
    ?assertEqual(text(S#{item := undefined}), text(S#{target := <<"/other">>})),
    ?assert(has(S#{conflict := #{}}, <<"Verify resolution">>)),
    ?assert(has(S#{confirm := {merge, <<"private">>}}, <<"Cancel">>)),
    ?assert(has(S#{job := {self(), make_ref(), merge}}, <<"Operation in progress">>)).

workflow_selection_test() ->
    #{item := I} = S = sample(),
    Row = I#{<<"state">> := <<"exported">>, <<"merge_status">> := <<"unmerged">>, <<"actions">> := []},
    Flow = fun(Select) -> S#{workflow => #{item => Select}} end,
    ?assert(has(Flow(Row), <<"Awaiting patch">>)),
    ?assertNot(has(Flow(Row), <<"Check learning">>)),
    ?assert(has(Flow(undefined), <<"No work item selected">>)),
    ?assertNot(has(Flow(undefined), <<"complete cycle">>)),
    ?assert(has(Flow(I#{<<"repository">> := <<"/other">>}), <<"No work item selected">>)),
    ?assert(has(S, <<"Check learning">>)).

actions_test() ->
    #{item := I} = S = sample(),
    Item = I#{<<"state">> := <<"verified">>, <<"merge_status">> := <<"unmerged">>},
    With = fun(A) -> S#{item := Item#{<<"actions">> := A}} end,
    ?assert(has(With([<<"accept">>, <<"preview">>]), <<"Merged preview">>)),
    ?assert(has(With([<<"retry">>]), <<"Retry checks">>)),
    ?assertNot(has(With([<<"history">>]), <<"Accept">>)),
    ?assertNot(has(With([<<"accept">> | malformed]), <<"Accept">>)).

learning_gate_test() ->
    #{item := I, ecai := #{<<"learner">> := L} = E} = S = sample(),
    Other = binary:copy(<<"b">>, 40),
    ?assert(has(S, <<"Check learning">>)),
    Invalid = [#{<<"source_commit">> => Other}, #{<<"source_commit">> => null},
               #{<<"ready">> => false}, #{<<"phase">> => <<"running">>},
               #{<<"failed_count">> => 1}, #{<<"inflight_count">> => 1},
               #{<<"queued">> => 1}, #{<<"completed">> => 0, <<"total">> => 0},
               #{<<"total">> => <<"private">>}],
    Bad = [E#{<<"learner">> := maps:merge(L, Change)} || Change <- Invalid] ++
          [E#{<<"head">> := Other}, E#{<<"current">> := false},
           E#{<<"created_at">> := erlang:system_time(second) + 60},
           E#{<<"created_at">> := erlang:system_time(second) - 3600},
           E#{<<"unavailable">> := [<<"learner">>]}, #{}],
    lists:foreach(fun(B) ->
        ?assertNot(has(S#{ecai := B}, <<"Check learning">>)),
        ?assertNot(has(S#{ecai := B}, <<"complete cycle">>))
    end, Bad),
    ?assertNot(has(S#{item := I#{<<"actions">> := []}}, <<"Check learning">>)),
    ?assert(has(S#{item := I#{<<"integration">> := Other}}, <<"Main has advanced">>)),
    Progress = L#{<<"completed">> := 3, <<"queued">> := 2,
                  <<"failed_count">> := 2, <<"inflight_count">> := 1, <<"ready">> := false},
    ?assert(has(S#{ecai := E#{<<"learner">> := Progress}}, <<"3 of 8 done, 2 queued, 1 running, 2 failed">>)).
