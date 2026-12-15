%% Configuration is available while publishing is disabled. No L402 auth path.
-module(damage_ntfy_admin_http).
-license("Apache-2.0").
-export([trails/0,init/2,headers/0]).
trails() ->
    [trails:trail(P,?MODULE,#{action => A},#{}) || {P,A} <- [
        {"/dashboard/node/notifications",page},
        {"/api/admin/ntfy",api},
        %% v1 is already reserved by the topic validator. No topic is shadowed.
        {"/ntfy/v1/connect",connect}]].
init(Req0,#{action := A}=State) ->
    Req = try
        case A =:= connect orelse damage_settings_http:node_admin(Req0) of
            true -> dispatch(A,cowboy_req:method(Req0),Req0);
            false -> reply(403,#{error => <<"node_admin_required">>},Req0)
        end
    catch _:_ -> reply(503,#{error => <<"notification_admin_unavailable">>},Req0) end,
    {ok,Req,State}.
headers() ->
    #{<<"cache-control">> => <<"no-store">>,
      <<"x-content-type-options">> => <<"nosniff">>,
      <<"referrer-policy">> => <<"no-referrer">>,
      <<"content-security-policy">> =>
          <<"default-src 'none'; script-src 'self'; style-src 'self'; "
            "connect-src 'self'; img-src 'self' data:; base-uri 'none'; "
            "form-action 'self'; frame-ancestors 'none'">>}.
dispatch(page,<<"GET">>,Req) -> page("index.html",Req);
dispatch(connect,<<"GET">>,Req) -> page("connect.html",Req);
dispatch(api,<<"GET">>,Req) -> result(damage_ntfy_admin:view(),Req);
dispatch(api,<<"POST">>,Req) ->
    case damage_settings_http:csrf_check(Req) of
        ok ->
            case cowboy_req:header(<<"sec-fetch-site">>,Req,<<"same-origin">>) of
                <<"cross-site">> -> reply(403,#{error => <<"cross_origin_request">>},Req);
                <<"same-site">> -> reply(403,#{error => <<"cross_origin_request">>},Req);
                _ -> read_action(Req)
            end;
        {error,Why} -> reply(403,#{error => Why},Req)
    end;
dispatch(_,_,Req) ->
    reply(405,#{error => <<"method_not_allowed">>},
          cowboy_req:set_resp_header(<<"allow">>,<<"GET, POST">>,Req)).
read_action(Req0) ->
    case cowboy_req:header(<<"content-type">>,Req0,<<>>) of
        <<"application/json",_/binary>> ->
            case cowboy_req:read_body(Req0,#{length => 65536,period => 5000,timeout => 5000}) of
                {more,_,Req} -> reply(413,#{error => <<"request_too_large">>},Req);
                {ok,Body,Req} when byte_size(Body)=<65536 ->
                    Json = try jsx:decode(Body,[return_maps]) catch _:_ -> invalid end,
                    case Json of
                        J when is_map(J),map_size(J)=<12 ->
                            V = maps:get(<<"version">>,J,undefined),
                            result(damage_ntfy_admin:action(maps:remove(<<"version">>,J),V),Req);
                        _ -> reply(400,#{error => <<"invalid_json_object">>},Req)
                    end;
                {ok,_,Req} -> reply(413,#{error => <<"request_too_large">>},Req)
            end;
        _ -> reply(415,#{error => <<"json_required">>},Req0)
    end.
page(Name,Req) ->
    Path = filename:join([code:priv_dir(damage),"static","ntfy",Name]),
    case file:read_file(Path) of
        {ok,Body} -> cowboy_req:reply(200,(headers())#{
            <<"content-type">> => <<"text/html; charset=utf-8">>},Body,Req);
        _ -> reply(503,#{error => <<"notification_template_missing">>},Req)
    end.
result({ok,Body},Req) -> reply(200,Body,Req);
result({error,{conflict,_}},Req) -> reply(409,#{error => <<"config_changed_reload_before_saving">>},Req);
result({error,missing_or_invalid_version},Req) -> reply(400,#{error => <<"version_required">>},Req);
result({error,unknown_notification_topic},Req) -> reply(422,#{error => <<"unknown_notification_topic">>},Req);
result({error,invalid_ntfy_change},Req) -> reply(422,#{error => <<"invalid_notification_configuration_or_device">>},Req);
result({error,Why},Req) when is_atom(Why) -> reply(503,#{error => atom_to_binary(Why,utf8)},Req);
result(_,Req) -> reply(503,#{error => <<"notification_configuration_failed">>},Req).
reply(Code,Body,Req) -> cowboy_req:reply(Code,(headers())#{
    <<"content-type">> => <<"application/json; charset=utf-8">>},jsx:encode(Body),Req).
