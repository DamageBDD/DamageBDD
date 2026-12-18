-module(erm_gym_session_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S, erm_gym_session).

%% Positions 1 and 2 intentionally share a name. The first workout also
%% shares its week and day with another column group in the same cycle.
program() ->
    Top = #{name => <<"Squat">>, sets => <<"1">>, reps => <<"3">>,
            load => <<"72.5">>, rpe => <<"8">>, result => <<"2">>, warning => <<>>},
    Back = Top#{sets := <<"2">>, reps := <<"8-10">>, load := <<"50,55">>},
    Pull = Top#{name := <<"Chin up">>, sets := <<>>, reps := <<"20">>, load := <<"BW">>},
    W = #{week => 4, variant => <<"A">>, day => 2, exercises => [Top, Back, Pull]},
    B = W#{variant := <<"B">>, exercises := [Top#{warning := <<"Check source">>}]},
    #{cycles => [#{label => <<"Block">>, workouts => [W, B]}]}.

model(Mode) -> #{selection => {1,1}, active => undefined, mode => Mode, history => []}.
start(Mode) ->
    {ok, M} = ?S:start(program(), model(Mode), <<"  Sam  ">>, 90, 1000),
    M.
active() -> maps:get(active, start(solo)).
next(Action, A) ->
    {ok, B} = ?S:step(Action, A),
    B.
row(N, A) -> lists:nth(N, maps:get(exercises, A)).
draft(Patch, A) -> next({draft, maps:merge(?S:empty(), Patch)}, A).
log(Reps, A) -> next(log, draft(#{reps => Reps}, A)).

duplicate_prescriptions_test() ->
    A = active(),
    ?assertEqual(<<>>, maps:get(coach, A)),
    ?assertEqual(<<"A">>, maps:get(variant, A)),
    ?assertEqual(#{sets => 0, done => 0, pending => 3, total => 3}, ?S:counts(A)),
    ?assertEqual(<<"2">>, maps:get(result, row(1,A))),
    ?assertEqual(?S:empty(), maps:get(draft, row(1,A))),
    A1 = next(use_plan, A),
    ?assertMatch(#{draft := #{reps := <<"3">>, load := <<"72.5">>, rpe := <<>>}}, row(1,A1)),
    A2 = next(log, A1),
    ?assertMatch(#{index := 2, remaining := 90}, A2),
    ?assertMatch(#{status := done, logs := [#{reps := <<"3">>}]}, row(1,A2)),
    ?assertMatch(#{status := pending, logs := []}, row(2,A2)),
    ?assertEqual({error,no_exact_value}, ?S:step(use_plan, A2)),
    ?assertEqual({error,resolved}, ?S:step(log, next({select,1}, A2))),
    {ok, #{active := B}} = ?S:start(program(), (model(solo))#{selection := {1,2}}, <<>>, 0, 1000),
    ?assertMatch(#{variant := <<"B">>}, B),
    ?assertEqual({error,no_exact_value}, ?S:step(use_plan, B)),
    ?assertNotEqual(maps:get(id,A), maps:get(id,B)).

drafts_and_corrections_test() ->
    A = draft(#{load => <<"60">>, note => <<"First attempt">>}, active()),
    A1 = next(use_plan, next({select,1}, next({select,2}, A))),
    ?assertMatch(#{draft := #{load := <<"60">>, reps := <<"3">>}}, ?S:current(A1)),
    B = next(log,A1),
    C = next(undo, next({select,1}, B)),
    ?assertMatch(#{remaining := 0}, C),
    ?assertMatch(#{status := pending, logs := [], draft := #{note := <<"First attempt">>}}, row(1,C)),
    D = log(<<"2">>, C),
    ?assertMatch(#{logs := [#{reps := <<"2">>}]}, row(1,D)),
    D1 = log(<<"9">>, D),
    ?assertEqual({error,draft_exists}, ?S:step(undo, draft(#{reps => <<"8">>}, D1))),
    E = log(<<"8">>, D1),
    F = next(undo, next({select,2}, E)),
    ?assertMatch(#{status := pending, logs := [#{reps := <<"9">>}],
                   draft := #{reps := <<"8">>}}, row(2,F)),
    G = log(<<"7">>, F),
    ?assertMatch(#{status := done, logs := [#{reps := <<"9">>},#{reps := <<"7">>}]}, row(2,G)).

open_partial_and_wrap_test() ->
    A = next({select,2}, active()),
    B = next(skip, log(<<"8">>, A)),
    ?assertMatch(#{status := partial, logs := [_]}, row(2,B)),
    ?assertEqual(open, ?S:target(?S:current(B))),
    %% A total-rep prescription must not be copied into each individual set.
    ?assertMatch(#{draft := #{reps := <<>>,load := <<"BW">>}}, row(3,next(use_plan,B))),
    C = log(<<"12">>, log(<<"8">>, B)),
    ?assertEqual(3, maps:get(index,C)),
    ?assertMatch(#{status := pending, logs := [_,_]}, row(3,C)),
    D = next(skip, C),
    ?assertMatch(#{status := done}, row(3,D)),
    ?assertEqual(1, maps:get(index,D)),
    E = next(skip,D),
    ?assertMatch(#{status := skipped}, row(1,E)),
    ?assertEqual(#{sets => 3, done => 1, pending => 0, total => 3}, ?S:counts(E)),
    F = log(<<"3">>, next(reopen, E)),
    G = log(<<"9">>, next(reopen, next({select,2}, F))),
    ?assertEqual(#{sets => 5, done => 3, pending => 0, total => 3}, ?S:counts(G)),
    ?assertEqual(0, maps:get(remaining,G)).

trainer_signoff_and_repeat_test() ->
    ?assertEqual({error,trainer_required}, ?S:start(program(), model(coach), <<"  ">>, 90, 1000)),
    ?assertEqual({error,long_name}, ?S:start(program(), model(coach), binary:copy(<<"a">>,101), 90, 1000)),
    M = #{active := A} = start(coach),
    ?assertEqual(<<"Sam">>, maps:get(coach,A)),
    ?assertEqual({error,already_started}, ?S:start(program(), M, <<"Sam">>, 90, 1000)),
    ?assertEqual({error,no_sets}, ?S:finish(M,coach,1100)),
    B = next({summary, <<"Next time">>}, log(<<"8">>, next({select,2}, A))),
    M1 = M#{active := draft(#{reps => <<"9">>}, B)},
    ?assertEqual({error,trainer_required}, ?S:finish(M1,solo,1100)),
    {ok, M2 = #{active := undefined, history := [H]}} = ?S:finish(M1,coach,1100),
    ?assertMatch(#{mode := coach, coach := <<"Sam">>, note := <<"Next time">>,
                   finished := 1100, remaining := 0}, H),
    ?assertMatch([#{status := skipped},#{status := partial},#{status := skipped}], maps:get(exercises,H)),
    ?assertEqual(?S:empty(), maps:get(draft,row(2,H))),
    ?assert(?S:valid(M2, program())),
    {ok,M3 = #{active := C}} = ?S:start(program(), M2#{mode := solo}, <<>>, 0, 1200),
    ?assertEqual(0, maps:get(sets,?S:counts(C))),
    ?assertNotEqual(maps:get(id,H), maps:get(id,C)),
    {ok,M4} = ?S:finish(M3#{active := log(<<"3">>, C)},solo,1250),
    ?assertMatch(#{history := [#{mode := solo},H]}, M4),
    ?assert(?S:valid(M4, program())).

timer_test() ->
    A = ?S:tick(log(<<"3">>, active()), 10),
    ?assertMatch(#{elapsed := 10, remaining := 80}, A),
    P = next(pause, A),
    ?assertEqual(P, ?S:tick(P, 200)),
    ?assertEqual({error,paused}, ?S:step(log,P)),
    ?assertEqual({error,paused}, ?S:step(skip,P)),
    B = next(extend, next(pause,P)),
    ?assertEqual(110, maps:get(remaining,B)),
    ?assertEqual(0, maps:get(remaining,next(skip_rest,B))),
    ?assertEqual(90, maps:get(remaining,next(restart_rest,B))),
    ?assertMatch(#{elapsed := 210, remaining := 0}, ?S:tick(B,200)),
    ?assertEqual(B, ?S:tick(B,-1)).

input_validation_test() ->
    A = active(),
    [?assertEqual({error,invalid_reps}, ?S:step(log,draft(#{reps => V},A)))
     || V <- [<<>>, <<"-1">>, <<"2.5">>, <<"8-12">>, <<"3,5">>]],
    [?assertEqual({error,invalid_rpe}, ?S:step(log,draft(#{reps => <<"3">>,rpe => V},A)))
     || V <- [<<"0">>, <<"10.5">>, <<"NaN">>, <<"7-8">>, <<"-3">>]],
    ?assertEqual({error,bad_draft}, ?S:step({draft,#{reps => <<"2">>}},A)),
    ?assertEqual({error,too_long}, ?S:step(log,draft(#{reps => <<"1">>, load => binary:copy(<<"x">>,65)},A))),
    B = next(log, draft(#{reps => <<" 10 ea ">>,rpe => <<" 7.5 ">>,load => <<" BW ">>},A)),
    ?assertMatch(#{logs := [#{reps := <<"10 ea">>, rpe := <<"7.5">>, load := <<"BW">>}]}, row(1,B)),
    ?assertMatch(#{logs := [#{rpe := <<"10">>}]}, row(1,next(log,draft(#{reps => <<"1">>,rpe => <<"10">>},A)))).

malformed_snapshot_test() ->
    M = #{active := A} = start(solo),
    ?assert(?S:valid(M,program())),
    Coach = #{active := Trained} = start(coach),
    ?assertNot(?S:valid(Coach#{active := Trained#{coach := <<>>}},program())),
    Top = row(1,A),
    Logged = row(1, log(<<"3">>,A)),
    [?assertNot(?S:valid(M#{active := A#{exercises := [E]}},program())) ||
        E <- [Top#{status := done}, Top#{status := partial}, Logged#{status := pending},
              Logged#{status := skipped}]],
    [?assertNot(?S:valid(Bad,program())) || Bad <-
      [#{}, M#{selection := {1,3}}, M#{active := A#{index := 4}},
       M#{active := A#{remaining := -1}}, M#{active := A#{note := <<255>>}},
       M#{active := A#{mode := coach}}, M#{active := A#{finished := 2}},
       M#{history := [A]}, M#{active := A#{exercises := [#{}]}}]].

trainer_cue_test() ->
    M = #{active := A} = start(coach),
    B = next(log,draft(#{note => <<"Top set cue">>,reps => <<"3">>},A)),
    C = next(log,draft(#{note => <<"Earlier">>,reps => <<"8">>},B)),
    D = next(log,draft(#{note => <<"Back-off cue">>,reps => <<"9">>},C)),
    {ok,#{history := H}} = ?S:finish(M#{active := D},coach,1200),
    Solo = active(),
    ?assertMatch({#{mode := coach},<<"Top set cue">>},?S:trainer_cue(Solo,H)),
    ?assertMatch({_,<<"Back-off cue">>},?S:trainer_cue(next({select,2},Solo),H)),
    ?assertEqual(none, ?S:trainer_cue(next({select,3},Solo),H)),
    ?assertEqual(none, ?S:trainer_cue(Solo#{selection := {1,2}},H)).

legacy_cues_follow_original_row_test() ->
    M = #{active := A} = start(coach),
    B = next(log,draft(#{note => <<"Top only">>,reps => <<"3">>},A)),
    {ok,#{history := [Snapshot]}} = ?S:finish(M#{active := B},coach,1200),
    Legacy = maps:without([title,day_note,plan_info],Snapshot),
    Key = {1,1},
    {ok,P1,Key} = erm_gym_planner:apply_edit(program(),Key,{move,1,down}),
    {ok,P2,K2} = erm_gym_planner:apply_edit(P1,Key,{edit_day,#{week => 5}}),
    ?assertEqual({1,2},K2),
    Solo = (model(solo))#{selection := K2,history := [Legacy]},
    ?assert(?S:valid(Solo,P2)),
    {ok,#{active := C}} = ?S:start(P2,Solo,<<>>,90,1300),
    ?assertEqual(none, ?S:trainer_cue(C,[Legacy])),
    ?assertEqual({Legacy,<<"Top only">>},?S:trainer_cue(next({select,2},C),[Legacy])),
    {ok,P3,K2} = erm_gym_planner:apply_edit(P2,K2,{copy_movement,2}),
    {ok,P4,K2} = erm_gym_planner:apply_edit(P3,K2,{edit_movement,2,#{name => <<"Press">>}}),
    {ok,#{active := D}} = ?S:start(P4,Solo,<<>>,90,1300),
    ?assertEqual(none, ?S:trainer_cue(next({select,2},D),[Legacy])),
    ?assertEqual(none, ?S:trainer_cue(next({select,3},D),[Legacy])).

plan_snapshot_test() ->
    Key = {1,2},
    Day = #{title => <<"Heavy">>,note => <<"Start with warm-up">>},
    {ok,P1,Key} = erm_gym_planner:apply_edit(program(),Key,{edit_day,Day}),
    {ok,P2,Key} = erm_gym_planner:apply_edit(P1,Key,{edit_movement,1,#{cue => <<"Pause">>}}),
    Info = #{revision => 1, mode => solo, coach => <<>>},
    M = (model(coach))#{selection := Key,plan_info => Info},
    {ok,M1 = #{active := A}} = ?S:start(P2,M,<<"Sam">>,90,1000),
    B = next(log,draft(#{note => <<"Slower">>,reps => <<"3">>},A)),
    {ok,M2 = #{history := [H]}} = ?S:finish(M1#{active := B},coach,1200),
    ?assertMatch(#{plan_info := Info,mode := coach,title := <<"Heavy">>,
                   day_note := <<"Start with warm-up">>,
                   exercises := [#{cue := <<"Pause">>,uid := _}]},H),
    {ok,P3,{1,1}} = erm_gym_planner:apply_edit(P2,{1,1},delete_day),
    Edited = #{revision => 2, mode => coach, coach => <<"Alex">>},
    M3 = M2#{selection := {1,1}, mode := solo, plan_info := Edited},
    ?assert(?S:valid(M3,P3)),
    {ok,#{active := C,history := [H]}} = ?S:start(P3,M3,<<>>,90,1300),
    ?assertMatch(#{mode := solo,coach := <<>>,plan_info := Edited},C),
    ?assertEqual({H,<<"Slower">>},?S:trainer_cue(C,[H])),
    [?assertNot(?S:valid(M3#{history := [Invalid]},P3)) ||
        Invalid <- [H#{plan_info := Edited#{coach := <<" ">>}}, H#{title := 3},
                    H#{exercises := [(row(1,H))#{uid := <<>>}]},
                    H#{exercises := [(row(1,H))#{cue := <<255>>}]}]].

timed_hold_test() ->
    A = active(),
    E = (?S:current(A))#{reps := <<"15s">>},
    B = A#{exercises := [E]},
    ?assertEqual({error,invalid_time},?S:step(log,draft(#{reps => <<"15">>},B))),
    ?assertMatch(#{logs := [#{reps := <<"15s">>}]},?S:current(next(log,next(use_plan,B)))),
    C = draft(#{reps => <<"5">>}, log(<<"10">>,next({select,3},A))),
    ?assertEqual({error,open_draft},?S:step(skip,C)).
