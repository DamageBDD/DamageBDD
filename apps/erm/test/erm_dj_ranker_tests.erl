-module(erm_dj_ranker_tests).
-include_lib("eunit/include/eunit.hrl").

track(Id,Tags,Bpm) ->
    #{id => Id, title => Id, artist => <<"Fixture artist">>,
      tags => Tags, bpm => Bpm,
      license => #{id => <<"CC-BY-4.0">>,
                   url => <<"https://creativecommons.org/licenses/by/4.0/">>}}.

context_changes_order_test() ->
    Slow = track(<<"slow">>,[<<"ambient">>,<<"calm">>],80),
    Fast = track(<<"fast">>,[<<"psytrance">>,<<"energise">>],145),
    P = erm_dj_ranker:default_policy(),
    {ok,[#{id := <<"slow">>}|_]} = erm_dj_ranker:recommend(
        [Fast,Slow],#{tags => [<<"ambient">>],mood => <<"calm">>},P,#{},2),
    {ok,[#{id := <<"fast">>}|_]} = erm_dj_ranker:recommend(
        [Slow,Fast],#{tags => [<<"psytrance">>],target_bpm => 145},P,#{},2).

stable_input_independent_ties_test() ->
    A = track(<<"a">>,[],100), B = track(<<"b">>,[],100),
    P = erm_dj_ranker:default_policy(),
    {ok,R} = erm_dj_ranker:recommend([B,A],#{},P,#{},2),
    ?assertEqual([<<"a">>,<<"b">>],[maps:get(id,T) || T <- R]),
    ?assertEqual({ok,R},erm_dj_ranker:recommend([A,B],#{},P,#{},2)),
    [#{score := Score,reasons := #{components := Parts}}|_] = R,
    ?assertEqual(Score,lists:sum(maps:values(Parts))).

feedback_and_repetition_test() ->
    A = track(<<"a">>,[],100), B = track(<<"b">>,[],100),
    P = erm_dj_ranker:default_policy(),
    {ok,[#{id := <<"b">>}|_]} = erm_dj_ranker:recommend(
        [A,B],#{recent_ids => [<<"a">>]},P,#{<<"a">> => #{rating=>2,plays=>3}},2),
    {ok,[#{id := <<"a">>}|_]} = erm_dj_ranker:recommend(
        [A,B],#{},P,#{<<"a">> => 2},2).

exclusions_and_casefold_test() ->
    A = track(<<"a">>,[<<"VOCAL">>],100), B = track(<<"b">>,[<<"Ambient">>],100),
    P = (erm_dj_ranker:default_policy())#{excluded_tags => [<<"vocal">>]},
    {ok,[#{id := <<"b">>,tags := [<<"ambient">>]}]} =
       erm_dj_ranker:recommend([A,B],#{},P,#{},10).

invalid_inputs_fail_closed_test() ->
    T = track(<<"a">>,[],100), P = erm_dj_ranker:default_policy(),
    ?assertMatch({error,_},erm_dj_ranker:recommend([T,T],#{},P,#{},2)),
    ?assertMatch({error,_},erm_dj_ranker:recommend([T],#{},P,#{<<"a">> => 100},2)),
    ?assertMatch({error,_},erm_dj_ranker:recommend([T],#{},P,#{},101)),
    ?assertMatch({error,_},erm_dj_ranker:recommend([T#{bpm=>0}],#{},P,#{},1)).
