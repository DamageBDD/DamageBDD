-module(erm_work_chunk_review_tests).
-include_lib("eunit/include/eunit.hrl").
-define(REVIEW,erm_work_chunk_review).

fixture() ->
    Block = <<"<<<<<<< main\nsame\n||||||| base\nold\n=======\nsame\n>>>>>>> candidate\n">>,
    Draft = <<Block/binary,"middle\n",Block/binary,"end\n",Block/binary>>,
    File = #{<<"path">> => <<"apps/erm/example">>,<<"proposed">> => Draft,
             <<"base">> => <<"old\nmiddle\nold\nend\nold\n">>,
             <<"main">> => <<"same\nmiddle\nsame\nend\nsame\n">>,
             <<"candidate">> => <<"same\nmiddle\nsame\nend\nsame\n">>},
    {File,Draft,Block,?REVIEW:open(File,Draft)}.

flagged_occurrence_test() ->
    {F,T,B,R} = fixture(),
    Note = <<"keep <2> & ",16#03BB/utf8>>,
    R1 = ?REVIEW:flag(?REVIEW:remember(R,2,Note),2,maps:get(<<"path">>,F)),
    ?assertEqual(1,?REVIEW:pending(R1)),
    ?assertEqual(unchanged,?REVIEW:apply_choice(F,T,chunk,2,R1)),
    {Partial,2,1,R2} = ?REVIEW:apply_choice(F,T,file,1,R1),
    ?assertEqual(<<"same\nmiddle\n",B/binary,"end\nsame\n">>,Partial),
    ?assertMatch(#{rows := [#{id := 2,note := Note}], decisions := [{1,file},{3,file}]},R2),
    ?assertEqual(unchanged,?REVIEW:apply_choice(F,Partial,file,1,R2)),
    {Final,1,1,R3} = ?REVIEW:apply_choice(F,Partial,approve,1,R2),
    ?assertEqual(maps:get(<<"candidate">>,F),Final),
    ?assertEqual(nomatch,binary:match(Final,Note)),
    ?assertEqual(0,?REVIEW:pending(R3)),
    ?assertEqual(R2,?REVIEW:restore(R2,R3)).

others_survive_undo_test() ->
    {F,T,_,R} = fixture(),
    {_,1,2,R1} = ?REVIEW:apply_choice(F,T,candidate,2,R),
    R2 = ?REVIEW:remember(R1,2,<<"third">>),
    R3 = ?REVIEW:restore(R,R2),
    ?assertMatch(#{rows := [#{id := 1},#{id := 2},#{id := 3,note := <<"third">>}],
                   decisions := []},R3),
    ?assert(?REVIEW:dirty(R3)),
    ?assertNot(?REVIEW:dirty(?REVIEW:remember(R3,3,<<>>))).

manual_hold_test() ->
    {F,T,B,R} = fixture(),
    R1 = ?REVIEW:flag(?REVIEW:remember(R,2,<<"review this">>),2,<<"example">>),
    #{holds := []} = ?REVIEW:edited(F,<<"preface\n",T/binary>>,R1),
    Changed = binary:replace(T,B,<<"done\n">>),
    R2 = ?REVIEW:edited(F,Changed,R1),
    ?assertMatch(#{holds := [#{note := <<"review this">>}],
                   rows := [#{flag := none,note := <<>>},#{flag := none,note := <<>>}]},R2),
    ?assertEqual(1,?REVIEW:pending(R2)),
    R3 = ?REVIEW:edited(F,<<"finished\n">>,R2),
    ?assertEqual(1,?REVIEW:pending(R3)),
    ?assertEqual(0,?REVIEW:pending(?REVIEW:acknowledge(R3))).

note_bounds_and_navigation_test() ->
    {_,_,_,R} = fixture(),
    lists:foreach(fun(T) ->
        ?assertThrow({work_error,_},?REVIEW:remember(R,1,T))
    end,[undefined,<<255>>,<<"two\nlines">>,<<0>>,binary:copy(<<"a">>,1025)]),
    A = ?REVIEW:remember(R,1,binary:copy(<<"a">>,1024)),
    B = ?REVIEW:flag(?REVIEW:flag(A,1,<<"example">>),3,<<"example">>),
    ?assertEqual(3,?REVIEW:next_flag(B,1)),
    ?assertEqual(1,?REVIEW:next_flag(B,3)),
    ?assertEqual(3,?REVIEW:next_flag(?REVIEW:clear(B,1),1)),
    ?assertEqual(2,?REVIEW:next_flag(A,2)).

no_implicit_side_test() ->
    {F,T,_,_} = fixture(),
    U = binary:replace(T,<<"=======\nsame">>,<<"=======\nother">>,[global]),
    Row = F#{<<"proposed">> := U,<<"candidate">> := <<"other\nmiddle\nother\nend\nother\n">>},
    R = ?REVIEW:open(Row,U),
    ?assertEqual(unchanged,?REVIEW:apply_choice(Row,U,approve,1,R)),
    ?assertEqual(unchanged,?REVIEW:apply_choice(Row,U,file,1,R)),
    ?assertMatch({<<"other\n",_/binary>>,1,1,#{decisions := [{1,candidate}]}},
                 ?REVIEW:apply_choice(Row,U,candidate,1,R)).
