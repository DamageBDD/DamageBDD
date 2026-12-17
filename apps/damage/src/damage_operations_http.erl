%% Plain Cowboy handler. Never fall through to the L402 challenge adapter.
-module(damage_operations_http).
-export([init/2]).

-define(HEADERS, #{<<"content-type">> => <<"application/json">>,
                   <<"cache-control">> => <<"private, no-store">>,
                   <<"x-content-type-options">> => <<"nosniff">>}).

init(Req, Opts) ->
    {Code, Headers, Body} = case cowboy_req:method(Req) of
        <<"GET">> -> read(Req);
        _ -> {405, #{<<"allow">> => <<"GET">>}, <<"{\"error\":\"method_not_allowed\"}">>}
    end,
    {ok, cowboy_req:reply(Code, maps:merge(?HEADERS, Headers), Body, Req), Opts}.

read(Req) ->
    case authorized(Req) of
        true ->
            try {200, #{}, jsx:encode(damage_operations:snapshot())}
            catch _:_ -> {503, #{}, <<"{\"error\":\"snapshot_unavailable\"}">>} end;
        false -> {403, #{}, <<"{\"error\":\"node_admin_required\"}">>}
    end.

authorized(Req) ->
    %% Only a normal session cookie or bearer token. Block L402 before
    %% authentication so even a valid payment proof cannot be redeemed here.
    try
        <<>> = cowboy_req:qs(Req),
        {access_token, _} = damage_access_token:get_access_token(Req),
        damage_settings_http:node_admin(Req) =:= true
    catch _:_ -> false end.
