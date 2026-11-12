%% Cowboy/Trails integration. Uses the existing authenticated DamageBDD principal.
%% No anonymous admin proxy, request-selected backend, URL token, or atom labels.
-module(damage_jabber_http).
-export([trails/0, init/2, info/3, terminate/3, guard_origin/4, error_status/1]).

trails() ->
    Routes = [
        {"/api/jabber/registrations", <<"POST">>, registrations},
        {"/api/jabber/transactions", <<"POST">>, transactions},
        {"/api/jabber/account", <<"GET">>, account},
        {"/api/jabber/account/intents", <<"POST">>, intents},
        {"/api/jabber/account/sync", <<"POST">>, sync},
        {"/api/jabber/operations/:operation_id", <<"GET">>, operation},
        {"/api/jabber/sessions", <<"POST">>, sessions},
        {"/api/jabber/sessions/:session_id", <<"DELETE">>, revoke_session},
        {"/api/chat/capabilities", <<"GET">>, chat_capabilities},
        {"/api/chat/conversations", <<"POST">>, conversations},
        {"/api/chat/conversations/:conversation_id", <<"GET">>, conversation},
        {"/api/chat/conversations/:conversation_id/messages", <<"POST">>, message},
        {"/api/chat/requests/:request_id", <<"GET">>, request},
        {"/api/chat/requests/:request_id/events", <<"GET">>, events}
    ],
    [trails:trail(P, ?MODULE, #{action => A, method => M},
                  #{tags => ["Jabber and ECAI"]}) || {P, M, A} <- Routes] ++
    [trails:trail("/chat", cowboy_static, {priv_file, damage, "jabber/index.html"}, #{}),
     trails:trail("/jabber-assets/[...]", cowboy_static,
                  {priv_dir, damage, "jabber", [{mimetypes, cow_mimetypes, all}]}, #{})].

init(Req0, #{method := Expected} = Opts) ->
    try
        case cowboy_req:method(Req0) =:= Expected of
            true -> ok; false -> damage_jabber:fail(method_not_allowed)
        end,
        {O, Req1} = authenticate(Req0),
        ok = damage_jabber:need(damage_jabber:ensure_started()),
        ok = damage_jabber:need(damage_jabber_store:rate(O)),
        {Json, Req} = body(Req1, Expected),
        case maps:get(action, Opts) of
            events -> stream(O, cowboy_req:binding(request_id, Req), Req);
            Action ->
                {Status, Response} = dispatch(Action, O, Json, Req),
                reply(Status, Response, Req, O)
        end
    catch
        throw:{bridge_error, Code} -> reply(error_status(Code), error_body(Code), Req0);
        _:_ -> reply(503, error_body(service_unavailable), Req0)
    end.

authenticate(Req) ->
    case lists:keymember(<<"access_token">>, 1, cowboy_req:parse_qs(Req)) of
        true -> damage_jabber:fail(query_token_forbidden);
        false -> ok
    end,
    Type = case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer ", Token/binary>> when byte_size(Token) > 0 -> bearer;
        undefined -> cookie;
        _ -> damage_jabber:fail(unauthorized)
    end,
    Origin = cowboy_req:header(<<"origin">>, Req),
    Headers = #{origin => Origin, csrf => cowboy_req:header(<<"x-damage-csrf">>, Req),
                fetch_site => cowboy_req:header(<<"sec-fetch-site">>, Req)},
    case damage_http:is_authorized(Req, #{action => jabber_bridge}) of
        {true, Req1, #{public_key := Owner}} ->
            ok = damage_jabber:need(guard_origin(Type, cowboy_req:method(Req1), Headers,
                                               damage_jabber:get(public_origin, undefined))),
            O = damage_jabber:owner(damage_jabber:bin(Owner)),
            case cowboy_req:header(<<"x-damage-account">>, Req) of
                undefined -> ok;
                O -> ok;
                _ -> damage_jabber:fail(auth_changed)
            end,
            {O, Req1};
        _ -> damage_jabber:fail(unauthorized)
    end.

guard_origin(Type, Method, H, Expected) ->
    Origin = maps:get(origin, H, undefined),
    Same = is_binary(Expected) andalso Origin =:= Expected,
    SafeRead = Method =:= <<"GET">>,
    case {Type, SafeRead, Origin, Same, maps:get(fetch_site, H, undefined)} of
        {_, _, _, _, <<"cross-site">>} -> {error, csrf_rejected};
        {bearer, _, undefined, _, _} -> ok;
        {bearer, _, _, true, _} -> ok;
        {cookie, true, undefined, _, _} -> ok;
        {cookie, true, _, true, _} -> ok;
        {cookie, false, _, true, _} ->
            case maps:get(csrf, H, undefined) of <<"1">> -> ok; _ -> {error, csrf_rejected} end;
        _ -> {error, csrf_rejected}
    end.

body(Req, <<"POST">>) ->
    CT = cowboy_req:header(<<"content-type">>, Req, <<>>),
    case hd(binary:split(CT, <<";">>)) of
        <<"application/json">> -> ok;
        _ -> damage_jabber:fail(unsupported_media_type)
    end,
    {Raw, Req1} = read_body(Req, [], 0),
    try jsx:decode(Raw, [return_maps]) of
        M when is_map(M) -> {M, Req1};
        _ -> damage_jabber:fail(bad_request)
    catch _:_ -> damage_jabber:fail(bad_request)
    end;
body(Req, _) -> {#{}, Req}.
read_body(Req, Acc, Count) ->
    {Tag, Chunk, Req1} = cowboy_req:read_body(Req, #{length => 8192, period => 5000}),
    N = Count + byte_size(Chunk),
    case N =< 73728 of true -> ok; false -> damage_jabber:fail(body_too_large) end,
    case Tag of
        more -> read_body(Req1, [Chunk | Acc], N);
        ok -> {iolist_to_binary(lists:reverse([Chunk | Acc])), Req1}
    end.
key(Req) -> cowboy_req:header(<<"idempotency-key">>, Req).
dispatch(registrations, O, J, R) -> {200, damage_jabber_registry:registration(O, J, key(R))};
dispatch(transactions, O, J, _) -> {202, damage_jabber_registry:submit(O, J)};
dispatch(account, O, _, _) -> {200, damage_jabber:public_account(damage_jabber:account(O))};
dispatch(intents, O, J, R) -> {200, damage_jabber_registry:intent(O, J, key(R))};
dispatch(sync, O, J, _) ->
    damage_jabber_registry:fields(J, []), {202, damage_jabber_registry:sync(O)};
dispatch(operation, O, _, R) ->
    {200, damage_jabber_registry:get_operation(O, cowboy_req:binding(operation_id, R))};
dispatch(sessions, O, J, R) ->
    damage_jabber_registry:fields(J, []),
    {201, damage_jabber:need(damage_jabber_sync:issue_session(O, key(R)))};
dispatch(revoke_session, O, _, R) ->
    {200, damage_jabber:need(damage_jabber_sync:revoke_session(O, cowboy_req:binding(session_id, R)))};
dispatch(chat_capabilities, O, _, _) -> {200, damage_chat_gateway:capabilities(O)};
dispatch(conversations, O, J, R) -> {201, damage_chat_gateway:create(O, J, key(R))};
dispatch(conversation, O, _, R) ->
    {200, damage_chat_gateway:conversation(O, cowboy_req:binding(conversation_id, R))};
dispatch(message, O, J, R) ->
    {202, damage_chat_gateway:message(O, cowboy_req:binding(conversation_id, R), J, key(R))};
dispatch(request, O, _, R) -> {200, damage_chat_gateway:request(O, cowboy_req:binding(request_id, R))}.

headers() -> #{<<"content-type">> => <<"application/json; charset=utf-8">>,
               <<"cache-control">> => <<"no-store">>,
               <<"x-content-type-options">> => <<"nosniff">>,
               <<"referrer-policy">> => <<"no-referrer">>}.
reply(Code, Body, Req) ->
    Req1 = cowboy_req:reply(Code, headers(), jsx:encode(Body), Req),
    {ok, Req1, undefined}.
reply(Code, Body, Req, Owner) ->
    Req1 = cowboy_req:reply(Code, (headers())#{<<"x-damage-account">> => Owner}, jsx:encode(Body), Req),
    {ok, Req1, undefined}.
error_body(Code) -> #{error => #{code => string:uppercase(atom_to_binary(Code))}}.
error_status(unauthorized) -> 401;
error_status(auth_changed) -> 409;
error_status(not_found) -> 404;
error_status(method_not_allowed) -> 405;
error_status(unsupported_media_type) -> 415;
error_status(body_too_large) -> 413;
error_status(rate_limited) -> 429;
error_status(C) when C =:= forbidden; C =:= account_suspended; C =:= index_forbidden;
                     C =:= operator_banned; C =:= csrf_rejected; C =:= remote_consent_required -> 403;
error_status(C) when C =:= idempotency_conflict; C =:= operation_pending; C =:= intent_expired;
                     C =:= account_not_ready; C =:= conversation_busy; C =:= policy_changed;
                     C =:= session_expired; C =:= session_limit; C =:= conversation_limit -> 409;
error_status(C) when C =:= forbidden_field; C =:= bad_request; C =:= invalid_localpart;
                     C =:= reserved_localpart; C =:= idempotency_key_required;
                     C =:= query_token_forbidden; C =:= invalid_signed_transaction -> 400;
error_status(_) -> 503.

%% SSE emits durable request transitions, not invented token-level progress.
%% Each publication revalidates authentication, owner and current corpus scope.
stream(O, ID, Req0) ->
    R = damage_chat_gateway:request(O, ID),
    H = (headers())#{<<"content-type">> := <<"text/event-stream">>,
                     <<"x-accel-buffering">> => <<"no">>},
    Req = cowboy_req:stream_reply(200, H, Req0),
    S = #{owner => O, request_id => ID, until => damage_jabber:now() + 60, last => undefined},
    send_event(R, Req, S).
send_event(R, Req, S) ->
    Status = maps:get(status, R),
    Terminal = lists:member(Status, [<<"completed">>, <<"failed">>, <<"unknown">>, <<"cancelled">>]),
    case maps:get(last, S) =:= Status of
        true -> cowboy_req:stream_body(<<": heartbeat\n\n">>, nofin, Req);
        false ->
            Payload = [<<"event: request\nid: ">>, maps:get(request_id, S), <<"-">>, Status,
                       <<"\ndata: ">>, jsx:encode(R), <<"\n\n">>],
            cowboy_req:stream_body(Payload, nofin, Req)
    end,
    case Terminal of
        true -> cowboy_req:stream_body(<<>>, fin, Req), {ok, Req, S};
        false -> erlang:send_after(2000, self(), poll), {cowboy_loop, Req, S#{last := Status}}
    end.
info(poll, Req, #{owner := O, request_id := ID, until := Until} = S) ->
    try
        {O, _} = authenticate(Req),
        true = damage_jabber:now() < Until,
        R = damage_chat_gateway:request(O, ID),
        case send_event(R, Req, S) of
            {cowboy_loop, Req1, S1} -> {ok, Req1, S1};
            {ok, Req1, S1} -> {stop, Req1, S1}
        end
    catch _:_ ->
        cowboy_req:stream_body(<<"event: closed\ndata: {}\n\n">>, fin, Req),
        {stop, Req, S}
    end;
info(_, Req, S) -> {ok, Req, S}.
terminate(_, _, _) -> ok.
