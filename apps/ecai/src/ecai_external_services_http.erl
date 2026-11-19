%% Node-administrator settings, separate from the PUBLIC flight-demo endpoints.
%% Writes authenticate the exact bearer token. Cookie-only writes, wallet-only
%% identities, cross-site requests, arbitrary vault references and URLs are denied.
-module(ecai_external_services_http).
-export([trails/0,init/2,authorize/1]).
-define(MAX_BODY,16384).
trails()->[trails:trail("/ecai/admin/external-services",?MODULE,#{},
    #{get=>#{tags=>["ECAI External Services"],produces=>["application/json"]},
      post=>#{tags=>["ECAI External Services"],produces=>["application/json"]}})].
init(Req0,State)->
    try
        Method=cowboy_req:method(Req0),
        case Method=:=<<"GET">> orelse Method=:=<<"POST">> of
            false->reply(405,#{error=>method_not_allowed},cowboy_req:set_resp_header(<<"allow">>,<<"GET, POST">>,Req0),State);
            true->case origin_allowed(Req0) of
                false->reply(403,#{error=>cross_origin_rejected},Req0,State);
                true->case authenticate(Req0,Method) of
                    {ok,Actor}->dispatch(Method,Actor,Req0,State);
                    {error,Code,Why}->reply(Code,#{error=>Why},Req0,State)
                end
            end
        end
    catch _:_ ->reply(503,#{error=>external_services_unavailable},Req0,State) end.
authenticate(Req,Method)->
    Auth=case cowboy_req:header(<<"authorization">>,Req,<<>>) of
        <<"Bearer ",Token/binary>> when byte_size(Token)>=10,byte_size(Token)=<8192->
            damage_auth:resolve_oauth(Token,#{});
        <<>> when Method=:=<<"GET">>->damage_auth:authenticate(Req,#{});
        <<>>->{error,explicit_bearer_required};
        _->{error,invalid_bearer}
    end,
    case Auth of
        {ok,Principal}->authorize(Principal);
        _->{error,401,authenticated_bearer_required}
    end.
authorize(Auth)->
    case application:get_env(ecai,external_services_admin_enabled,true) of
        true->case damage_auth:authenticated_account(Auth) of
            {ok,Account} when is_binary(Account),byte_size(Account)>0->
                Allowed=ecai_node_admin:session_is_node_admin(Auth) andalso
                    ecai_node_admin:allowed_by_policy(Account,
                        application:get_env(damage,node_admins,[]),
                        application:get_env(ecai,external_services_admin_accounts,[])),
                case Allowed of true->{ok,Account};false->{error,403,node_admin_required} end;
            _->{error,403,node_admin_required}
        end;
        _->{error,403,external_services_admin_disabled}
    end.
origin_allowed(Req)->
    %% Explicit bearer validation is the CSRF boundary for writes. This is a
    %% separate policy, not the permissive public/demo origin helper.
    Fetch=cowboy_req:header(<<"sec-fetch-site">>,Req,<<>>),
    Origin=cowboy_req:header(<<"origin">>,Req,undefined),
    Config=maps:get(public_origin,ecai_external_services:flight_config()),
    case {Fetch,Origin} of
        {<<"cross-site">>,_}->false;
        {_,undefined}->true; % authenticated CLI / same-origin browser GET
        _->case ecai_flight_origin:origin_key(Origin) of
            error->false;
            {ok,Key}->case Config of
                undefined->Fetch=:=<<"same-origin">> orelse
                    Key=:={string:lowercase(cowboy_req:scheme(Req)),
                           string:lowercase(cowboy_req:host(Req)),cowboy_req:port(Req)};
                _->ecai_flight_origin:origin_key(Config)=:={ok,Key}
            end
        end
    end.
dispatch(<<"GET">>,_Actor,Req,State)->result(ecai_external_services:status(),Req,State);
dispatch(<<"POST">>,Actor,Req0,State)->
    CType=cowboy_req:header(<<"content-type">>,Req0,<<>>),
    case binary:split(CType,<<";">>) of
        [<<"application/json">>|_]->
            case read_body(Req0,[],0,erlang:monotonic_time(millisecond)+4000) of
                {ok,Bytes,Req}->
                    Parsed=try jsx:decode(Bytes,[return_maps]) of
                        M when is_map(M)->{ok,M};_->{error,json_object_required}
                    catch _:_->{error,invalid_json} end,
                    case Parsed of
                        {ok,Body}->result(ecai_external_services:update(Body,Actor),Req,State);
                        {error,Why}->reply(400,#{error=>Why},Req,State)
                    end;
                {error,Code,Req}->reply(Code,#{error=>request_body_rejected},Req,State)
            end;
        _->reply(415,#{error=>application_json_required},Req0,State)
    end.
read_body(Req0,Parts,Size,Deadline)->
    Left=Deadline-erlang:monotonic_time(millisecond),
    case Left=<0 of
        true->{error,408,Req0};
        false->try cowboy_req:read_body(Req0,#{length=>min(4096,?MAX_BODY-Size+1),period=>min(1000,Left),timeout=>Left+100}) of
            {Tag,Bin,Req} when Tag=:=ok;Tag=:=more->
                New=Size+byte_size(Bin),
                case {New>?MAX_BODY,Tag} of
                    {true,_}->{error,413,Req};
                    {false,ok}->{ok,iolist_to_binary(lists:reverse([Bin|Parts])),Req};
                    {false,more}->read_body(Req,[Bin|Parts],New,Deadline)
                end
        catch _:_->{error,408,Req0} end
    end.
result({ok,Settings},Req,State)->reply(200,#{ok=>true,external_services=>Settings},Req,State);
result({error,Why},Req,State)->
    Code=case Why of stale_revision->409;credential_store_unavailable->503;
        external_services_unavailable->503;persistence_failed->503;_->400 end,
    reply(Code,#{ok=>false,error=>Why},Req,State).
reply(Code,Body,Req,State)->
    Headers=#{<<"content-type">>=><<"application/json; charset=utf-8">>,
        <<"cache-control">>=><<"no-store">>,<<"pragma">>=><<"no-cache">>,
        <<"x-content-type-options">>=><<"nosniff">>,<<"referrer-policy">>=><<"no-referrer">>,
        <<"vary">>=><<"Authorization, Cookie">>},
    {ok,cowboy_req:reply(Code,Headers,jsx:encode(Body),Req),State}.
