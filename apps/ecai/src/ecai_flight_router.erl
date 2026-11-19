%% Bounded deterministic flight-routing demonstration, never operational dispatch.
%% Graph search builds a catalogue; ECAI identifies/retrieves it. Curve geometry
%% is NOT an aviation distance metric and does not prove route optimality.
-module(ecai_flight_router).
-export([build_index/2, normalize/2, plan/3, verify/3, paths/5]).

build_index(F, Mode) ->
    Nodes = maps:get(<<"nodes">>,F), Edges = maps:get(<<"edges">>,F),
    Policy = maps:get(<<"policy">>,F), Revision = maps:get(<<"revision">>,F),
    Namespace = ecai_flight_identity:digest(#{<<"revision">>=>Revision,
        <<"nodes">>=>Nodes,<<"edges">>=>Edges,<<"policy">>=>Policy}),
    Airports = [maps:get(<<"id">>,N) || N <- Nodes, maps:get(<<"kind">>,N) =:= <<"airport">>],
    Pairs = lists:foldl(fun({From,To}, Acc) ->
        Identity = pair_key(Namespace,From,To,Policy,Mode),
        {Paths, Complete} = paths(From,To,Edges,maps:get(<<"max_legs">>,Policy),
                                  maps:get(<<"max_expansions">>,Policy)),
        maps:put(maps:get(<<"key">>,Identity),
            #{identity=>Identity,paths=>Paths,complete=>Complete},Acc)
    end, #{}, [{maps:get(<<"id">>,N),A} || N <- Nodes, A <- Airports]),
    #{mode=>Mode,pairs=>Pairs,revision=>Revision,namespace=>Namespace,policy=>Policy}.

pair_key(Revision,From,To,Policy,Mode) ->
    ecai_flight_identity:key([<<"route-catalogue/v1">>,Revision,From,To,Policy],Mode).

%% A global expansion budget is shared across every branch of a pair search.
%% Depth is a declared catalogue boundary, not a claim of unbounded completeness.
paths(From, To, Edges, MaxLegs, Budget) ->
    {Found, _Left, Complete} = walk(From,To,Edges,MaxLegs,Budget,[From],[]),
    {lists:sort(Found),Complete}.
walk(_At,_To,_Edges,_Depth,0,_Seen,_Route) -> {[],0,false};
walk(At,At,_Edges,_Depth,Budget,_Seen,Route) -> {[lists:reverse(Route)],Budget-1,true};
walk(_At,_To,_Edges,0,Budget,_Seen,_Route) -> {[],Budget-1,true};
walk(At,To,Edges,Depth,Budget,Seen,Route) ->
    Next = lists:sort(fun(A,B)->maps:get(<<"id">>,A) < maps:get(<<"id">>,B) end,
        [E || E <- Edges, maps:get(<<"source">>,E)=:=At,
             not lists:member(maps:get(<<"target">>,E),Seen)]),
    lists:foldl(fun(E,{Paths0,Left,Complete0}) ->
        Target = maps:get(<<"target">>,E),
        {More,Remaining,Complete1} = walk(Target,To,Edges,Depth-1,Left,
            [Target|Seen],[maps:get(<<"id">>,E)|Route]),
        {Paths0++More,Remaining,Complete0 andalso Complete1}
    end,{[],Budget-1,true},Next).

normalize(Input,F) when is_map(Input), map_size(Input)=<9 ->
    Allowed=[<<"scenario">>,<<"objective">>,<<"tick">>,<<"closed_edges">>,
        <<"closed_airports">>,<<"congestion">>,<<"stale_tracking">>,<<"tight_fuel">>],
    try
        true = lists:all(fun(K)->lists:member(K,Allowed) end,maps:keys(Input)),
        Scenario=maps:get(<<"scenario">>,Input,<<"normal">>),
        true=lists:member(Scenario,[maps:get(<<"id">>,S)||S<-maps:get(<<"scenarios">>,F)]),
        Objective=maps:get(<<"objective">>,Input,<<"time">>),
        true=lists:member(Objective,[<<"time">>,<<"fuel">>]),
        Tick=maps:get(<<"tick">>,Input,0), true=is_integer(Tick) andalso Tick>=0 andalso Tick=<3,
        Defaults=scenario(Scenario,F),
        Options=maps:merge(Defaults,Input),
        ClosedEdges=validated_ids(maps:get(<<"closed_edges">>,Options),
            [maps:get(<<"id">>,E)||E<-maps:get(<<"edges">>,F)]),
        ClosedAirports=validated_ids(maps:get(<<"closed_airports">>,Options),
            [maps:get(<<"id">>,N)||N<-maps:get(<<"nodes">>,F),maps:get(<<"kind">>,N)=:=<<"airport">>]),
        lists:foreach(fun(K)->true=is_boolean(maps:get(K,Options)) end,
            [<<"congestion">>,<<"stale_tracking">>,<<"tight_fuel">>]),
        {ok,Options#{<<"scenario">>=>Scenario,<<"objective">>=>Objective,<<"tick">>=>Tick,
            <<"closed_edges">>=>ClosedEdges,<<"closed_airports">>=>ClosedAirports}}
    catch _:_ -> {error,invalid_flight_options} end;
normalize(_,_) -> {error,invalid_flight_options}.
validated_ids(Ids,Allowed) when is_list(Ids),length(Ids)=<32 ->
    true=lists:all(fun(I)->is_binary(I) andalso lists:member(I,Allowed) end,Ids),
    lists:usort(Ids).
scenario(Id,F) ->
    Empty=#{<<"closed_edges">>=>[],<<"closed_airports">>=>[],<<"congestion">>=>false,
            <<"stale_tracking">>=>false,<<"tight_fuel">>=>false},
    case Id of
        <<"storm">> -> Empty#{<<"closed_edges">>=>[<<"CTR-CST">>,<<"CST-SYD">>]};
        <<"airport">> -> Empty#{<<"closed_airports">>=>[<<"SYD">>]};
        <<"congestion">> -> Empty#{<<"congestion">>=>true};
        <<"stale">> -> Empty#{<<"stale_tracking">>=>true};
        <<"fuel">> -> Empty#{<<"tight_fuel">>=>true};
        <<"isolated">> -> Empty#{<<"closed_airports">>=>
            [maps:get(<<"id">>,N)||N<-maps:get(<<"nodes">>,F),maps:get(<<"kind">>,N)=:=<<"airport">>]};
        _ -> Empty
    end.

plan(Input,F,Index) ->
    case normalize(Input,F) of
        {error,_}=Error -> Error;
        {ok,Options} ->
            Snapshot=snapshot(F,Options),
            Flights=lists:sort(fun(A,B)->{maps:get(<<"priority">>,A),maps:get(<<"id">>,A)} <
                {maps:get(<<"priority">>,B),maps:get(<<"id">>,B)} end,maps:get(<<"flights">>,Snapshot)),
            {Rows,_,_}=lists:foldl(fun(Flight,{Rows0,Slots,BaselineSlots})->
                {Row,Slots1,BaselineSlots1}=allocate(Flight,Snapshot,Index,Options,Slots,BaselineSlots),
                {Rows0++[Row],Slots1,BaselineSlots1}
            end,{[],#{},#{}},Flights),
            Result=#{<<"flights">>=>Rows,<<"summary">>=>summary(Rows)},
            Receipt=#{<<"schema">>=><<"ecai-flight-receipt/v1">>,<<"network_revision">>=>maps:get(<<"revision">>,F),
                <<"request">>=>Options,<<"snapshot_sha256">>=>ecai_flight_identity:digest(Snapshot),
                <<"result">>=>Result,<<"result_sha256">>=>ecai_flight_identity:digest(Result)},
            {ok,#{<<"receipt">>=>Receipt,<<"snapshot">>=>Snapshot,
                <<"index_identity">>=>ecai_flight_identity:key(Snapshot,maps:get(mode,Index)),
                <<"catalogue_pairs">>=>map_size(maps:get(pairs,Index)),
                <<"notice">>=><<"Simulation only. Integrity hashes are not signatures or aviation safety certification. Proposal only; no dispatch action exists.">>}}
    end.

snapshot(F,O) ->
    Edges=[case maps:get(<<"congestion">>,O) andalso lists:member(maps:get(<<"id">>,E),
            [<<"CTR-CST">>,<<"CST-SYD">>,<<"CBR-SYD">>]) of
                true->E#{<<"capacity">>=>1};false->E end || E<-maps:get(<<"edges">>,F)],
    Tick=maps:get(<<"tick">>,O),
    Flights=[advance(Flight,Tick,Edges,O)||Flight<-maps:get(<<"flights">>,F)],
    #{<<"revision">>=>maps:get(<<"revision">>,F),<<"nodes">>=>maps:get(<<"nodes">>,F),
      <<"edges">>=>Edges,<<"flights">>=>Flights,<<"policy">>=>maps:get(<<"policy">>,F),<<"options">>=>O}.
advance(F,Tick,Edges,O) ->
    Planned=maps:get(<<"planned">>,F),I=min(Tick,length(Planned)-1),
    Prefix=lists:sublist(Planned,I+1), Rem=lists:nthtail(I,Planned),
    {SpentMin,SpentFuel}=totals(edge_ids(Prefix),Edges),
    Id=maps:get(<<"id">>,F),
    Fuel=case maps:get(<<"tight_fuel">>,O) andalso Id=:=<<"ECA101">> of
        true->1800;false->maps:get(<<"fuel_kg">>,F)-SpentFuel end,
    Age=case maps:get(<<"stale_tracking">>,O) andalso Id=:=<<"ECA303">> of
        true->181;false->maps:get(<<"age_s">>,F) end,
    F#{<<"current">>=>hd(Rem),<<"remaining_plan">>=>Rem,<<"fuel_kg">>=>Fuel,
       <<"max_minutes">>=>maps:get(<<"max_minutes">>,F)-SpentMin,<<"age_s">>=>Age}.
edge_ids([_]) -> [];
edge_ids([A,B|Tail]) -> [<<A/binary,"-",B/binary>>|edge_ids([B|Tail])].
edge(Id,Edges) -> hd([E||E<-Edges,maps:get(<<"id">>,E)=:=Id]).
node(Id,S) -> hd([N||N<-maps:get(<<"nodes">>,S),maps:get(<<"id">>,N)=:=Id]).
totals(Ids,Edges) -> lists:foldl(fun(Id,{M,F})->E=edge(Id,Edges),
    {M+maps:get(<<"minutes">>,E),F+maps:get(<<"fuel_kg">>,E)} end,{0,0},Ids).

allocate(F,S,I,O,Slots,BaseSlots) ->
    BaseIds=edge_ids(maps:get(<<"remaining_plan">>,F)),
    Dest=maps:get(<<"destination">>,F),
    Base=assess(BaseIds,Dest,F,S,O,BaseSlots),
    Arrived=maps:get(<<"current">>,F)=:=Dest,
    Fresh=maps:get(<<"age_s">>,F)=<maps:get(<<"telemetry_ttl_s">>,maps:get(<<"policy">>,S)),
    Row0=#{<<"id">>=>maps:get(<<"id">>,F),<<"current">>=>maps:get(<<"current">>,F),
        <<"destination">>=>Dest,<<"passengers">>=>maps:get(<<"passengers">>,F),
        <<"age_s">>=>maps:get(<<"age_s">>,F),<<"baseline">>=>Base,
        <<"fuel_available_kg">>=>maps:get(<<"fuel_kg">>,F),<<"reserve_kg">>=>maps:get(<<"reserve_kg">>,F)},
    BaseSlots1=case maps:get(<<"feasible">>,Base) andalso Fresh andalso not Arrived of
        true->reserve(Base,BaseSlots);false->BaseSlots end,
    case {Fresh,Arrived} of
        {false,_} -> {Row0#{<<"status">>=><<"stale_tracking">>,<<"selected">>=>null,
            <<"alternatives">>=>[],<<"rejections">>=>[<<"telemetry_expired">>],
            <<"catalogue_complete">>=>true,<<"candidate_count">>=>0},Slots,BaseSlots1};
        {true,true} -> {Row0#{<<"status">>=><<"arrived">>,<<"selected">>=>null,
            <<"alternatives">>=>[],<<"rejections">>=>[],
            <<"catalogue_complete">>=>true,<<"candidate_count">>=>0},Slots,BaseSlots1};
        _ ->
            Targets=[Dest|maps:get(<<"alternates">>,F)],
            {Candidates,Complete}=candidates(F,S,I,O,Targets,Slots),
            Good=lists:sort(fun(A,B)->rank(A,Dest,O)<rank(B,Dest,O) end,
                [C||C<-Candidates,maps:get(<<"feasible">>,C)]),
            Rejections=lists:usort(lists:append([maps:get(<<"reasons">>,C)||C<-Candidates])),
            Row1=Row0#{<<"candidate_count">>=>length(Candidates),<<"catalogue_complete">>=>Complete,
                <<"rejections">>=>Rejections},
            case {Complete,Good} of
                {false,_} -> {Row1#{<<"status">>=><<"search_limit">>,<<"selected">>=>null,
                    <<"alternatives">>=>[]},Slots,BaseSlots1};
                {true,[]} -> {Row1#{<<"status">>=><<"no_feasible_route">>,<<"selected">>=>null,
                    <<"alternatives">>=>[]},Slots,BaseSlots1};
                {true,[Best|Rest]} ->
                    Status=case {maps:get(<<"landing">>,Best)=:=Dest,maps:get(<<"edges">>,Best)=:=BaseIds} of
                        {false,_}-> <<"diverted">>;{true,true}-> <<"on_plan">>;_-> <<"rerouted">> end,
                    {Row1#{<<"status">>=>Status,<<"selected">>=>Best,
                        <<"alternatives">>=>lists:sublist(Rest,2)},reserve(Best,Slots),BaseSlots1}
            end
    end.
candidates(F,S,I,O,Targets,Slots) ->
    lists:foldl(fun(Target,{Acc,Complete0})->
        Key=pair_key(maps:get(namespace,I),maps:get(<<"current">>,F),Target,maps:get(policy,I),maps:get(mode,I)),
        Entry=maps:get(maps:get(<<"key">>,Key),maps:get(pairs,I)),
        true=maps:get(<<"sha256">>,maps:get(identity,Entry))=:=maps:get(<<"sha256">>,Key),
        Cs=[assess(Path,Target,F,S,O,Slots)||Path<-maps:get(paths,Entry)],
        {Acc++Cs,Complete0 andalso maps:get(complete,Entry)}
    end,{[],true},Targets).
rank(C,Dest,O) ->
    TargetRank=case maps:get(<<"landing">>,C)=:=Dest of true->0;false->1 end,
    M=maps:get(<<"minutes">>,C),F=maps:get(<<"fuel_kg">>,C),Ids=maps:get(<<"edges">>,C),
    case maps:get(<<"objective">>,O) of <<"fuel">>->{TargetRank,F,M,Ids};_->{TargetRank,M,F,Ids} end.
assess(Ids,Landing,F,S,O,Slots) ->
    Edges=maps:get(<<"edges">>,S),{Minutes,Fuel}=totals(Ids,Edges), Airport=node(Landing,S),
    Fresh=maps:get(<<"age_s">>,F)=<maps:get(<<"telemetry_ttl_s">>,maps:get(<<"policy">>,S)),
    Reasons=lists:sort(lists:append([
        reason(not Fresh,<<"telemetry_expired">>),
        reason(lists:any(fun(Id)->lists:member(Id,maps:get(<<"closed_edges">>,O)) end,Ids),<<"corridor_closed">>),
        reason(lists:member(Landing,maps:get(<<"closed_airports">>,O)),<<"landing_airport_closed">>),
        reason(Fuel+maps:get(<<"reserve_kg">>,F)>maps:get(<<"fuel_kg">>,F),<<"fuel_reserve">>),
        reason(Minutes>maps:get(<<"max_minutes">>,F),<<"remaining_time_budget">>),
        reason(maps:get(<<"runway_m">>,Airport)<maps:get(<<"runway_required_m">>,F),<<"runway_requirement">>),
        reason(lists:any(fun(Id)->maps:get({edge,Id},Slots,0)>=maps:get(<<"capacity">>,edge(Id,Edges)) end,Ids),<<"corridor_capacity">>),
        reason(maps:get({airport,Landing},Slots,0)>=maps:get(<<"capacity">>,Airport),<<"arrival_capacity">>)])),
    Nodes=[maps:get(<<"current">>,F)|[maps:get(<<"target">>,edge(Id,Edges))||Id<-Ids]],
    #{<<"edges">>=>Ids,<<"nodes">>=>Nodes,<<"landing">>=>Landing,<<"minutes">>=>Minutes,
      <<"fuel_kg">>=>Fuel,<<"landing_fuel_kg">>=>maps:get(<<"fuel_kg">>,F)-Fuel,
      <<"feasible">>=>Reasons=:=[],<<"reasons">>=>Reasons}.
reason(true,R)->[R];reason(false,_)->[].
reserve(C,Slots) ->
    Keys=[{airport,maps:get(<<"landing">>,C)}|[{edge,Id}||Id<-maps:get(<<"edges">>,C)]],
    lists:foldl(fun(K,A)->maps:update_with(K,fun(V)->V+1 end,1,A) end,Slots,Keys).
summary(Rows) ->
    Count=fun(Status)->length([R||R<-Rows,maps:get(<<"status">>,R)=:=Status]) end,
    Selected=[R||R<-Rows,maps:get(<<"selected">>,R)=/=null],
    Active=[R||R<-Rows,maps:get(<<"status">>,R)=/=<<"arrived">>],
    #{<<"flights">>=>length(Rows),<<"active">>=>length(Active),
      <<"proposals">>=>length(Selected),<<"rerouted">>=>Count(<<"rerouted">>),
      <<"diverted">>=>Count(<<"diverted">>),<<"arrived">>=>Count(<<"arrived">>),
      <<"blocked">>=>length(Active)-length(Selected),
      <<"baseline_feasible">>=>length([R||R<-Active,maps:get(<<"feasible">>,maps:get(<<"baseline">>,R))]),
      <<"passengers_on_proposed_routes">>=>lists:sum([maps:get(<<"passengers">>,R)||R<-Selected])}.

%% Rebuild all semantic outputs from the declared fixture/request. No client
%% pass/fail field, digest or proposed route is trusted. Not source authentication.
verify(Receipt,F,Index) when is_map(Receipt),map_size(Receipt)=:=6 ->
    try
        {ok,Expected}=plan(maps:get(<<"request">>,Receipt),F,Index),
        case maps:get(<<"receipt">>,Expected)=:=Receipt of
            true->{ok,#{<<"verified">>=>true,<<"scope">>=><<"exact deterministic replay against packaged synthetic fixture">>}};
            false->{error,receipt_mismatch}
        end
    catch _:_ -> {error,invalid_receipt} end;
verify(_,_,_) -> {error,invalid_receipt}.
