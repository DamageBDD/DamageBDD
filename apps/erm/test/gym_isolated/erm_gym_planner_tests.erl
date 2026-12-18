-module(erm_gym_planner_tests).
-include_lib("eunit/include/eunit.hrl").
-define(P, erm_gym_planner).

%% Two headers for the same week, two prescriptions of the same movement,
%% and an ambiguous cell with an actual result in the imported spreadsheet.
program() ->
    Top = #{name => <<"Squat">>,sets => <<"1">>,reps => <<"3">>,load => <<>>,
            rpe => <<"9-9.5">>,source => <<"Sheet1!E4">>,result => <<"2">>,
            warning => <<"Check load in Sheet1!E4">>},
    Back = Top#{sets := <<"3">>,reps := <<"8-10">>,load := <<"45,50,55">>,
                rpe := <<"7-8,8,">>,source := <<"Sheet1!E5">>,warning := <<>>},
    A = #{week => 2,day => 1,variant => <<"A">>,exercises => [Top,Back]},
    B = A#{variant := <<"B">>,exercises := [Back]},
    C = A#{day := 2,exercises := [Top]},
    (erm_gym_program:demo())#{cycles := [#{label => <<"Block">>,workouts => [A,B,C]}]}.

days(#{cycles := [#{workouts := Days}]}) -> Days.
rows(P,N) -> maps:get(exercises,lists:nth(N,days(P))).
one_day(Rows) ->
    [Day|_] = days(program()),
    (program())#{cycles := [#{label => <<"One">>,workouts => [Day#{exercises := Rows}]}]}.

edit(P,Key,Op) ->
    {ok,Q,Next} = ?P:apply_edit(P,Key,Op),
    ?assert(?P:draft_valid(Q)),
    {Q,Next}.

identity_and_reorder_test() ->
    P = program(),
    Q = ?P:identify(P),
    ?assertEqual(Q,?P:identify(Q)),
    [A,B] = rows(Q,1),
    ?assertEqual(?P:original_uid({1,1},1),maps:get(uid,A)),
    ?assertNotEqual(maps:get(uid,A),maps:get(uid,B)),
    {R,{1,1}} = edit(P,{1,1},{move,1,down}),
    ?assertEqual([B,A],rows(R,1)),
    ?assertEqual({Q,{1,1}},edit(R,{1,1},{move,2,up})),
    {S,{1,3}} = edit(R,{1,1},{edit_day,#{week => 4}}),
    ?assertEqual([B,A],rows(S,3)),
    ?assertEqual(maps:remove(cycles,P),maps:remove(cycles,S)),
    ?assertEqual({error,move_limit},?P:apply_edit(S,{1,3},{move,1,up})),
    ?assertEqual({error,move_limit},?P:apply_edit(S,{1,3},{move,2,down})).

cycle_lifecycle_test() ->
    P = ?P:identify(program()),
    K = {1,1},
    ?assertEqual({error,last_cycle},?P:apply_edit(P,K,delete_cycle)),
    ?assertEqual({error,missing_cycle},?P:apply_edit(P,K,{rename_cycle,<<"  ">>})),
    ?assertEqual({error,duplicate_cycle},?P:apply_edit(P,K,{add_cycle,<<" block ">>})),
    {Q,K2 = {2,1}} = edit(P,K,{add_cycle,<<" Build ">>}),
    ?assertMatch(#{cycles := [_,#{label := <<"Build">>,workouts :=
        [#{week := 1,day := 1,exercises := []}]}]},Q),
    ?assertNot(?P:valid(Q)),
    ?assertEqual({error,last_day},?P:apply_edit(Q,K2,delete_day)),
    ?assertEqual({error,duplicate_cycle},?P:apply_edit(Q,K2,{rename_cycle,<<"Block">>})),
    {R,K2} = edit(Q,K2,{rename_cycle,<<"Repeat">>}),
    {S,K2} = edit(R,K2,{add_movement,#{name => <<" Deadlift ">>,cue => <<"Brace">>}}),
    ?assert(?P:valid(S)),
    ?assertMatch(#{cycles := [_,#{label := <<"Repeat">>,workouts :=
        [#{exercises := [#{name := <<"Deadlift">>,sets := <<>>,cue := <<"Brace">>}]}]}]},S),
    ?assertEqual({P,K},edit(S,K2,delete_cycle)).

day_lifecycle_test() ->
    P = program(),
    K = {1,1},
    New = #{week => 1,day => 5,title => <<"Pull day">>,note => <<"Choose a band">>},
    {Q,K} = edit(P,K,{add_day,New}),
    ?assertNot(?P:valid(Q)),
    ?assertMatch([#{week := 1,day := 5,variant := <<>>,exercises := []},
                  #{variant := <<"A">>,day := 1},#{variant := <<"A">>,day := 2},
                  #{variant := <<"B">>,day := 1}],days(Q)),
    {R,{1,4}} = edit(Q,K,{edit_day,#{week => 3,day => 1}}),
    ?assertMatch(#{title := <<"Pull day">>,note := <<"Choose a band">>},lists:last(days(R))),
    {S,{1,3}} = edit(R,{1,4},delete_day),
    ?assert(?P:valid(S)),
    Existing = #{week => 2,day => 1,variant => <<" B ">>},
    [?assertEqual({error,duplicate_day},?P:apply_edit(S,K,{Op,Existing})) ||
        Op <- [add_day,edit_day,copy_day]],
    {T,{1,4}} = edit(S,K,{copy_day,New#{week => 3}}),
    ?assert(?P:valid(T)),
    [Original|_] = rows(T,1),
    [Copy|_] = rows(T,4),
    ?assertMatch(#{result := <<>>,source := <<>>,warning := <<>>},Copy),
    ?assertNotEqual(maps:get(uid,Original),maps:get(uid,Copy)).

copy_week_preserves_variant_boundary_test() ->
    P = program(),
    ?assertEqual({error,duplicate_day},?P:apply_edit(P,{1,1},{copy_week,2})),
    {Q,{1,2}} = edit(P,{1,3},{copy_week,1}),
    ?assertMatch([#{week := 1,day := 1,variant := <<>>},
                  #{week := 1,day := 2,variant := <<>>},
                  #{week := 2,day := 1,variant := <<"A">>},
                  #{week := 2,day := 2,variant := <<"A">>},
                  #{week := 2,day := 1,variant := <<"B">>}],days(Q)),
    ?assertMatch([#{result := <<>>,source := <<>>,warning := <<>>},_],rows(Q,1)),
    ?assertEqual(rows(?P:identify(P),2),rows(Q,5)),
    {R,{1,6}} = edit(Q,{1,5},{copy_week,3}),
    ?assertEqual(1,length(rows(R,6))),
    ?assert(?P:valid(R)).

movement_identity_and_provenance_test() ->
    P = ?P:identify(program()),
    K = {1,1},
    [Top,Back] = rows(P,1),
    {Q,K} = edit(P,K,{edit_movement,1,#{cue => <<"Brace">>,reps => <<"4">>}}),
    [Updated,Back] = rows(Q,1),
    ?assertEqual(Top#{cue => <<"Brace">>,reps := <<"4">>},Updated),
    {R,K} = edit(Q,K,{copy_movement,1}),
    [Updated,Duplicate,Back] = rows(R,1),
    ?assertMatch(#{warning := <<>>,result := <<>>,source := <<>>,cue := <<"Brace">>},Duplicate),
    {S,K} = edit(R,K,{edit_movement,1,#{load => <<"72.5">>,result => <<"forged">>}}),
    [Fixed,Duplicate,Back] = rows(S,1),
    ?assertEqual(Updated#{warning := <<>>,load := <<"72.5">>},Fixed),
    {T,K} = edit(S,K,{edit_movement,1,#{name => <<"Press">>}}),
    [Renamed,Duplicate,Back] = rows(T,1),
    ?assertMatch(#{name := <<"Press">>,result := <<>>,warning := <<>>,source := <<>>},Renamed),
    ?assertNotEqual(maps:get(uid,Top),maps:get(uid,Renamed)),
    {U,K} = edit(T,K,{add_movement,Top}),
    [_,_,_,New] = rows(U,1),
    ?assertNotEqual(maps:get(uid,Top),maps:get(uid,New)),
    ?assertMatch(#{name := <<"Squat">>,result := <<>>,warning := <<>>,source := <<>>},New).

individual_workbook_warnings_test() ->
    [Top|_] = rows(program(),1),
    P = one_day([Top#{reps := <<>>,warning := <<"Check reps in S!D4 and load in S!E4">>}]),
    K = {1,1},
    {Q,K} = edit(P,K,{edit_movement,1,#{reps => <<"3">>}}),
    ?assertMatch([#{warning := <<"Check load in S!E4">>}],rows(Q,1)),
    {R,K} = edit(Q,K,{edit_movement,1,#{load => <<"BW">>}}),
    ?assertMatch([#{warning := <<>>}],rows(R,1)).

delete_to_empty_then_rebuild_test() ->
    K = {1,1},
    {Q,K} = edit(program(),K,{delete_movement,1}),
    {R,K} = edit(Q,K,{delete_movement,1}),
    ?assertNot(?P:valid(R)),
    ?assertEqual([],rows(R,1)),
    {S,K} = edit(R,K,{add_movement,#{name => <<"Row">>,sets => <<"3">>,
        reps => <<"10 ea">>,load => <<"10, 12, 14">>,rpe => <<"6, 7-8, 8.5">>}}),
    ?assert(?P:valid(S)).

free_text_import_test() ->
    [First|_] = rows(program(),1),
    Legacy = First#{sets := <<"AMRAP">>,rpe := <<"easy">>},
    P = one_day([Legacy]),
    K = {1,1},
    ?assert(?P:valid(P)),
    {Q,K} = edit(P,K,{copy_movement,1}),
    {R,K} = edit(Q,K,{edit_movement,2,Legacy#{cue => <<"Pause">>}}),
    ?assert(?P:valid(R)),
    ?assertMatch([_,#{sets := <<"AMRAP">>,rpe := <<"easy">>,cue := <<"Pause">>}],rows(R,1)),
    ?assertEqual({error,invalid_sets},?P:apply_edit(R,K,{add_movement,Legacy})),
    ?assertEqual({error,invalid_rpe},?P:apply_edit(R,K,{edit_movement,2,#{rpe => <<"hard">>}})).

invalid_input_test() ->
    P = program(),
    K = {1,1},
    [?assertEqual({error,Reason},?P:apply_edit(P,K,Op)) || {Reason,Op} <- [
        {invalid_week,{add_day,#{week => 0,day => 1}}},
        {invalid_week,{copy_week,1000}},
        {invalid_day,{edit_day,#{day => 100}}},
        {invalid_day,{edit_day,#{day => <<"2">>}}},
        {invalid_text,{edit_day,#{note => <<255>>}}},
        {invalid_text,{add_cycle,<<"bad",0>>}},
        {too_long,{edit_day,#{note => binary:copy(<<"n">>,1025)}}},
        {too_long,{edit_movement,1,#{reps => binary:copy(<<"a">>,257)}}},
        {missing_movement,{add_movement,#{name => <<"  ">>}}},
        {invalid_selection,{edit_movement,0,#{}}},
        {invalid_selection,{copy_movement,3}},
        {invalid_selection,{delete_movement,not_an_index}},
        {invalid_action,unknown}]],
    [?assertEqual({error,invalid_selection},?P:apply_edit(P,Key,delete_day))
        || Key <- [{0,1},{1,0},{1,99},{2,1},none]],
    [?assertEqual({error,invalid_sets},?P:apply_edit(P,K,{edit_movement,1,#{sets => V}}))
        || V <- [<<"1.5">>,<<"0">>,<<"100">>,<<"-1">>]],
    [?assertEqual({error,invalid_rpe},?P:apply_edit(P,K,{edit_movement,1,#{rpe => V}}))
        || V <- [<<"10.1">>,<<"0">>,<<"9-7">>,<<"-1">>,<<"7,,8">>,<<"7.5.5">>]].

malformed_plan_test() ->
    P = ?P:identify(program()),
    [A,B] = rows(P,1),
    Days = days(P),
    [D|_] = Days,
    [?assertNot(?P:draft_valid(Q)) || Q <- [
        #{},P#{cycles := []},P#{cycles := [#{label => <<"X">>,workouts => []}]},
        P#{cycles := [#{label => <<"X">>,workouts => [D,D]}]},
        P#{strength := [{<<"1">>,<<0>>}]},
        one_day([A,B#{uid := maps:get(uid,A)}]),one_day([A#{uid := <<>>}]),
        one_day([A#{name := <<>>}]),one_day([A#{sets := 5}]),
        one_day([A#{cue => <<255>>}]),one_day([maps:remove(warning,A)])]],
    Full = one_day(lists:duplicate(128,maps:remove(uid,A))),
    ?assert(?P:valid(Full)),
    ?assertEqual({error,plan_limit},?P:apply_edit(Full,{1,1},{copy_movement,1})).
