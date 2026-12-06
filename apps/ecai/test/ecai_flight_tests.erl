-module(ecai_flight_tests).
-include_lib("eunit/include/eunit.hrl").
fixture()->ecai_flight_fixture:get().
index()->ecai_flight_router:build_index(fixture(),sha256_fallback).
run(Scenario)->{ok,R}=ecai_flight_router:plan(#{<<"scenario">>=>Scenario},fixture(),index()),R.
rows(R)->maps:get(<<"flights">>,maps:get(<<"result">>,maps:get(<<"receipt">>,R))).
summary(R)->maps:get(<<"summary">>,maps:get(<<"result">>,maps:get(<<"receipt">>,R))).
row(Id,R)->hd([F||F<-rows(R),maps:get(<<"id">>,F)=:=Id]).
normal_test()->?assertEqual(6,maps:get(<<"proposals">>,summary(run(<<"normal">>)))).
storm_test()->
    R=run(<<"storm">>),?assertEqual(6,maps:get(<<"proposals">>,summary(R))),
    ?assertEqual(2,maps:get(<<"baseline_feasible">>,summary(R))),
    lists:foreach(fun(F)->C=maps:get(<<"selected">>,F),
        ?assertEqual([], [E||E<-maps:get(<<"edges">>,C),lists:member(E,[<<"CTR-CST">>,<<"CST-SYD">>])])
    end,rows(R)).
stale_test()->F=row(<<"ECA303">>,run(<<"stale">>)),?assertEqual(null,maps:get(<<"selected">>,F)),?assertEqual(<<"stale_tracking">>,maps:get(<<"status">>,F)).
fuel_test()->F=row(<<"ECA101">>,run(<<"fuel">>)),?assertEqual(null,maps:get(<<"selected">>,F)),?assert(lists:member(<<"fuel_reserve">>,maps:get(<<"rejections">>,F))).
isolated_test()->?assertEqual(0,maps:get(<<"proposals">>,summary(run(<<"isolated">>)))).
airport_test()->R=run(<<"airport">>),?assertEqual(4,maps:get(<<"diverted">>,summary(R))),
    lists:foreach(fun(F)->?assertNotEqual(<<"SYD">>,maps:get(<<"landing">>,maps:get(<<"selected">>,F))) end,rows(R)).
canonical_test()->?assertEqual(<<"F0D693C0976FD1B3972CF0D1D4245B053C6071D32DB59FB80F1FF7B2713C67A1">>,
    ecai_flight_identity:digest(#{<<"a">>=>1,<<"b">>=>[true,null,<<195,169>>]})).
invalid_options_test()->lists:foreach(fun(O)->?assertEqual({error,invalid_flight_options},ecai_flight_router:normalize(O,fixture())) end,
    [[],#{<<"tick">>=>true},#{<<"tick">>=>-1},#{<<"tick">>=>4},#{<<"objective">>=><<"magic">>},
     #{<<"closed_edges">>=>[<<"NONEXISTENT">>]},#{<<"url">>=><<"http://example.org">>}]).
budget_test()->{_,Complete}=ecai_flight_router:paths(<<"WST">>,<<"SYD">>,maps:get(<<"edges">>,fixture()),6,1),?assertEqual(false,Complete).
replay_all_test_()->{timeout,60,fun()->
    F=fixture(),I=index(),
    lists:foreach(fun({Scenario,Obj,Tick})->
        {ok,R}=ecai_flight_router:plan(#{<<"scenario">>=>Scenario,<<"objective">>=>Obj,<<"tick">>=>Tick},F,I),
        ?assertMatch({ok,#{<<"verified">>:=true}},ecai_flight_router:verify(maps:get(<<"receipt">>,R),F,I))
    end,[{maps:get(<<"id">>,S),O,T}||S<-maps:get(<<"scenarios">>,F),O<-[<<"time">>,<<"fuel">>],T<-lists:seq(0,3)])
end}.
tamper_test()->R=run(<<"storm">>),Receipt=maps:get(<<"receipt">>,R),Result=maps:get(<<"result">>,Receipt),
    Changed=Result#{<<"summary">>=>#{}},Forged=Receipt#{<<"result">>=>Changed,<<"result_sha256">>=>ecai_flight_identity:digest(Changed)},
    ?assertEqual({error,receipt_mismatch},ecai_flight_router:verify(Forged,fixture(),index())).
