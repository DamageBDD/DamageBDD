%% Account-bound connection onboarding, not a live-MM or node-wallet API.
%% Uses the native inventory journal; no second credential store or global fallback.
-module(damage_account_exchange_http).
-license("Apache-2.0").
-export([init/2, trails/0]).
-ifdef(TEST).
-export([decode/2, public_result/1, account_from_auth/1, operation/1]).
-endif.

trails() ->
    [trails:trail("/dashboard/account/exchanges", ?MODULE, #{asset => <<"index.html">>}, #{}),
     trails:trail("/dashboard/account/exchanges/:asset", ?MODULE, #{asset => binding}, #{})] ++
    [trails:trail("/api/account/exchanges/coinstore/" ++ atom_to_list(A), ?MODULE,
                  #{action => A}, #{}) || A <- [status, connect, disconnect]].

init(Req, #{asset := Asset} = Opts) ->
    %% Public shell only: no account identifiers, connection data or secrets.
    R = case cowboy_req:method(Req) of
        <<"GET">> -> asset(case Asset of binding -> cowboy_req:binding(asset, Req); _ -> Asset end, Req);
        _ -> json(405, #{ok => false, error => <<"get_required">>}, Req)
    end,
    {ok, R, Opts};
init(Req, #{action := Action} = Opts) ->
    process_flag(sensitive, true),
    R = try account_api(Req, Action)
        catch _:_ -> json(503, #{ok => false, error => <<"account_connection_unavailable">>}, Req) end,
    {ok, R, Opts}.

account_api(Req, Action) ->
    Auth = damage_auth:authenticate(Req, #{action => account_exchange_connection}),
    case account_from_auth(Auth) of
        {ok, Owner} ->
            case {Action, cowboy_req:method(Req)} of
                {status, <<"GET">>} -> call(Owner, Action, #{}, Req);
                {A, <<"POST">>} when A =:= connect; A =:= disconnect ->
                    case mutation_allowed(Req, Owner) of
                        ok -> read_body(Owner, A, Req);
                        {error, Why} -> json(403, #{ok => false, error => Why}, Req)
                    end;
                _ -> json(405, #{ok => false, error => <<"method_not_allowed">>}, Req)
            end;
        error -> json(401, #{ok => false, error => <<"account_sign_in_required">>}, Req)
    end.

account_from_auth({ok, #{authenticated := true, public_key := <<"ak_", _/binary>> = Owner}}) ->
    {ok, Owner};
account_from_auth(_) -> error.

mutation_allowed(Req, Owner) ->
    %% Bind review to the current session without trusting a client-selected owner.
    case {cowboy_req:header(<<"x-damage-account-owner">>, Req),
          cowboy_req:header(<<"sec-fetch-site">>, Req)} of
        {Owner, Site} when Site =/= <<"cross-site">> -> damage_settings_http:csrf_check(Req);
        _ -> {error, <<"account_session_changed_or_origin_denied">>}
    end.

read_body(Owner, Action, Req0) ->
    case binary:split(cowboy_req:header(<<"content-type">>, Req0, <<>>), <<";">>) of
        [<<"application/json">> | _] ->
            case cowboy_req:read_body(Req0, #{length => 4096, period => 5000, timeout => 5000}) of
                {ok, Body, Req} when byte_size(Body) =< 4096 ->
                    Input = try decode(Action, jsx:decode(Body, [return_maps]))
                            catch _:_ -> {error, invalid_connection_request} end,
                    case Input of
                        {ok, Fields} -> call(Owner, Action, Fields, Req);
                        {error, Why} -> json(400, #{ok => false, error => Why}, Req)
                    end;
                {_, _, Req} -> json(413, #{ok => false, error => <<"request_too_large">>}, Req)
            end;
        _ -> json(415, #{ok => false, error => <<"json_required">>}, Req0)
    end.

decode(connect, J) when is_map(J), map_size(J) =:= 3 ->
    case J of
        #{<<"api_key">> := Key, <<"api_secret">> := Secret,
          <<"permissions_acknowledged">> := true} ->
            case valid_secret(Key, 256) andalso valid_secret(Secret, 512) of
                true -> {ok, J};
                false -> {error, invalid_key_or_secret}
            end;
        _ -> {error, invalid_connection_request}
    end;
decode(disconnect, J) when is_map(J), map_size(J) =:= 0 -> {ok, J};
decode(_, _) -> {error, invalid_connection_request}.
valid_secret(B, Max) when is_binary(B), byte_size(B) > 0, byte_size(B) =< Max ->
    re:run(B, <<"[\\x00-\\x20\\x7f]">>, [{capture, none}]) =:= nomatch;
valid_secret(_, _) -> false.

operation(status) -> <<"exchange_connection_status">>;
operation(connect) -> <<"exchange_connect">>;
operation(disconnect) -> <<"exchange_disconnect">>.

call(Owner, Action, Input, Req) ->
    case damage_inventory_bridge:request(Owner, operation(Action), Input) of
        {ok, #{<<"ok">> := true, <<"result">> := Result}} ->
            case public_result(Result) of
                {ok, Public} -> json(200, #{ok => true, data => Public}, Req);
                error -> json(503, #{ok => false, error => <<"invalid_connection_response">>}, Req)
            end;
        {ok, #{<<"ok">> := false, <<"error">> := Code}} ->
            json(409, #{ok => false, error => safe_code(Code)}, Req);
        {error, Why} -> json(503, #{ok => false, error => safe_code(Why)}, Req);
        _ -> json(503, #{ok => false, error => <<"account_connection_unavailable">>}, Req)
    end.

%% Defense in depth: never forward the whole bridge/state result to the browser.
public_result(#{owner := Owner, connected := Connected} = M)
        when is_binary(Owner), is_boolean(Connected) ->
    {ok, maps:with([scope, owner, connected, exchange_uid, paused, policy_mode,
                   revision, unresolved_actions, permissions_verified,
                   node_treasury_access, node_credentials_changed], M)};
public_result(_) -> error.
safe_code(A) when is_atom(A) -> atom_to_binary(A, utf8);
safe_code(B) when is_binary(B), byte_size(B) =< 100 ->
    case re:run(B, <<"^[a-z0-9_]+$">>, [{capture, none}]) of
        match -> B;
        _ -> <<"account_connection_failed">>
    end;
safe_code(_) -> <<"account_connection_failed">>.

asset(Name, Req) ->
    case lists:keyfind(Name, 1, [{<<"index.html">>, <<"text/html; charset=utf-8">>},
                                {<<"app.js">>, <<"text/javascript; charset=utf-8">>},
                                {<<"styles.css">>, <<"text/css; charset=utf-8">>}]) of
        {_, Type} ->
            File = filename:join([code:priv_dir(damage), "ui", "account-exchange", binary_to_list(Name)]),
            case file:read_file(File) of
                {ok, Body} -> cowboy_req:reply(200, headers(Type), Body, Req);
                _ -> json(503, #{ok => false, error => <<"connection_ui_unavailable">>}, Req)
            end;
        false -> json(404, #{ok => false, error => <<"not_found">>}, Req)
    end.
json(Code, Data, Req) ->
    cowboy_req:reply(Code, headers(<<"application/json; charset=utf-8">>), jsx:encode(Data), Req).
headers(Type) ->
    #{<<"content-type">> => Type, <<"cache-control">> => <<"no-store">>,
      <<"x-content-type-options">> => <<"nosniff">>, <<"referrer-policy">> => <<"no-referrer">>,
      <<"content-security-policy">> =>
        <<"default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; "
          "connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'self'; form-action 'self'">>}.
