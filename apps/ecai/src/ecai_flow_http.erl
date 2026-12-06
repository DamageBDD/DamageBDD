%% Public sandbox only. Demo bearer tokens authorize no existing ECAI or Damage API.
-module(ecai_flow_http).
-export([trails/0, init/2]).
-ifdef(TEST).
-export([origin_ok/1]).
-endif.
trails() ->
    [trail("/flow", page, [get]), trail("/flow/", page, [get]),
     trail("/ecai/flow/v1/catalog", catalog, [get]),
     trail("/ecai/flow/v1/sessions", sessions, [post]),
     trail("/ecai/flow/v1/session", session, [get]),
     trail("/ecai/flow/v1/missions/:id", mission, [get]),
     trail("/ecai/flow/v1/missions/:id/run", run, [post]),
     trail("/ecai/flow/v1/missions/:id/contributions", contributions, [post]),
     trail("/ecai/flow/v1/receipts/:id", receipt, [get])].
trail(Path, Action, Methods) ->
    Produces = case Action of page -> ["text/html"]; _ -> ["application/json"] end,
    trails:trail(Path, ?MODULE, #{action => Action, methods => Methods},
        maps:from_list([{M, #{tags => ["ECAI Flow sandbox"], produces => Produces}} || M <- Methods])).
init(Req, #{action := Action, methods := Methods} = State) ->
    Method = cowboy_req:method(Req),
    Allowed = [string:uppercase(atom_to_binary(M, utf8)) || M <- Methods],
    case {ecai_flow_srv:enabled(), lists:member(Method, Allowed), origin_ok(Req)} of
        {false, _, _} -> error_reply(demo_disabled, Req, State);
        {_, false, _} ->
            R = cowboy_req:set_resp_header(<<"allow">>, iolist_to_binary(lists:join(<<", ">>, Allowed)), Req),
            error_reply(method_not_allowed, R, State);
        {_, _, false} -> error_reply(origin_rejected, Req, State);
        _ -> route(Action, Method, Req, State)
    end.
origin_ok(Req) ->
    case cowboy_req:header(<<"sec-fetch-site">>, Req, <<>>) of
        <<"cross-site">> -> false;
        _ ->
            Expected = iolist_to_binary(application:get_env(ecai, flow_public_origin,
                cowboy_req:uri(Req, #{path => undefined, qs => undefined}))),
            case cowboy_req:header(<<"origin">>, Req) of undefined -> true; Expected -> true; _ -> false end
    end.
route(page, <<"GET">>, Req, State) ->
    case file:read_file(filename:join(code:priv_dir(ecai), "static/flow/index.html")) of
        {ok, Html} -> {ok, cowboy_req:reply(200, (headers())#{<<"content-type">> => <<"text/html; charset=utf-8">>}, Html, Req), State};
        _ -> error_reply(demo_unavailable, Req, State)
    end;
route(catalog, <<"GET">>, Req, State) -> result(ecai_flow_srv:request(catalog), Req, State);
route(mission, <<"GET">>, Req, State) -> result(ecai_flow_srv:request({bundle, cowboy_req:binding(id, Req)}), Req, State);
route(session, <<"GET">>, Req, State) -> result(ecai_flow_srv:request({session, token(Req)}), Req, State);
route(receipt, <<"GET">>, Req, State) -> result(ecai_flow_srv:request({receipt, token(Req), cowboy_req:binding(id, Req)}), Req, State);
route(Action, <<"POST">>, Req0, State) ->
    case read_json(Req0) of
        {ok, Body, Req} ->
            Request = case Action of
                sessions -> {Peer, _} = cowboy_req:peer(Req), {create, Body, Peer};
                run -> {run, token(Req), cowboy_req:binding(id, Req), Body, cowboy_req:header(<<"idempotency-key">>, Req)};
                contributions -> {contribute, token(Req), cowboy_req:binding(id, Req), Body, cowboy_req:header(<<"idempotency-key">>, Req)}
            end,
            result(ecai_flow_srv:request(Request), Req, State);
        {error, Why, Req} -> error_reply(Why, Req, State)
    end.
token(Req) ->
    case cowboy_req:header(<<"authorization">>, Req, <<>>) of
        <<"Bearer ", Token:64/binary>> -> Token;
        _ -> undefined
    end.
read_json(Req) ->
    Type = hd(binary:split(cowboy_req:header(<<"content-type">>, Req, <<>>), <<";">>)),
    case string:trim(string:lowercase(Type)) of
        <<"application/json">> -> read_chunks(Req, [], 0, erlang:monotonic_time(millisecond) + 5000);
        _ -> {error, json_required, Req}
    end.
read_chunks(Req0, Acc, Size, Deadline) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    case Remaining > 0 of
        false -> {error, body_timeout, Req0};
        true ->
            try cowboy_req:read_body(Req0, #{length => 16385, period => Remaining, timeout => Remaining + 1000}) of
                {Tag, Bytes, Req} ->
                    N = Size + byte_size(Bytes),
                    case {N =< 16384, Tag} of
                        {false, _} -> {error, request_too_large, Req};
                        {true, more} -> read_chunks(Req, [Bytes | Acc], N, Deadline);
                        {true, ok} ->
                            try json:decode(iolist_to_binary(lists:reverse([Bytes | Acc]))) of
                                M when is_map(M) -> {ok, M, Req};
                                _ -> {error, json_object_required, Req}
                            catch _:_ -> {error, invalid_json, Req} end
                    end
            catch _:_ -> {error, body_timeout, Req0} end
    end.
result({ok, Data}, Req, State) -> respond(200, #{ok => true, data => Data}, Req, State);
result({error, Why}, Req, State) -> error_reply(Why, Req, State).
error_reply(Why, Req, State) ->
    Code = case Why of
        demo_disabled -> 503; demo_unavailable -> 503;
        demo_session_required -> 401; session_expired -> 401;
        origin_rejected -> 403; action_not_permitted -> 403;
        mission_not_found -> 404; receipt_not_found -> 404;
        method_not_allowed -> 405; body_timeout -> 408;
        stale_bundle -> 409; fresh_run_required -> 409; checks_not_passed -> 409;
        idempotency_conflict -> 409; session_complete -> 409; already_contributed -> 409;
        request_too_large -> 413; json_required -> 415;
        rate_limited -> 429; demo_capacity_full -> 429; session_action_limit -> 429; replay_limit -> 429;
        _ -> 400
    end,
    respond(Code, #{ok => false, error => Why}, Req, State).
respond(Code, Body, Req, State) ->
    H = case Code of 429 -> (headers())#{<<"retry-after">> => <<"60">>}; _ -> headers() end,
    {ok, cowboy_req:reply(Code, H, json:encode(Body), Req), State}.
headers() -> #{<<"content-type">> => <<"application/json; charset=utf-8">>,
    <<"cache-control">> => <<"no-store, private">>, <<"vary">> => <<"Authorization">>,
    <<"x-content-type-options">> => <<"nosniff">>, <<"referrer-policy">> => <<"no-referrer">>,
    <<"content-security-policy">> => <<"default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'">>}.
