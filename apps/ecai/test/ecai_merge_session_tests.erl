-module(ecai_merge_session_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,ecai_merge_session).
-define(M,ecai_merge_learning).
-define(Ref,ecai_online_session).
-define(A,<<"a">>).
-define(B,<<"b">>).
-define(C,<<"c">>).

tr(X,Y,R)->[[X,?A,[],-1],[Y,?B,[],R]].
q()->#{id=><<"q">>,traces=>[tr(1,1,0),tr(2,1,0),tr(2,0,0)],
       tests=>[[?A,0,[1,0]],[?B,0,[5,9]]]}.
o()->#{profiles=>[[?A,<<"p">>],[?B,<<"r">>]],mode=><<"online">>,loss=>9,bins=>[]}.
json(X)->json:decode(iolist_to_binary(json:encode(X))).
run(Q,O,Fun)->
    {ok,P}=?S:start_link(Q,O),
    try Fun(P) after ?S:stop(P) end.
run(F)->run(q(),o(),F).

%% Compare full Track 31 outputs and all wire commitments at every prefix.
step(P,State,Eligible,Trace)->
    ?assertEqual(?Ref:status(State),?S:status(P)),
    {execute,Id,R,F}=?Ref:next(State,Eligible),
    ?assertEqual(F,?S:forecast(P)),
    {ok,#{id:=Id,receipt:=R,prediction:=Pred},Ph}=?S:next(P,Eligible),
    [Pred]=[V||#{test:=J}=V<-maps:get(predictions,F),J=:=Id],
    ?assertEqual(?M:phases(maps:get(trace,Pred)),Ph),
    {ok,Next}=?Ref:observe(State,Eligible,R,Trace),
    {ok,[D,Ticket,Stats,Ph]}=?S:observe(P,Eligible,R,Trace),
    ?assertEqual({ok,D,Ticket},?Ref:status(Next)),
    ?assertEqual({ok,D,Ticket},?S:status(P)),
    ?assertEqual(maps:get(forecast,Next),?S:forecast(P)),
    ?assert(maps:get(reused,Stats)=<maps:get(merged,Stats)),
    ?assert(maps:get(dirty,Stats)=<length(maps:get(profiles,Next))),
    Next.

wire_parity_test()->
    run(json(q()),json(o()),fun(P)->
        {ok,S}=?Ref:start(q(),o()),
        ?assertEqual({ok,<<"80efd0866fd56d81f2e05dbb948c52996bd0298c443147479b4aa0de268bb9ef">>,
            <<"790bb9e3a2b489e4c6c545b5f9c3c5e082339916eeae1b0a78d2c358f77d404a">>},?S:status(P)),
        ?assertEqual(ecai_online_learning:relations(maps:get(forecast,S)),?M:relations(?S:forecast(P))),
        S1=step(P,S,[?A],tr(1,0,7)),
        ?assertEqual([[2,1,1]],maps:get(bins,S1)),
        step(P,S1,[?B],tr(5,9,2)),
        ?assertEqual(done,?S:next(P,[])),
        ?assertEqual({error,closed},?S:observe(P,[],<<>>,[]))
    end).

pending_test()->
    run(fun(P)->
        S=?S:status(P),
        ?assertEqual({error,invalid_receipt},?S:observe(P,[?A],<<>>,tr(1,0,0))),
        {ok,#{receipt:=R},_}=Issue=?S:next(P,[?A,?B]),
        ?assertEqual(Issue,?S:next(P,[?B,?A])),
        ?assertEqual({error,pending_observation},?S:next(P,[?B])),
        ?assertEqual({error,invalid_receipt},?S:observe(P,[?A,?B],<<>>,[])),
        ?assertEqual({error,invalid_observation},?S:observe(P,[?A],R,[])),
        ?assertEqual(S,?S:status(P)),
        ?assertEqual(Issue,?S:next(P,[?A,?B]))
    end).

concurrent_duplicate_test()->
    run(fun(P)->
        {ok,#{receipt:=R},_}=?S:next(P,[?A]),
        Parent=self(),Ref=make_ref(),
        [spawn(fun()->Parent!{Ref,?S:observe(P,[?A],R,tr(1,0,7))} end)||_<-lists:seq(1,8)],
        Rows=[receive {Ref,V}->V after 1000->error(timeout) end||_<-lists:seq(1,8)],
        ?assertEqual(1,length([ok||{ok,_}<-Rows])),
        ?assertEqual(7,length([ok||{error,invalid_receipt}<-Rows])),
        ?assertMatch(#{ranking:=[?B]},?S:forecast(P))
    end).

invalid_eligibility_test()->
    run(fun(P)->
        [?assertMatch({error,_},?S:next(P,Bad))||Bad<-[[],[?C],[?B,?B],bad,[1]]],
        ?assertMatch({ok,#{id:=?A},_},?S:next(P,[?A]))
    end).

invalid_start_test()->
    Q=q(),O=o(),
    [?assertEqual({error,invalid_session},?S:start_link(Bad,O))||
        Bad<-[Q#{tests=>[]},Q#{extra=>1},Q#{tests=>lists:reverse(maps:get(tests,Q))},
              Q#{traces=>[tr(1,0,0)]},Q#{traces=>[tr(1,1,3),tr(1,1,2)]}]],
    [?assertEqual({error,invalid_session},?S:start_link(Q,Bad))||
        Bad<-[O#{loss=>1},O#{profiles=>[[?A,?A],[?A,?B]]},O#{mode=><<"other">>},
              O#{bins=>[[0,1,0]]},O#{bins=>[[1,0,1],[1,0,1]]}]].

invalid_observation_test()->
    run(fun(P)->
        {ok,#{receipt:=R},_}=Issued=?S:next(P,[?A]),
        [?assertEqual({error,invalid_observation},?S:observe(P,[?A],R,X))||
           X<-[[],tr(1,0,-1),tr(1,7,0),tr(5,9,1),[[1,?A,[],0]],[[1,?A,[],-1],bad],
               [[1,?A,[],-1],[0,?B,[[<<"forbidden">>,1]],7]]]],
        ?assertEqual(Issued,?S:next(P,[?A])),
        {ok,_}=?S:observe(P,[?A],R,tr(1,0,1)),
        {ok,#{receipt:=R1},_}=?S:next(P,[?B]),
        ?assertEqual({error,invalid_receipt},?S:observe(P,[?B],R,tr(5,9,0))),
        ?assertEqual({error,invalid_observation},?S:observe(P,[?B],R1,tr(5,9,-1)))
    end).

overlap_test()->
    run((q())#{tests=>[[?A,0,[3,4]],[?B,0,[3,5]]]},o(),fun(P)->
        {ok,#{receipt:=R},_}=?S:next(P,[?A]),
        ?assertEqual({error,held_overlap},?S:observe(P,[?A],R,[[3,?A,[],0]])),
        ?assertMatch({ok,_},?S:observe(P,[?A],R,tr(3,4,0)))
    end).

retire_profile_test()->
    Q=(q())#{tests=>maps:get(tests,q())++[[?C,0,[3,9]]]},
    O=(o())#{profiles=>[[?C,?C],[?A,?A],[?B,?A]]},
    run(Q,O,fun(P)->
        {ok,S}=?Ref:start(Q,O),step(P,S,[?A],tr(1,0,1)),
        ?assertMatch(#{ranking:=[?C]},?S:forecast(P)),
        ?assertEqual({error,invalid_eligibility},?S:next(P,[?B]))
    end).

reset_phases_test()->
    A= <<"plan">>,B= <<"console">>,X= <<"sync">>,
    T=[[0,A,[],-1],[2,B,[[<<"write">>,<<"resume">>,0,1]],-1],
       [1,B,[],-1],[6,X,[[<<"write">>,<<"resume">>,1,0]],-1],
       [3,A,[],-1],[0,A,[],-1],[0,B,[],0]],
    ?assertEqual([[1,A,0,1,0],[2,B,0,1,0],[3,B,0,2,0],[4,X,0,1,1],
                  [5,A,1,1,0],[6,A,1,2,0],[7,B,1,1,0]],?M:phases(T)).

perms([])->[[]];
perms(X)->[[I|T]||I<-X,T<-perms(X--[I])].
schedule(Order,Mode)->
    V=[{?A,tr(1,0,7)},{?B,tr(5,9,3)},{?C,tr(2,9,2)},{<<"d">>,tr(-1,0,0)}],
    Q=(q())#{tests=>[[I,0,[X,Y]]||{I,[[X|_],[Y|_]]}<-V]},
    O=(o())#{profiles=>[[I,I]||{I,_}<-V],mode=>Mode,bins=>[[2,0,8]]},
    run(Q,O,fun(P)->
        {ok,S}=?Ref:start(Q,O),
        Final=lists:foldl(fun(I,St)->step(P,St,[I],proplists:get_value(I,V)) end,S,Order),
        ?Ref:status(Final)
    end).
permutation_test_()->
    {timeout,30,fun()->
        [begin
            Results=[schedule(P,M)||P<-perms([?A,?B,?C,<<"d">>])],
            ?assertEqual(24,length(lists:usort(Results))),
            ?assertEqual(hd(Results),schedule([?A,?B,?C,<<"d">>],M))
         end||M<-[<<"raw">>,<<"online">>]]
    end}.

stable_cache_test()->
    #{traces:=Ts,tests:=Xs}=Q=q(),
    M=?M:new(Ts,Xs),
    {F,M1}=?M:forecast(Q,[],9,<<"online">>,M),
    %% An unchanged terminal cannot invalidate affected prefixes or require a new merge.
    M2=?M:insert(hd(Ts),M1),
    {F,#{stats:=Stats}}=?M:forecast(Q,[],9,<<"online">>,M2),
    ?assert(maps:get(merged,Stats)>0),
    ?assertEqual(maps:get(merged,Stats),maps:get(reused,Stats)),
    ?assertEqual(0,maps:get(dirty,Stats)).

prefix_miss_test()->
    Q=(q())#{traces=>[],tests=>[[?A,0,[1,2]],[?B,0,[1,3]]]},
    run(Q,o(),fun(P)->
        {ok,S}=?Ref:start(Q,o()),
        ?assertMatch(#{raw:=[#{trace:=[]},#{trace:=[]}]},?S:forecast(P)),
        S1=step(P,S,[?A],tr(1,2,4)),
        ?assertMatch(#{raw:=[#{trace:=[[1,?A,[],-1]]}]},?S:forecast(P)),
        step(P,S1,[?B],tr(1,3,1))
    end).
