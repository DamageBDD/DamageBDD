-module(damage_ntfy_admin_http_tests).
-include_lib("eunit/include/eunit.hrl").

with_http(F) ->
    {ok,_} = application:ensure_all_started(cowboy),
    {ok,_} = application:ensure_all_started(inets),
    D = trails:single_host_compile(damage_ntfy_admin_http:trails() ++ damage_ntfy_http:trails()),
    {ok,_} = cowboy:start_clear(damage_ntfy_admin_http_test,
        #{num_acceptors => 1,socket_opts => [{ip,{127,0,0,1}},{port,0}]},
        #{env => #{dispatch => D}}),
    P = ranch:get_port(damage_ntfy_admin_http_test),
    try F(P) after cowboy:stop_listener(damage_ntfy_admin_http_test) end.
request(P,Method,Path,Headers,Body) ->
    URL = "http://127.0.0.1:"++integer_to_list(P)++Path,
    R = case Method of get -> {URL,Headers}; _ -> {URL,Headers,"application/json",Body} end,
    {ok,{{_,Code,_},Hs,Data}} = httpc:request(Method,R,[{timeout,5000}],[{body_format,binary}]),
    {Code,Hs,Data}.

anonymous_admin_denied_test() -> with_http(fun(P) ->
    [?assertMatch({403,_,_},request(P,get,Path,[],<<>>)) || Path <-
        ["/api/admin/ntfy","/dashboard/node/notifications"]],
    ?assertMatch({403,_,_},request(P,post,"/api/admin/ntfy",
        [{"x-damage-settings-action","1"}],<<"{\"action\":\"apply\"}">>))
end).

phone_credential_is_not_admin_test() -> with_http(fun(P) ->
    {ok,_} = application:ensure_all_started(crypto),
    #{token := T} = damage_ntfy_auth:new_token(),
    B = binary_to_list(base64:encode(<<"ntfy:",T/binary>>)),
    ?assertMatch({403,_,_},request(P,get,"/api/admin/ntfy",[{"authorization","Basic "++B}],<<>>)),
    ?assertMatch({403,_,_},request(P,get,"/api/admin/ntfy",
        [{"authorization","Bearer "++binary_to_list(T)}],<<>>))
end).

mobile_setup_is_public_and_non_secret_test() -> with_http(fun(P) ->
    {200,Hs,Body} = request(P,get,"/ntfy/v1/connect",[],<<>>),
    ?assertNotEqual(nomatch,binary:match(Body,<<"mobile-server">>)),
    ?assertEqual("no-store",proplists:get_value("cache-control",Hs)),
    ?assertEqual("no-referrer",proplists:get_value("referrer-policy",Hs)),
    ?assertEqual(nomatch,binary:match(Body,<<"sha256">>)),
    ?assertMatch({405,_,_},request(P,post,"/ntfy/v1/connect",[],<<"{}">>))
end).

csrf_action_and_origin_test() ->
    ?assertMatch({error,_},damage_settings_http:csrf_check(#{headers => #{}})),
    Good = #{headers => #{<<"x-damage-settings-action">> => <<"1">>,
        <<"host">> => <<"example.invalid">>,<<"origin">> => <<"https://example.invalid">>}},
    ?assertEqual(ok,damage_settings_http:csrf_check(Good)),
    Bad = Good#{headers := (maps:get(headers,Good))#{<<"origin">> := <<"https://other.invalid">>}},
    ?assertMatch({error,_},damage_settings_http:csrf_check(Bad)).

response_headers_prevent_embedding_and_caching_test() ->
    H = damage_ntfy_admin_http:headers(),
    ?assertEqual(<<"no-store">>,maps:get(<<"cache-control">>,H)),
    ?assertEqual(<<"no-referrer">>,maps:get(<<"referrer-policy">>,H)),
    CSP = maps:get(<<"content-security-policy">>,H),
    ?assertNotEqual(nomatch,binary:match(CSP,<<"frame-ancestors 'none'">>)),
    ?assertEqual(nomatch,binary:match(CSP,<<"unsafe-inline">>)).
