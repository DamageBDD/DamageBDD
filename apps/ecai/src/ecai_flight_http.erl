%% Public synthetic routing API and a read-only, shared provider observation cache.
-module(ecai_flight_http).
-export([trails/0,init/2]).
-define(MAX_BODY,131072).
trails()->[trail("/ecai/flights/demo",demo,get),
           trail("/ecai/flights/plan",plan,post),
           trail("/ecai/flights/verify",verify,post),
           trail("/ecai/flights/traffic",traffic,get)].
trail(Path,Action,Method)->trails:trail(Path,?MODULE,#{action=>Action,method=>Method},
    #{Method=>#{tags=>["ECAI Flight Routing Demo"],produces=>["application/json"]}}).
init(Req0,#{action:=Action,method:=Expected}=State)->
    Method=string:uppercase(atom_to_binary(Expected,utf8)),
    case {application:get_env(ecai,flight_demo_enabled,true),cowboy_req:method(Req0)} of
        {false,_}->reply(503,#{error=>flight_demo_disabled},Req0,State);
        {_,Method}->
            case same_origin(Req0) of
                false->reply(403,#{error=>cross_origin_rejected},Req0,State);
                true->dispatch(Action,Req0,State)
            end;
        _->reply(405,#{error=>method_not_allowed},
            cowboy_req:set_resp_header(<<"allow">>,Method,Req0),State)
    end.
dispatch(traffic,Req,State)->result(ecai_flight_traffic:snapshot(),Req,State);
dispatch(demo,Req,State)->result(ecai_flight_service:demo(),Req,State);
dispatch(Action,Req0,State)->
    CType=cowboy_req:header(<<"content-type">>,Req0,<<>>),
    case binary:split(CType,<<";">>) of
        [<<"application/json">>|_]->
            case read_body(Req0,[],0,erlang:monotonic_time(millisecond)) of
                {ok,Body,Req}->
                    try json:decode(Body) of
                        Map when is_map(Map)->
                            {IP,_Port}=cowboy_req:peer(Req),
                            Reply=case Action of
                                plan->ecai_flight_service:plan(IP,Map);
                                verify->ecai_flight_service:verify(IP,Map)
                            end,
                            result(Reply,Req,State);
                        _->reply(400,#{error=>json_object_required},Req,State)
                    catch _:_ ->reply(400,#{error=>invalid_json},Req,State) end;
                {error,Code,Req}->reply(Code,#{error=>request_body_rejected},Req,State)
            end;
        _->reply(415,#{error=>application_json_required},Req0,State)
    end.
read_body(Req0,Acc,Size,Start)->
    Left=4000-(erlang:monotonic_time(millisecond)-Start),
    case Left=<0 of
        true->{error,408,Req0};
        false->
            try cowboy_req:read_body(Req0,#{length=>min(16384,?MAX_BODY-Size+1),
                    period=>min(1000,Left),timeout=>Left+100}) of
                {Tag,Part,Req} when Tag=:=ok;Tag=:=more ->
                    New=Size+byte_size(Part),
                    case {New>?MAX_BODY,Tag} of
                        {true,_}->{error,413,Req};
                        {false,ok}->{ok,iolist_to_binary(lists:reverse([Part|Acc])),Req};
                        {false,more}->read_body(Req,[Part|Acc],New,Start)
                    end
            catch _:_->{error,408,Req0} end
    end.
same_origin(Req)->
    Configured = maps:get(public_origin, ecai_external_services:flight_config()),
    ecai_flight_origin:allowed(
        cowboy_req:header(<<"sec-fetch-site">>,Req,<<>>),
        cowboy_req:header(<<"origin">>,Req,undefined),
        cowboy_req:scheme(Req),cowboy_req:host(Req),cowboy_req:port(Req),Configured).
result({ok,Data},Req,State)->reply(200,Data,Req,State);
result({error,Why},Req,State)->
    Code=case Why of rate_limited->429;flight_service_unavailable->503;
        flight_evaluation_failed->503;_->400 end,
    reply(Code,#{error=>Why},Req,State).
reply(Code,Body,Req,State)->
    H=#{<<"content-type">>=><<"application/json; charset=utf-8">>,
        <<"cache-control">>=><<"no-store">>,<<"x-content-type-options">>=><<"nosniff">>,
        <<"referrer-policy">>=><<"no-referrer">>},
    Headers=case Code of 429->H#{<<"retry-after">>=><<"60">>};_->H end,
    {ok,cowboy_req:reply(Code,Headers,json:encode(Body),Req),State}.
