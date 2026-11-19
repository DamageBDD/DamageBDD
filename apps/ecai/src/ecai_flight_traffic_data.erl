%% Strict, bounded OpenSky observation normalization. Nothing here infers routes.
-module(ecai_flight_traffic_data).
-export([normalize/2, public/4, retry_after/2]).
-define(MAX_ROWS,60000).
-define(MAX_DISPLAY,12000).
-define(FRESH,120).

normalize(#{<<"time">> := Time, <<"states">> := States0}, Now)
        when is_integer(Time), is_integer(Now), Time > 946684800, Time =< Now + 30 ->
    States = case States0 of null -> []; _ -> States0 end,
    case is_list(States) andalso length(States) =< ?MAX_ROWS of
        false -> {error,invalid_provider_schema};
        true ->
            %% Unique ICAO24 addresses, newest last_contact wins. Malformed rows
            %% are ignored, not converted into coordinates at (0, 0).
            Unique = lists:foldl(fun(Row, Acc) ->
                case parse(Row,Time) of
                    error -> Acc;
                    {ok,A} ->
                        Id = maps:get(<<"icao24">>,A), Old = maps:get(Id,Acc,undefined),
                        case Old =:= undefined orelse
                            maps:get(<<"last_contact">>,A) > maps:get(<<"last_contact">>,Old) of
                            true -> maps:put(Id,A,Acc); false -> Acc
                        end
                end
            end, #{}, States),
            All = maps:values(Unique),
            Recent = [A || A <- All, Time-maps:get(<<"last_contact">>,A) =< ?FRESH],
            Air = [A || A <- Recent, maps:get(<<"on_ground">>,A) =:= false],
            Positioned = [A || A <- Air, positioned(A,Time)],
            Sorted = lists:sort(fun(A,B) ->
                {-maps:get(<<"time_position">>,A),maps:get(<<"icao24">>,A)} <
                {-maps:get(<<"time_position">>,B),maps:get(<<"icao24">>,B)} end,Positioned),
            Fields = [<<"icao24">>,<<"callsign">>,<<"latitude">>,<<"longitude">>,
                <<"time_position">>,<<"last_contact">>,<<"altitude_m">>,<<"velocity_mps">>,<<"heading_deg">>],
            Aircraft = [maps:with(Fields,A) || A <- lists:sublist(Sorted,?MAX_DISPLAY)],
            {ok,#{<<"time">>=>Time,<<"received_at">>=>Now,
                <<"counts">>=>#{<<"valid_unique_states">>=>length(All),
                    <<"recent_observations">>=>length(Recent),
                    <<"airborne_observed">>=>length(Air),
                    <<"positioned_airborne">>=>length(Positioned),
                    <<"ground_observed">>=>length([A || A<-Recent,maps:get(<<"on_ground">>,A)=:=true]),
                    <<"stale_contacts_excluded">>=>length(All)-length(Recent)},
                <<"aircraft">>=>Aircraft,<<"truncated">>=>length(Positioned)>?MAX_DISPLAY,
                <<"display_limit">>=>?MAX_DISPLAY,<<"freshness_filter_s">>=>?FRESH}}
    end;
normalize(_,_) -> {error,invalid_provider_schema}.

parse([Id0,Callsign,_Country,PosTime,Last,Lon,Lat,Alt,Ground,Speed,Heading|_],Time)
        when is_binary(Id0), byte_size(Id0)=:=6, is_integer(Last),
             Last>946684800,Last=<Time+5,(Ground=:=true orelse Ground=:=false) ->
    Id=string:lowercase(Id0),
    case lists:all(fun(C)->(C>=$0 andalso C=<$9) orelse (C>=$a andalso C=<$f) end,binary_to_list(Id)) of
        false->error;
        true->{ok,#{<<"icao24">>=>Id,<<"callsign">>=>clean_callsign(Callsign),
            <<"time_position">>=>timestamp(PosTime,Time),<<"last_contact">>=>Last,
            <<"longitude">>=>bounded(Lon,-180,180),<<"latitude">>=>bounded(Lat,-90,90),
            <<"altitude_m">>=>bounded(Alt,-1000,30000),<<"on_ground">>=>Ground,
            <<"velocity_mps">>=>bounded(Speed,0,1500),<<"heading_deg">>=>bounded(Heading,0,360)}}
    end;
parse(_,_) -> error.
clean_callsign(B) when is_binary(B),byte_size(B)=<64 ->
    list_to_binary(lists:sublist([C || C<-binary_to_list(string:trim(B)),
        (C>=$A andalso C=<$Z) orelse (C>=$a andalso C=<$z) orelse
        (C>=$0 andalso C=<$9) orelse C=:=$- orelse C=:=$ ],16));
clean_callsign(_)-><<>>.
bounded(N,Low,High) when is_number(N),N>=Low,N=<High -> N;
bounded(_,_,_)->null.
timestamp(T,Now) when is_integer(T),T>946684800,T=<Now+5 -> T;
timestamp(_,_) -> null.
positioned(#{<<"latitude">>:=Lat,<<"longitude">>:=Lon,<<"time_position">>:=T},Time) ->
    is_number(Lat) andalso is_number(Lon) andalso is_integer(T) andalso Time-T=< ?FRESH.

public(Snapshot,Error,Next,Now) ->
    Has = is_map(Snapshot),
    Age = case Has of true->max(0,Now-maps:get(<<"time">>,Snapshot));false->null end,
    Status = case {Has,Age,Error} of
        {false,_,starting}->starting;
        {false,_,disabled}->disabled;
        {false,_,license_required}->license_required;
        {false,_,_}->unavailable;
        {true,A,_} when A>1800->stale;
        {true,_,E} when E=/=undefined->degraded;
        {true,A,_} when A>120->cached;
        _->live
    end,
    Base=#{<<"schema">>=><<"ecai-flight-traffic/v1">>,
        <<"status">>=>atom_to_binary(Status,utf8),<<"provider">>=><<"OpenSky Network">>,
        <<"scope">>=><<"global provider coverage; not a worldwide total">>,
        <<"source_url">>=><<"https://opensky-network.org">>,
        <<"server_time">>=>Now,<<"snapshot_age_s">>=>Age,<<"next_poll_at">>=>Next,
        <<"snapshot">>=>case Has of true->Snapshot;false->null end,
        <<"dispatch_enabled">>=>false,<<"routing_linked">>=>false},
    case lists:member(Error,[undefined,disabled,license_required,starting]) of
        true->Base;false->Base#{<<"error_code">>=>atom_to_binary(Error,utf8)} end.

retry_after(Headers,Default) ->
    %% Honour the provider's custom quota header as well as standard Retry-After.
    Values=[V || {K,V}<-Headers,lists:member(string:lowercase(K),
        ["x-rate-limit-retry-after-seconds","retry-after"])],
    lists:foldl(fun(V,Acc)->
        try N=list_to_integer(string:trim(V)),min(172800,max(Acc,N))
        catch _:_ -> Acc end
    end,Default,Values).
