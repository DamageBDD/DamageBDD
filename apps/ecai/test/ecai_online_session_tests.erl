-module(ecai_online_session_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,ecai_online_session).
-define(A,<<"a">>).
-define(B,<<"b">>).
-define(C,<<"c">>).

trace(X,Y,R) -> [[X,<<"a">>,[],-1],[Y,<<"b">>,[],R]].
q() -> #{id=><<"q">>,tests=>[[?A,0,[1,0]],[?B,0,[5,9]]],
         traces=>[trace(1,1,0),trace(2,1,0),trace(2,0,0)]}.
o() -> #{profiles=>[[?A,<<"p">>],[?B,<<"r">>]],mode=><<"online">>,loss=>9,bins=>[]}.
start(Q,O) -> {ok,S}=?S:start(Q,O),S.
start() -> start(q(),o()).
pick(S,I) ->
    {execute,I,R,Forecast}=?S:next(S,[I]),
    ?assertEqual(maps:get(forecast,S),Forecast),R.
advance(S,I,T) ->
    {ok,V}=?S:observe(S,[I],pick(S,I),T),V.
json(X) -> json:decode(iolist_to_binary(json:encode(X))).

wire_test() ->
    S=start(),R=pick(S,?A),
    ?assertEqual(<<"7cc73bf42a54360afab9148aeddf567361274e31b8d81dfd5cf7584162560925">>,R),
    ?assertEqual({ok,<<"80efd0866fd56d81f2e05dbb948c52996bd0298c443147479b4aa0de268bb9ef">>,
        <<"790bb9e3a2b489e4c6c545b5f9c3c5e082339916eeae1b0a78d2c358f77d404a">>},?S:status(S)),
    ?assertEqual(S,start(json(q()),json(o()))).

before_learning_test() ->
    S=start(),#{forecast:=F}=S,
    ?assertMatch(#{keys:=[2,-1],predictions:=[#{result:=-1},_],raw:=[#{result:=0},_]},F),
    %% The actual result disagrees with the raw prediction, although that
    %% terminal was withheld. Its profile leaves before the next prediction.
    T=trace(1,0,7),S1=advance(S,?A,T),
    ?assertMatch(#{bins:=[[2,1,1]],forecast:=#{ranking:=[?B]},profiles:=[[?B,_]]},S1),
    #{request:=#{tests:=Xs,traces:=Ts}}=S1,
    ?assertEqual([[?B,0,[5,9]]],Xs),
    ?assertEqual(maps:get(traces,q())++[T],Ts),
    ?assertMatch(#{bins:=[],forecast:=F},S),
    ?assertMatch(#{bins:=[[2,0,1]]},advance(S,?A,trace(1,0,0))).

raw_and_eligibility_test() ->
    S=start(q(),(o())#{mode=><<"raw">>}),
    ?assertMatch({execute,?B,_,#{predictions:=[#{result:=0},_] }},?S:next(S,[?A,?B])),
    ?assertEqual(?S:next(S,[?A,?B]),?S:next(S,[?B,?A])),
    ?assertMatch({execute,?A,_,_},?S:next(S,[?A])),
    ?assertEqual({error,no_eligible},?S:next(S,[])),
    lists:foreach(fun(Bad)->?assertEqual({error,invalid_eligibility},?S:next(S,Bad)) end,
                  [[?C],[?B,?B],[?A,?B,?C],[1],bad]).

bin_learning_test() ->
    S=start(q(),(o())#{bins=>[[2,0,8]]}),
    ?assertMatch(#{forecast:=#{predictions:=[#{result:=0},_] }},S),
    ?assertMatch(#{bins:=[[2,1,9]]},advance(S,?A,trace(1,0,7))),
    S2=start(q(),(o())#{bins=>[[2,0,1000000]]}),
    ?assertMatch(#{bins:=[[2,0,1000001]]},advance(S2,?A,trace(1,0,0))).

no_sibling_teaching_test() ->
    Ps=[[?A,?A],[?B,?A],[?C,?C]],O=(o())#{profiles=>Ps},
    Q=(q())#{tests=>maps:get(tests,q())++[[?C,0,[3,9]]]},
    S=start(Q,O),
    Separate=start(Q,O#{profiles=>[[?A,?A],[?B,?B],[?C,?C]]}),
    ?assertEqual(maps:get(forecast,S),maps:get(forecast,Separate)),
    ?assertNotEqual(pick(S,?A),pick(Separate,?A)),
    Next=advance(S,?A,trace(1,0,7)),
    ?assertMatch(#{profiles:=[[?C,?C]],forecast:=#{ranking:=[?C]},bins:=[[2,1,1]]},Next),
    ?assertEqual({error,invalid_eligibility},?S:next(Next,[?B])).

terminal_test() ->
    S1=advance(start(),?A,trace(1,0,0)),
    S2=advance(S1,?B,trace(5,9,4)),
    ?assertMatch({ok,_,null},?S:status(S2)),
    ?assertEqual(done,?S:next(S2,[])),
    ?assertEqual({error,closed},?S:observe(S2,[],<<"r">>,[])),
    ?assertMatch(#{profiles:=[],request:=#{tests:=[]},bins:=[[2,0,1]]},S2).

eligibility_receipt_test() ->
    S=start(),{execute,I,R,_}=?S:next(S,[?A,?B]),
    ?assertNotEqual(R,pick(S,I)),
    ?assertEqual({error,invalid_receipt},?S:observe(S,[I],R,[])),
    ?assertEqual({error,invalid_receipt},?S:observe(S,[?B],pick(S,?A),trace(5,9,4))),
    S1=advance(S,?A,trace(1,0,0)),
    ?assertEqual({error,invalid_receipt},?S:observe(S1,[?B],pick(S,?B),trace(5,9,4))),
    ?assertEqual({error,invalid_receipt},?S:observe(start(q(),(o())#{loss=>10}),[?A],
                                                   pick(S,?A),trace(1,0,0))).

held_overlap_test() ->
    Q=(q())#{tests=>[[?A,0,[3,0]],[?B,0,[3,9]]]},
    S=start(Q,o()),
    ?assertEqual({error,held_overlap},?S:observe(S,[?A],pick(S,?A),[[3,?A,[],0]])),
    ?assertEqual({error,invalid_session},?S:start(Q#{traces=>[[[3,?A,[],0]]]},o())).

invalid_observation_test() ->
    S=start(),R=pick(S,?A),
    lists:foreach(fun(Bad) ->
        ?assertEqual({error,invalid_observation},?S:observe(S,[?A],R,Bad))
    end,[[],trace(1,0,-1),trace(1,2,0),trace(5,9,0),[bad],
         [[1,?A,[],0]],[[1,?A,[],0],[0,?B,[],0]],
         [[1,?A,[],-1],[0,?B,[[<<"unknown">>,1]],0]]]),
    %% No model refresh is expected when there are no later targets. The
    %% same validation still rejects bad terminal traces in that case.
    S1=advance(S,?A,trace(1,0,1)),
    ?assertEqual({error,invalid_observation},
                 ?S:observe(S1,[?B],pick(S1,?B),[[5,?A,[],-1],[9,?B,[bad],0]])).

tamper_test() ->
    #{forecast:=F,request:=Q}=S=start(),
    lists:foreach(fun(Bad) ->
        ?assertEqual({error,invalid_session},?S:status(Bad)),
        ?assertEqual({error,invalid_session},?S:next(Bad,[?A])),
        ?assertEqual({error,invalid_session},?S:observe(Bad,[?A],pick(S,?A),trace(1,0,0)))
    end,[S#{digest=><<>>},S#{seal=><<>>},S#{forecast=>F#{ranking=>[]}},
         S#{forecast=>F#{raw=>[]}},S#{request=>Q#{traces=>[]}},
         S#{bins=>[[1,0,2]]},S#{chain=><<"old">>},S#{profiles=>[]},S#{extra=>3}]).

invalid_start_test() ->
    O=o(),Q=q(),
    lists:foreach(fun(Bad) -> ?assertEqual({error,invalid_session},?S:start(Q,Bad)) end,
        [O#{profiles=>[[?A,?B],[?A,?C]]},O#{profiles=>[[?A,?B],[?C,?C]]},
         O#{profiles=>[[?A,?B],[?B,<<>>]]},O#{bins=>[[0,0,1000001]]},
         O#{bins=>[[0,0,1],[0,1,1]]},O#{mode=><<"guess">>},O#{loss=>1},O#{other=>0}]),
    lists:foreach(fun(Bad) -> ?assertEqual({error,invalid_session},?S:start(Bad,O)) end,
        [Q#{tests=>lists:reverse(maps:get(tests,Q))},Q#{tests=>[[?A,0,[1]],[?B,1,[1]]]},
         Q#{extra=>1},Q#{tests=>[]},Q#{traces=>lists:duplicate(127,trace(1,1,0))}]).
