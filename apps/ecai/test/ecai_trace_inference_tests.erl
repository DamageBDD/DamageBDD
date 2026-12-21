-module(ecai_trace_inference_tests).
-include_lib("eunit/include/eunit.hrl").
-define(A,ecai_trace_inference).
-define(T,<<"a7eba376da80176e47a1688154fc62cc15085d995e627065406e0c6473b2c3a7">>).

tx()->[1,<<"tx">>,[[<<"raise">>,5],[<<"catch_event">>,5]],-1].
okstep()->[0,<<"tx">>,[],0].
q()->#{id=><<"q">>,traces=>[[tx(),okstep()],[okstep()]],tests=>[[<<"t">>,0,[1,1,0]]]}.
run(Q)->{ok,P}=?A:predict(Q),P.
pred(Q)->#{predictions:=[P]}=run(Q),P.
reject(Q)->
    ?assertEqual({error,invalid_prediction},?A:predict(Q)),
    ?assertEqual({error,invalid_receipt},?A:verify(Q,?T)).
w(K,A,B)->[<<"write">>,K,A,B].

unseen_recovery_test()->
    %% Two retries were never observed. Overlap at input 0 induces a loop.
    ?assertMatch(#{states:=1,ticket:=?T},run(q())),
    ?assertEqual(#{test=><<"t">>,score=>0,status=><<"pass">>,result=>0,
                   trace=>[tx(),tx(),okstep()],features=>[2,2,0]},pred(q())).
compensation_test()->
    T=[[1,<<"swap">>,[w(<<"a">>,0,1)],-1],
       [0,<<"check">>,[w(<<"b">>,2,3)],-1],
       [4,<<"back">>,[w(<<"a">>,1,0)],7]],
    Q=(q())#{traces=>[T],tests=>[[<<"t">>,0,[1,0,4]]]},
    ?assertMatch(#{features:=[0,0,1],status:= <<"fail">>,result:=7},pred(Q)).
temporary_write_test()->
    K= <<"status">>,
    ?assertEqual([0,1,0],?A:features([[1,<<"go">>,[w(K,0,2)],-1],
                               [2,<<"go">>,[w(K,2,1),w(K,1,2)],0]])).
cross_step_catch_test()->
    ?assertEqual([1,0,0],?A:features([[2,<<"f">>,[[<<"raise">>,1]],-1],
                    [5,<<"g">>,[[<<"catch_event">>,2],[<<"catch_event">>,1]],0]])).
unobserved_symbol_test()->
    T=tx(),
    ?assertMatch(#{status:= <<"unknown">>,result:= -1,trace:=[T]},
        pred((q())#{tests=>[[<<"t">>,0,[1,9,0]]]})).
incomplete_word_test()->
    ?assertMatch(#{status:= <<"unknown">>,result:= -1},pred((q())#{tests=>[[<<"t">>,0,[1,1]]]})).
early_terminal_test()->
    ?assertEqual([okstep()],maps:get(trace,pred((q())#{tests=>[[<<"t">>,0,[0,9]]]}))).
cold_test()->
    ?assertMatch(#{states:=1,edges:=[],predictions:=[#{status:= <<"unknown">>,trace:=[]}]},
          run((q())#{traces=>[]})).
no_overlap_test()->
    ?assertMatch(#{states:=2,predictions:=[#{status:= <<"unknown">>}]},
                   run((q())#{traces=>[[tx(),okstep()]]})).
successor_conflict_test()->
    %% Merging states after 1 and 2 would make the shared child input 0
    %% simultaneously output two different result codes.
    X=[2,<<"x">>,[],-1], Y=[0,<<"tx">>,[],1], Z=[9,<<"z">>,[],-1],
    Q=(q())#{traces=>[[tx(),Z,okstep()],[X,Z,Y]],
             tests=>[[<<"a">>,0,[1,9,0]],[<<"b">>,0,[2,9,0]]]},
    ?assertMatch(#{states:=5,predictions:=[#{status:= <<"pass">>},#{status:= <<"fail">>}]},run(Q)).
unknown_write_test()->
    W=[1,<<"go">>,[w(<<"k">>,1,2)],-1],
    Q=(q())#{traces=>[[W,okstep()],[okstep()]]},
    ?assertMatch(#{status:= <<"unknown">>,trace:=[W]},pred(Q)).
order_independence_test()->
    X=(q())#{traces=>[[okstep()],[tx(),okstep()],[okstep()]]},
    ?assertEqual(run(q()),run(X)),
    ?assertEqual(run(q()),run(json:decode(iolist_to_binary(json:encode(X))))).
priority_test()->
    Q=(q())#{tests=>[[<<"a">>,0,[0]],[<<"b">>,0,[1]],[<<"c">>,1,[0]]]},
    ?assertMatch(#{ranking:=[<<"c">>,<<"b">>,<<"a">>]},run(Q)).
contradiction_test()->
    reject((q())#{traces=>[[tx(),okstep()],[[1,<<"tx">>,[],0]]]}),
    reject((q())#{traces=>[[okstep()],[[0,<<"tx">>,[],8]]]}).
malformed_test()->
    reject((q())#{truth=>1}),
    [reject((q())#{traces=>[T]})||T<-[[],[tx()],[okstep(),tx()],
         [[1,<<"a">>,[[<<"raise">>,false]],0]],[[0,<<"a">>,[w(<<"k">>,0,1),w(<<"k">>,0,2)],0]],
         [[0,<<"a">>,[[<<"read">>,0]],0]],[[0,<<"a">>,[],9007199254740992]]]],
    [reject((q())#{tests=>Xs})||Xs<-[[],[[<<"a">>,0,[]]],[[<<"a">>,0,[1]],[<<"a">>,0,[2]]],
        [[<<"a">>,-1,[1]]],[[<<"a">>,0,[false]]],[[<<"a">>,0,[1],fail]]]].
limits_test()->
    reject((q())#{traces=>[lists:duplicate(256,tx())++[okstep()]]}),
    reject((q())#{tests=>[[<<"t">>,0,lists:duplicate(4097,1)]]}).
receipt_test()->
    ?assertEqual(ok,?A:verify(q(),?T)),
    ?assertEqual({error,invalid_receipt},?A:verify((q())#{id=><<"z">>},?T)),
    ?assertEqual({error,invalid_receipt},?A:verify((q())#{tests=>[[<<"t">>,1,[1,1,0]]]},?T)).
advisory_test()->
    [R]=?A:relations(q()),
    ?assertEqual(inferred_trace_priority,ecai_relation:predicate(R)),
    ?assertEqual({?T,1},ecai_relation:object(R)),
    ?assertMatch(#{authority:=advisory,ticket:=?T},ecai_relation:proof(R)).

provenance_test()->
    A= <<"a">>,
    T=[[1,<<"swap">>,[w(A,0,1)],-1],
       [1,<<"read">>,[[<<"raise">>,8]],-1],
       [0,<<"swap">>,[[<<"catch_event">>,8],w(A,1,0)],0]],
    ?assertEqual([[<<"repeat">>,<<"swap">>,1,3],
                  [<<"caught">>,8,2,1,3,1],
                  [<<"inverse">>,A,0,1,1,3]],?A:witnesses(T)).
same_code_nested_test()->
    T=[[4,<<"run">>,[[<<"raise">>,3],[<<"raise">>,3],[<<"catch_event">>,3],
                     [<<"catch_event">>,3],[<<"catch_event">>,3]],7]],
    ?assertEqual([[<<"caught">>,3,1,2,1,3],[<<"caught">>,3,1,1,1,4]],?A:witnesses(T)).
