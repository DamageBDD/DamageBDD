%% Bearer-only endpoints. The authenticated account, never JSON input, owns state.
-module(damage_inventory_http).
-license("Apache-2.0").
-export([init/2, trails/0]).

trails() ->
    [trails:trail(Path, ?MODULE, #{asset => Asset}, #{}) || {Path, Asset} <- [
        {"/inventory/", "index.html"}, {"/inventory/app.js", "app.js"},
        {"/inventory/style.css", "style.css"}
    ]] ++
    [trails:trail("/api/inventory/" ++ Op, ?MODULE,
                  #{operation => list_to_binary(Op)}, #{}) || Op <- [
        "status", "credentials", "policy", "refresh", "suggest", "propose",
        "funding", "execute", "reconcile", "cancel", "settlement", "pause"
    ]].

init(Req0, #{asset := Asset} = State) ->
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            Path = filename:join([code:priv_dir(damage), "inventory", "ui", Asset]),
            case file:read_file(Path) of
                {ok, Data} -> cowboy_req:reply(200,
                    (headers())#{<<"content-type">> => asset_type(Asset),
                      <<"content-security-policy">> =>
                        <<"default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'">>},
                    Data, Req0);
                _ -> json_reply(404, #{error => <<"not_found">>}, Req0)
            end;
        _ -> json_reply(405, #{error => <<"method_not_allowed">>}, Req0)
    end,
    {ok, Req, State};
init(Req0, #{operation := Op} = State) ->
    Req = try api(Req0, Op) catch
        _:_ -> json_reply(503, #{error => <<"inventory_unavailable">>}, Req0)
    end,
    {ok, Req, State}.

api(Req, Op) ->
    case authenticate(Req) of
        {ok, Owner} ->
            Method = cowboy_req:method(Req),
            case {Op, Method, origin_allowed(Req)} of
                {<<"status">>, <<"GET">>, true} -> call(Owner, Op, #{}, Req);
                {_, <<"POST">>, true} -> read_and_call(Owner, Op, Req);
                {_, _, false} -> json_reply(403, #{error => <<"origin_not_allowed">>}, Req);
                _ -> json_reply(405, #{error => <<"method_not_allowed">>}, Req)
            end;
        _ -> json_reply(401, #{error => <<"bearer_authentication_required">>}, Req)
    end.

authenticate(Req) ->
    %% Deliberately do not use the generic Nostr/cookie/query-token fallback.
    case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer ", Token/binary>> when byte_size(Token) > 0, byte_size(Token) < 8192 ->
            case catch damage_accounts:validate_access_token(Token) of
                {<<"ak_", _/binary>> = Owner, _Username} -> {ok, Owner};
                _ -> {error, unauthorized}
            end;
        _ -> {error, unauthorized}
    end.

origin_allowed(Req) ->
    case cowboy_req:header(<<"origin">>, Req) of
        undefined -> true; %% Non-browser clients still require the bearer token.
        Origin ->
            case application:get_env(damage, inventory_origin) of
                {ok, Origin} -> true;
                {ok, List} when is_list(List) -> list_to_binary(List) =:= Origin;
                _ -> false
            end
    end.

read_and_call(Owner, Op, Req) ->
    Type = cowboy_req:header(<<"content-type">>, Req, <<>>),
    case binary:split(Type, <<";">>) of
        [<<"application/json">> | _] ->
            case cowboy_req:read_body(Req, #{length => 65536, period => 3000}) of
                {ok, Body, Req1} when byte_size(Body) =< 65536 ->
                    case catch jsx:decode(Body, [return_maps]) of
                        Input when is_map(Input) -> call(Owner, Op, Input, Req1);
                        _ -> json_reply(400, #{error => <<"invalid_json_object">>}, Req1)
                    end;
                {more, _, Req1} -> json_reply(413, #{error => <<"request_too_large">>}, Req1);
                {ok, _, Req1} -> json_reply(413, #{error => <<"request_too_large">>}, Req1)
            end;
        _ -> json_reply(415, #{error => <<"json_required">>}, Req)
    end.

call(Owner, Op, Input, Req) ->
    case damage_inventory_bridge:request(Owner, Op, Input) of
        {ok, #{<<"ok">> := true} = Reply} -> json_reply(200, Reply, Req);
        {ok, Reply} -> json_reply(409, Reply, Req);
        {error, Reason} -> json_reply(503,
            #{ok => false, error => atom_to_binary(Reason, utf8)}, Req)
    end.

json_reply(Code, Body, Req) ->
    cowboy_req:reply(Code, (headers())#{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).
headers() -> #{<<"cache-control">> => <<"no-store">>,
               <<"x-content-type-options">> => <<"nosniff">>,
               <<"referrer-policy">> => <<"no-referrer">>}.
asset_type("index.html") -> <<"text/html; charset=utf-8">>;
asset_type("app.js") -> <<"text/javascript; charset=utf-8">>;
asset_type("style.css") -> <<"text/css; charset=utf-8">>.
