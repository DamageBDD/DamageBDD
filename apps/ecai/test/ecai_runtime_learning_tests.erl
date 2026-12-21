-module(ecai_runtime_learning_tests).
-include_lib("eunit/include/eunit.hrl").
-define(L,ecai_runtime_learning).
-export([target/0]).
target()->ok.
x()->?L:hash([<<"test">>]).
s()->?L:new(<<"erm">>,x()).
ctx(I)->#{scope=><<"erm">>,profile=>x(),seq=>I,revision=>?L:hash([I]),build=>x()}.
query(State)->I=maps:get(seq,State),
    #{scope=><<"erm">>,profile=>x(),seq=>I+1,parent=>?L:root(State),base=>?L:hash([I])}.
tests()->#{<<"flow">>=>x(),<<"new">>=>x()}.
row()->#{suite=><<"flow">>,test_hash=>x(),passed=>true,trace=>#{complete=>true,events=>2,
    edges=>[[<<"flow">>,<<"test">>,0,<<"rate">>,<<"value">>,1,<<"descendant">>,2]]}}.
trained()->{ok,T}=?L:learn(s(),ctx(1),[row()]),T.
predict(S)->?L:predict(S,query(S),tests(),[<<"rate">>,<<"rate">>]).
function_match_test()->
    S=trained(),Q=query(S),
    F=fun(Keys)->?L:predict_mfas(S,Q,tests(),Keys) end,
    K=[<<"rate">>,<<"value">>,1],
    ?assertMatch({ok,#{ranking:=[<<"flow">>],observations:=[#{matched:=[K]}|_]}},F([K,K])),
    ?assertMatch({ok,#{ranking:=[]}},F([[<<"rate">>,<<"value">>,0],[<<"rate">>,<<"other">>,1]])),
    ?assertMatch({error,_},F([[<<"rate">>,<<"value">>,-1]])).
reject_before_running_test()->
    Parent=self(),Ref=make_ref(),
    Task={<<"flow">>,x(),[?MODULE],fun()->Parent!Ref,pass end},
    ?assertMatch({error,_},?L:observe(s(),ctx(2),[Task],#{})),
    ?assertMatch({error,_},?L:observe(s(),ctx(1),[Task,Task],#{})),
    receive Ref->?assert(false) after 5->ok end.
provenance_test()->
    S=trained(),
    {ok,#{ranking:=[<<"flow">>],observations:=[#{witness:=W,matched:=[<<"rate">>]},#{status:=no_history}]}}=predict(S),
    [R]=?L:relations(S),
    ?assertEqual(exercised,ecai_relation:predicate(R)),
    ?assertEqual(<<"rate">>,ecai_relation:object(R)),
    ?assertMatch(#{id:=W,seq:=1},ecai_relation:proof(R)).
stale_test()->
    S=trained(),Q=query(S),
    [begin
      ?assertEqual({error,stale_or_invalid_context},?L:predict(S,maps:merge(Q,Change),tests(),[]))
    end||Change<-[#{seq=>1},#{seq=>3},#{base=>x()},#{parent=>x()},#{profile=>?L:hash([2])},#{scope=><<"other">>}]],
    ?assertMatch({ok,#{ranking:=[],observations:=[#{status:=stale_test}]}},
          ?L:predict(S,Q,#{<<"flow">>=>?L:hash([2])},[<<"rate">>])).
replacement_test()->
    S=trained(), R=row(), T=maps:get(trace,R),
    [begin {ok,S2}=?L:learn(S,ctx(2),[Bad]),
           ?assertMatch({ok,#{ranking:=[]}},predict(S2)),?assertEqual([],?L:relations(S2))
     end||Bad<-[R#{passed:=false},R#{trace:=T#{complete:=false}},R#{trace:=T#{events:=0,edges:=[]}}]],
    ?assertMatch({error,_},?L:learn(S,ctx(1),[R])),
    ?assertMatch({error,_},?L:learn(S,ctx(2),[R,R])),
    ?assertMatch({error,_},?L:learn(S,ctx(2),[R#{trace:=T#{events:=8}}])).
persistence_test()->
    Tmp=filename:join(os:getenv("TMPDIR","/tmp"),"e13-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    S=trained(),Tip=?L:root(S),
    try
        {ok,Tip}=?L:save(Tmp,S),{ok,S}=?L:load(Tmp,Tip),
        ?assertEqual({error,eexist},?L:save(Tmp,S)),
        ?assertMatch({error,_},?L:load(Tmp,x())),
        {ok,B}=file:read_file(Tmp),
        ok=file:write_file(Tmp,binary:replace(B,<<"rate">>,<<"fake">>)),
        ?assertMatch({error,invalid_history},?L:load(Tmp,Tip))
    after file:delete(Tmp) end.
live_test()->
    Run=fun()->ok=apply(?MODULE,target,[]),pass end,
    {ok,S}=?L:observe(s(),ctx(1),[{<<"flow">>,x(),[?MODULE],Run}],#{}),
    ?assertMatch({ok,#{ranking:=[<<"flow">>]}},?L:predict(S,query(S),tests(),[atom_to_binary(?MODULE)])),
    {ok,S2}=?L:observe(S,ctx(2),[{<<"flow">>,x(),[?MODULE],fun()->error(broken) end}],#{}),
    ?assertMatch({ok,#{ranking:=[]}},?L:predict(S2,query(S2),tests(),[atom_to_binary(?MODULE)])).
