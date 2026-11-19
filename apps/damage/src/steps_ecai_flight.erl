%% DamageBDD discovery uses the existing steps_* / step/6 convention.
-module(steps_ecai_flight).
-export([step/6]).
step(_,_,documentation,_,["the ECAI flight scenario",_],_) -> "GIVEN: select a packaged synthetic flight scenario";
step(_,_,documentation,_,["I evaluate the ECAI flight routes"],_) -> "WHEN: retrieve bounded candidates and evaluate current constraints";
step(_,_,documentation,_,["the ECAI flight proposals replay exactly"],_) -> "THEN: recompute the complete receipt from the packaged fixture";
step(_,_,documentation,_,["the ECAI flight proposals avoid closed corridors"],_) -> "THEN: check every selected corridor against the declared closures";
step(_,_,documentation,_,["the ECAI flight plan blocks stale telemetry"],_) -> "THEN: ECA303 has no proposed route in the stale scenario";
step(_,_,documentation,_,["the ECAI flight plan has no feasible routes"],_) -> "THEN: no routing proposals are present";
step(_,Ctx,_,_,["the ECAI flight scenario",Id0],_) ->
    Id=unicode:characters_to_binary(Id0),
    case ecai_flight_router:normalize(#{<<"scenario">>=>Id},ecai_flight_fixture:get()) of
        {ok,O}->Ctx#{ecai_flight_options=>O};
        _->Ctx#{fail=><<"Unknown ECAI flight scenario">>}
    end;
step(_,Ctx,_,_,["I evaluate the ECAI flight routes"],_) ->
    attempt(Ctx,fun()->
        F=ecai_flight_fixture:get(),I=ecai_flight_router:build_index(F,ecai_flight_identity:mode()),
        {ok,R}=ecai_flight_router:plan(maps:get(ecai_flight_options,Ctx),F,I),
        Ctx#{ecai_flight_result=>R,ecai_flight_index=>I}
    end);
step(_,Ctx,_,_,["the ECAI flight proposals replay exactly"],_) ->
    attempt(Ctx,fun()->
        Receipt=maps:get(<<"receipt">>,maps:get(ecai_flight_result,Ctx)),
        {ok,#{<<"verified">>:=true}}=ecai_flight_router:verify(Receipt,ecai_flight_fixture:get(),maps:get(ecai_flight_index,Ctx)),Ctx
    end);
step(_,Ctx,_,_,["the ECAI flight proposals avoid closed corridors"],_) ->
    attempt(Ctx,fun()->
        R=maps:get(ecai_flight_result,Ctx),Receipt=maps:get(<<"receipt">>,R),
        Closed=maps:get(<<"closed_edges">>,maps:get(<<"request">>,Receipt)),
        lists:foreach(fun(Row)->case maps:get(<<"selected">>,Row) of
            null->ok;C->true=maps:get(<<"feasible">>,C),
                []=[E||E<-maps:get(<<"edges">>,C),lists:member(E,Closed)] end
        end,maps:get(<<"flights">>,maps:get(<<"result">>,Receipt))),Ctx
    end);
step(_,Ctx,_,_,["the ECAI flight plan blocks stale telemetry"],_) ->
    attempt(Ctx,fun()->
        Rows=maps:get(<<"flights">>,maps:get(<<"result">>,maps:get(<<"receipt">>,maps:get(ecai_flight_result,Ctx)))),
        [#{<<"status">>:=<<"stale_tracking">>,<<"selected">>:=null}]=[R||R<-Rows,maps:get(<<"id">>,R)=:=<<"ECA303">>],Ctx
    end);
step(_,Ctx,_,_,["the ECAI flight plan has no feasible routes"],_) ->
    attempt(Ctx,fun()->
        Summary=maps:get(<<"summary">>,maps:get(<<"result">>,maps:get(<<"receipt">>,maps:get(ecai_flight_result,Ctx)))),
        0=maps:get(<<"proposals">>,Summary),Ctx
    end).
attempt(Ctx,Fun)->try Fun() catch _:_ ->Ctx#{fail=><<"ECAI synthetic flight assertion failed">>} end.
