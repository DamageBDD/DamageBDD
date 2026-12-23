-module(erm_work_line_diff_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_line_diff,[changes/2,render/2,chunk_preview/4]).

numbered_test() ->
    Old = <<"same\nbefore\nkeep\nlast\n">>,
    New = <<"same\nafter\nextra\nkeep\n">>,
    ?assertEqual({ok,[{1,2,<<"after\nextra\n">>},{3,4,<<>>}]},changes(Old,New)),
    ?assertEqual(<<"  Old   New   Change\n"
                   "    1     1   same\n"
                   "    2       - before\n"
                   "          2 + after\n"
                   "          3 + extra\n"
                   "    3     4   keep\n"
                   "    4       - last\n">>, render(Old,New)),
    ?assertEqual(<<"No changes.">>, render(Old, Old)).

file_numbers_test() ->
    Left = <<"same\r\nbefore\r\nkeep\n">>,
    Right = <<"same\r\nafter\r\nextra\nkeep\n">>,
    %% The first occurrence of Left starts inside a line. Only the second
    %% has a valid boundary. Count LF, independent of UTF-8 and CRLF.
    Main = <<16#03BB/utf8,Left/binary,Left/binary,"end">>,
    Candidate = <<"start\n",Right/binary>>,
    ?assertEqual({file,complete,<<"  Old   New   Change\n"
                                 "    4     2   same [CRLF]\n"
                                 "    5       - before [CRLF]\n"
                                 "          3 + after [CRLF]\n"
                                 "          4 + extra\n"
                                 "    6     5   keep\n">>},
                 chunk_preview(Main,Candidate,Left,Right)),
    ?assertEqual({file,complete,render(Left,Right)},chunk_preview(Left,Right,Left,Right)).

relative_numbers_test() ->
    %% Never guess a source line or mix file and chunk numbering.
    lists:foreach(fun({Main,Candidate,Left,Right}) ->
        ?assertEqual({chunk,complete,render(Left,Right)},chunk_preview(Main,Candidate,Left,Right))
    end,[
        {<<"x\nx\nx\n">>,<<"y\n">>,<<"x\nx\n">>,<<"y\n">>},
        {<<"x\n">>,<<"y\na\ny\n">>,<<"x\n">>,<<"y\n">>},
        {<<"x\n">>,<<"yy\n">>,<<"x\n">>,<<"y\n">>},
        {<<"x\n">>,<<"y\n">>,<<"x">>,<<"y\n">>},
        {<<"x\n">>,<<"y\n">>,<<"x\n">>,<<"other\n">>},
        {<<>>,<<"y\n">>,<<>>,<<"y\n">>},
        {<<"x\n">>,<<"y\n">>,<<"x\n">>,<<>>},
        {<<(binary:copy(<<"\n">>,4 bsl 20))/binary,"x\n">>,<<"y\n">>,<<"x\n">>,<<"y\n">>}
    ]).

wide_file_numbers_test() ->
    Main = <<(binary:copy(<<"\n">>,99999))/binary,"old">>,
    ?assertEqual({file,complete,<<"   Old    New   Change\n"
                                 "100000        - old\n"
                                 "                \\ No newline at end of file\n"
                                 "            2 + new\n">>},
                 chunk_preview(Main,<<"one\nnew\n">>,<<"old">>,<<"new\n">>)),
    Long = binary:copy(<<"x">>,300000),
    ?assertMatch({file,limited,_},chunk_preview(Main,Long,<<"old">>,Long)),
    ?assertMatch({chunk,limited,_},chunk_preview(Main,<<>>,<<"old">>,Long)).

boundaries_test() ->
    ?assertEqual({ok,[{0,0,<<"\n">>}]},changes(<<>>,<<"\n">>)),
    ?assertEqual({ok,[{0,1,<<>>}]},changes(<<"\n">>,<<>>)),
    ?assertEqual({ok,[{1,1,<<"b">>}]},changes(<<"a\n">>,<<"a\nb">>)),
    ?assertEqual({ok,[{0,1,<<"a\nb">>}]},changes(<<"a">>,<<"a\nb">>)),
    Old = <<16#03BB/utf8,"\r\n\tend">>,
    New = <<16#03BB/utf8,"\n\tend\n">>,
    ?assertEqual({ok,[{0,2,New}]},changes(Old,New)),
    View = render(Old,New),
    ?assertMatch({_,_},binary:match(View,<<16#03BB/utf8," [CRLF]\n">>)),
    ?assertMatch({_,_},binary:match(View,<<"- \tend\n              \\ No newline at end of file\n">>)).

context_test() ->
    Group = binary:copy(<<"context\n">>,12),
    Old = <<Group/binary,"a\n",Group/binary,"b\n",Group/binary>>,
    New = <<Group/binary,"A\nZ\n",Group/binary,"B\n",Group/binary>>,
    Text = render(Old,New),
    ?assertEqual(2,length(binary:matches(Text,<<"... 9 unchanged ...">>))),
    ?assertMatch({_,_},binary:match(Text,<<"... 6 unchanged ...">>)),
    ?assertMatch({_,_},binary:match(Text,<<"   26       - b\n         27 + B\n   27    28   context\n">>)),
    ?assertEqual(12,length(binary:matches(Text,<<"context\n">>))).

%% For every small pair with repeated lines, independently check that the
%% edits recreate the new text and use a minimal number of insertions/deletions.
round_trip_test() ->
    Inputs = lists:append([words(N) || N <- lists:seq(0,4)]),
    lists:foreach(fun({A,B}) ->
        New = iolist_to_binary(B),
        {ok,Edits} = changes(iolist_to_binary(A),New),
        ?assertEqual(New, iolist_to_binary(apply_edits(A,0,Edits))),
        Cost = lists:sum([End-I+byte_size(R) div 2 || {I,End,R} <- Edits]),
        ?assertEqual(distance(A,B),Cost)
    end,[{A,B} || A <- Inputs, B <- Inputs]).

words(0) -> [[]];
words(N) -> [[L|T] || T <- words(N-1), L <- [<<"a\n">>,<<"b\n">>]].

apply_edits(Rest,_,[]) -> Rest;
apply_edits(Rest,K,[{I,End,R}|More]) when I >= K, End >= I ->
    {Same,Tail} = lists:split(I-K,Rest),
    [Same,R|apply_edits(lists:nthtail(End-I,Tail),End,More)].

distance(A,[]) -> length(A);
distance([],B) -> length(B);
distance([X|A],[X|B]) -> distance(A,B);
distance([_|A]=Left,[_|B]=Right) -> 1+min(distance(A,Right),distance(Left,B)).

limits_test() ->
    ?assertMatch({complete,_},erm_work_line_diff:preview(<<"Diff truncated.\n">>,<<"B\n">>)),
    ?assertMatch({limited,_},erm_work_line_diff:preview(<<>>,binary:copy(<<"x">>,300000))),
    %% Compute a sparse change exactly despite a long unchanged middle.
    Mid = binary:copy(<<"same\n">>,12000),
    ?assertEqual({ok,[{0,1,<<"A\n">>},{12001,12002,<<"B\n">>}]},
        changes(<<"a\n",Mid/binary,"b\n">>,<<"A\n",Mid/binary,"B\n">>)),
    A = binary:copy(<<"a\n">>,300),
    B = binary:copy(<<"b\n">>,300),
    ?assertEqual(too_large, changes(A,B)),
    ?assertMatch(<<"Large change.",_/binary>>,render(A,B)),
    ?assertEqual(too_large, changes(<<>>,binary:copy(<<"\n">>,65536))),
    ?assertEqual(too_large, changes(<<>>,binary:copy(<<"x">>,(4 bsl 20)+1))),
    View = render(<<>>,binary:copy(<<16#20AC/utf8,"\n">>,30000)),
    ?assert(byte_size(View) =< 256 bsl 10),
    ?assertEqual(View,unicode:characters_to_binary(View)),
    ?assertMatch({_,_},binary:match(View,<<"Diff truncated">>)).
