%% Node-local inventory is private. Never offer a paid bypass for these routes.
-module(damage_pkg_http).
-export([trails/0, init/2]).

-define(BASE, "/api/node_admin/packages").
-define(MAX_BODY, 2048).
-define(HEADERS, #{<<"content-type">> => <<"application/json; charset=utf-8">>,
                   <<"cache-control">> => <<"private, no-store">>,
                   <<"x-content-type-options">> => <<"nosniff">>}).

trails() ->
    [route("", overview, get, "Read the Arch package inventory"),
     route("/detail", detail, get, "Inspect a package and its direct dependency graph"),
     route("/search", search, get, "Search the local repository cache"),
     route("/plan", plan, post, "Preview a change for local desktop review"),
     route("/sync", sync, post, "Rescan the installed and cached pacman databases"),
     route("/verify", verify, post, "Check the database or one installed package")].

route(Suffix, Action, Method, Description) ->
    Meta = #{tags => ["Node Admin", "Packages"], description => Description,
             produces => ["application/json"]},
    trails:trail(?BASE ++ Suffix, ?MODULE, #{action => Action}, #{Method => Meta}).

init(Req, #{action := Action} = Opts) ->
    Response = try
        case damage_auth:authenticate(Req, Opts) of
            {ok, #{authenticated := true, node_admin := true, public_key := Key} = Auth}
                    when is_binary(Key), Key =/= <<>> ->
                case maps:get(auth_mode, Auth, legacy) =/= wallet andalso
                     maps:get(auth_type, Auth, undefined) =/= l402 andalso steps_utils:is_admin(Key) of
                    true -> dispatch(cowboy_req:method(Req), Action, Req);
                    false -> forbidden(Req)
                end;
            _ -> forbidden(Req)
        end
    catch
        _:_ -> reply(503, #{error => package_service_unavailable}, Req)
    end,
    {ok, Response, Opts}.

forbidden(Req) -> reply(403, #{error => node_admin_required}, Req).

dispatch(<<"GET">>, overview, Req) -> respond(damage_pkg_view:overview(), Req);
dispatch(<<"GET">>, detail, Req) ->
    case query(Req) of
        {ok, Id, Name} -> respond(damage_pkg_view:detail(Id, Name), Req);
        error -> reply(400, #{error => invalid_request}, Req)
    end;
dispatch(<<"GET">>, search, Req) ->
    case search_params(Req) of
        {ok, Id, Text} -> respond(damage_pkg_view:search(Id, Text), Req);
        error -> reply(400, #{error => invalid_request}, Req)
    end;
dispatch(<<"POST">>, Action, Req) when Action =:= sync; Action =:= verify; Action =:= plan ->
    case {cowboy_req:header(<<"x-damage-packages">>, Req),
          cowboy_req:header(<<"sec-fetch-site">>, Req, <<"same-origin">>)} of
        {<<"1">>, <<"same-origin">>} -> read_json(Action, Req);
        _ -> reply(403, #{error => same_origin_required}, Req)
    end;
dispatch(_, Action, Req) ->
    Allow = case Action of overview -> <<"GET">>; detail -> <<"GET">>; search -> <<"GET">>; _ -> <<"POST">> end,
    reply(405, #{error => method_not_allowed}, cowboy_req:set_resp_header(<<"allow">>, Allow, Req)).

search_params(Req) ->
    try lists:sort(cowboy_req:parse_qs(Req)) of
        [{<<"q">>, Text}, {<<"snapshot">>, Id}]
                when is_binary(Text), byte_size(Text) =< 80, is_binary(Id), byte_size(Id) =:= 64 ->
            {ok, Id, Text};
        _ -> error
    catch _:_ -> error end.

query(Req) ->
    try lists:sort(cowboy_req:parse_qs(Req)) of
        [{<<"name">>, Name}, {<<"snapshot">>, Id}]
                when is_binary(Name), byte_size(Name) > 0, byte_size(Name) =< 255,
                     is_binary(Id), byte_size(Id) =:= 64 -> {ok, Id, Name};
        _ -> error
    catch _:_ -> error end.

read_json(Action, Req) ->
    case binary:split(cowboy_req:header(<<"content-type">>, Req, <<>>), <<";">>) of
        [<<"application/json">> | _] ->
            case cowboy_req:read_body(Req, #{length => ?MAX_BODY, period => 5000, timeout => 6000}) of
                {ok, B, R} when byte_size(B) =< ?MAX_BODY ->
                    Data = try jsx:decode(B, [return_maps]) catch _:_ -> invalid end,
                    respond(post(Action, Data), R);
                {_, _, R} -> reply(413, #{error => request_too_large}, R)
            end;
        _ -> reply(415, #{error => json_required}, Req)
    end.

post(plan, #{<<"snapshot">> := Id, <<"action">> := Op, <<"name">> := N} = M)
        when map_size(M) =:= 3, is_binary(Id), byte_size(Id) =:= 64,
             is_binary(N), byte_size(N) =< 255, is_binary(Op) ->
    case [A || A <- [install, remove, reinstall, upgrade, hold, unhold], atom_to_binary(A) =:= Op] of
        [Action] -> damage_pkg_view:plan(Id, Action, N);
        _ -> {error, invalid_request}
    end;
post(sync, M) when is_map(M), map_size(M) =:= 0 -> damage_pkg_view:sync();
post(verify, #{<<"snapshot">> := Id, <<"check">> := <<"database">>} = M)
        when map_size(M) =:= 2, is_binary(Id), byte_size(Id) =:= 64 ->
    damage_pkg_view:verify(Id, database);
post(verify, #{<<"snapshot">> := Id, <<"check">> := <<"files">>, <<"name">> := N} = M)
        when map_size(M) =:= 3, is_binary(Id), byte_size(Id) =:= 64,
             is_binary(N), byte_size(N) > 0, byte_size(N) =< 255 ->
    damage_pkg_view:verify(Id, {files, N});
post(_, _) -> {error, invalid_request}.

respond({ok, View}, Req) -> reply(200, View, Req);
respond({error, Reason}, Req) ->
    Status = case Reason of
        invalid_request -> 400;
        not_installed -> 404;
        not_available -> 404;
        R when R =:= held_package; R =:= not_held; R =:= version_changed;
               R =:= already_installed; R =:= no_changes; R =:= holds_not_enabled -> 409;
        not_synced -> 409;
        inventory_changed -> 409;
        snapshot_changed -> 409;
        database_locked -> 409;
        _ -> 503
    end,
    Code = case is_atom(Reason) of true -> Reason; false -> package_service_unavailable end,
    reply(Status, #{error => Code}, Req).

reply(Status, Body, Req) -> cowboy_req:reply(Status, ?HEADERS, jsx:encode(Body), Req).
