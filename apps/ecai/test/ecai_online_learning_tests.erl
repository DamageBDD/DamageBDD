-module(ecai_online_learning_tests).
-include_lib("eunit/include/eunit.hrl").
-define(M,ecai_online_learning).
-define(A,<<"a">>).
-define(B,<<"b">>).
-define(C,<<"c">>).
-define(ON,<<"online">>).
-define(RAW,<<"raw">>).

t(X,Y) -> [[X,<<"request">>,[],-1],[Y,<<"response">>,[],0]].
q() ->
    %% Inputs 1 and 3 share continuation 1 with input 2. The learner can
    %% infer a zero terminal for reply 0 from the corresponding edge of 2.
    #{id=><<"synthetic">>,traces=>[t(1,1),t(2,1),t(2,0),t(3,1)],
      tests=>[[?A,0,[1,0]],[?B,1,[3,0,7]],[?C,0,[1,9]]]}.

run(Q,Bins,Loss,Mode) ->
    {ok,F}=?M:forecast(Q,Bins,Loss,Mode),F.
online(Bins) -> run(q(),Bins,9,?ON).
invalid(Q,Bins,L,M) ->
    ?assertEqual({error,invalid_forecast},?M:forecast(Q,Bins,L,M)).

known_and_partial_test() ->
    #{predictions:=Ps,raw:=Raw,keys:=Ks,ranking:=Order}=run(q(),[],9,?RAW),
    ?assertEqual([2,3,-1],Ks),
    ?assertEqual([?B,?C,?A],Order),
    ?assertEqual(Ps,Raw),
    ?assertMatch([#{result:=0,score:=0},#{result:=0,score:=2},
                  #{result:=-1,score:=1,trace:=[_] }],Ps),
    #{predictions:=[A,B,C],raw:=Raw}=online([]),
    ?assertMatch(#{trace:=[],result:=-1,features:=[0,0,0]},A),
    ?assertMatch(#{trace:=[],status:=<<"unknown">>},B),
    ?assertEqual(lists:last(Raw),C).

flags_test() ->
    #{traces:=Traces}=Q=q(),
    %% Symbol 0 can also lead to a continuation. The terminal pair at
    %% depth 3 for input 1 has previously occurred after a different prefix.
    Q1=Q#{traces=>[t(0,7),[[9,<<"outer">>,[],-1]|t(1,0)]|Traces]},
    ?assertMatch(#{keys:=[14,11,-1]},run(Q1,[],9,?RAW)).

risk_transition_test() ->
    Bins=[[2,0,7],[3,0,8]],
    %% 1/9 times loss nine is a tie, so the forecast is withheld.
    ?assertMatch(#{predictions:=[#{result:=-1},#{result:=0},_]},online(Bins)),
    Passed=?M:update(Bins,2,0,0),
    ?assertEqual([[2,0,8],[3,0,8]],Passed),
    ?assertMatch(#{ranking:=[?B,?C,?A]},online(Passed)),
    Failed=?M:update(Passed,3,0,2),
    ?assertEqual([[2,0,8],[3,1,9]],Failed),
    ?assertMatch(#{predictions:=[#{result:=0},#{result:=-1},_]},online(Failed)),
    ?assertMatch(#{predictions:=[#{result:=0},#{result:=0},_]},run(q(),Failed,5,?ON)).

counting_test() ->
    B=[[1,2,7],[15,0,1999999]],
    ?assertEqual(B,?M:update(B,-1,-1,1)),
    ?assertEqual([[1,2,7],[5,1,1],[15,0,1999999]],?M:update(B,5,2,1)),
    ?assertEqual([[1,2,7],[15,0,2000000]],?M:update(B,15,2,2)),
    ?assertEqual([[1,3,8],[15,0,1999999]],?M:update(B,1,5,0)).

ticket_test() ->
    #{traces:=Ts}=Q=q(),
    Bins=[[2,0,10]],F=online(Bins),
    ?assertEqual(F,run(json:decode(iolist_to_binary(json:encode(Q))),Bins,9,?ON)),
    ?assertEqual(F,run(Q#{traces=>lists:reverse(Ts)},Bins,9,?ON)),
    %% Each change affects the receipt even if masked decisions are identical.
    lists:foreach(fun(Other) ->
        ?assertNotEqual(maps:get(ticket,F),maps:get(ticket,Other))
    end,[run(Q,Bins,8,?ON),run(Q,Bins,9,?RAW),online(Bins++[[13,1,9]])]).

relations_test() ->
    #{ticket:=Ticket,predictions:=Ps,keys:=Keys,ranking:=Rank}=F=online([[3,0,8]]),
    Rs=?M:relations(F),
    ?assertEqual(3,length(Rs)),
    lists:foreach(fun({#{test:=I}=P,K,R}) ->
        ?assertEqual({suite,I},ecai_relation:subject(R)),
        ?assertEqual(online_trace_priority,ecai_relation:predicate(R)),
        {Ticket,N}=ecai_relation:object(R),
        ?assertEqual(I,lists:nth(N,Rank)),
        ?assertMatch(#{prediction:=P,ticket:=Ticket,authority:=advisory,
                       evidence_bin:=K,version:=<<"ecai.online/31">>},ecai_relation:proof(R))
    end,lists:zip3(Ps,Keys,Rs)),
    ?assertMatch(#{prediction:=#{status:=<<"unknown">>}},ecai_relation:proof(hd(Rs))),
    ?assertEqual({Ticket,1},ecai_relation:object(lists:nth(2,Rs))).

malformed_forecast_test() ->
    Q=q(),
    lists:foreach(fun(B) -> invalid(Q,B,9,?ON) end,
                  [[[16,0,1]],[[1,1,0]],[[0,-1,1]],[[0,0,2000001]],
                   [[0,0,1],[0,1,2]],[[3,0,1],[1,0,1]],[[0,0.0,1]]]),
    lists:foreach(fun(L) -> invalid(Q,[],L,?ON) end,[1,65,9.0]),
    invalid(Q,[],9,online),
    lists:foreach(fun(Bad) -> invalid(Bad,[],9,?RAW) end,
         [Q#{extra=>1},Q#{tests=>[]},Q#{tests=>[[?A,0,lists:duplicate(65,1)]]},
          Q#{traces=>lists:duplicate(129,t(1,1))},
          Q#{traces=>[t(1,1),[[1,<<"contradiction">>,[],1]]]}]).

malformed_update_test() ->
    lists:foreach(fun({B,K,P,Y}) -> ?assertException(error,_,?M:update(B,K,P,Y)) end,
        [{[],-1,0,0},{[],2,-1,1},{[],16,2,1},{[],0,2,-1},{[],0,2,1.0},
         {[[0,0,2000000]],0,0,1},{[[0,1,0]],-1,-1,1}]).
