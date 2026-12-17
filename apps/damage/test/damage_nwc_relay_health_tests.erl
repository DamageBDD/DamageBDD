%% No live relay, wallet, payment, or RPC. Drive two Gun owners independently.
-module(damage_nwc_relay_health_tests).
-include_lib("eunit/include/eunit.hrl").
-define(A, <<"wss://nos.lol">>).
-define(B, <<"wss://relay.primal.net">>).
-define(C, <<"wss://relay.damus.io">>).

retry_deadline_test() ->
    Now = -576388298367,
    F = #{disabled => false, attempt => 1, circuit_until_ms => 0},
    Retry = fun damage_nwc_listener:retry_state/2,
    ?assertEqual(try_connect, Retry(F, Now)),
    ?assertEqual(try_connect, Retry(F#{circuit_until_ms => undefined}, Now)),
    Until = Now + 900000,
    Open = F#{circuit_until_ms => Until},
    ?assertEqual(wait, Retry(Open, Now)),
    ?assertEqual(try_connect, Retry(Open, Until)),
    ?assertEqual(disabled, Retry(F#{disabled => true}, Now)).

relay_lifecycle_test_() ->
    {timeout, 20, fun isolated/0}.

isolated() ->
    ?assertEqual(undefined, whereis(damage_nwc_listener)),
    Test = self(),
    Mods = [gun, damage_nostr, damage_nwc_request_event],
    ok = meck:new(Mods, [non_strict, no_link]),
    try
        ok = meck:expect(damage_nostr, service_pubkey_hex, fun() -> binary:copy(<<"1">>, 64) end),
        ok = meck:expect(damage_nostr, public_key_hex, fun() -> binary:copy(<<"1">>, 64) end),
        ok = meck:expect(damage_nwc_request_event, verify, fun
            (#{<<"id">> := <<"request">>}, _) -> {ok, #{id => <<"request">>, pubkey => <<"client">>}};
            (_, _) -> {error, invalid_request_event}
        end),
        ok = meck:expect(damage_nostr, nwc_decode_request,
            fun(_) -> {ok, #{<<"method">> => <<"get_info">>}} end),
        ok = meck:expect(damage_nostr, nwc_encode_response, fun(_, _, 23195) ->
            {ok, #{<<"id">> => binary:copy(<<"a">>, 64)}}
        end),
        ok = meck:expect(damage_nostr, normalize_relays, fun(Rs) -> Rs end),
        ok = meck:expect(damage_nostr, create_signed_event, fun(_, _, _) ->
            {ok, #{<<"id">> => <<"fixture">>}}
        end),
        ok = meck:expect(damage_nostr, open_relay_ws, fun(#{url := Url}, _) ->
            Test ! {opening, Url, self()},
            receive {resolve, R} -> R after 5000 -> error(no_fixture_response) end
        end),
        ok = meck:expect(gun, close, fun(_) -> ok end),
        ok = meck:expect(gun, ws_send, fun(Pid, Stream, {text, Msg}) ->
            Test ! {sent, Pid, Stream, jsx:decode(Msg, [return_maps])},
            ok
        end),
        %% Manual connect ticks instead of sleeping through backoff.
        {ok, L} = damage_nwc_listener:start_link([
            {relays, [#{url => ?A}, #{url => ?A}]},
            {reconnect_ms, 60000}, {healthcheck_ms, 0}, {max_retries, 8}, {min_connected_relays, 2}
        ]),
        try
            exercise(L),
            [?assert(meck:validate(M)) || M <- Mods]
        after
            case is_process_alive(L) of true -> gen_server:stop(L); false -> ok end
        end
    after
        meck:unload(Mods)
    end.

exercise(L) ->
    OwnerA = opening(?A),
    %% The opener can be stuck without blocking state inspection.
    ?assertMatch(#{state := pending}, relay(?A)),
    {A, RefA, IdA} = open(OwnerA),
    assert_health(0, degraded),
    %% Forwarding from the general reader before a reply path is ready
    %% must not suppress the later direct frame.
    Event = #{<<"id">> => <<"request">>},
    gen_server:cast(L, {wallet_request, Event}),
    L ! connect,
    L ! {gun_ws, A, RefA, frame([<<"EOSE">>, <<"wrong">>])},
    L ! {gun_ws, A, stale, frame([<<"EOSE">>, IdA])},
    L ! {gun_ws, A, RefA, frame([<<"EVENT">>, IdA, #{}])},
    assert_health(0, degraded),
    receive {sent, A, _, [<<"REQ">> | _]} -> error(duplicate_req) after 0 -> ok end,
    %% A configured minimum of two cannot silently become one.
    OwnerA ! {gun_ws, A, RefA, frame([<<"EOSE">>, IdA])},
    await_info(A),
    assert_health(1, degraded),
    ?assertMatch(#{state := subscribed, subscribed_at_ms := T} when is_integer(T), relay(?A)),
    ok = damage_nwc_listener:add_relays([#{url => ?B}]),
    OwnerB = opening(?B),
    ?assertNotEqual(OwnerA, OwnerB),
    assert_health(1, degraded),
    {B, RefB, IdB} = open(OwnerB),
    L ! {gun_ws, B, RefB, frame([<<"EOSE">>, IdA])},
    assert_health(1, degraded),
    OwnerB ! {gun_ws, B, RefB, frame([<<"EOSE">>, IdB])},
    await_info(B),
    L ! {subscription_timeout, ?B, IdB},
    L ! {gun_ws, B, RefB, frame([<<"CLOSED">>, IdA, <<"unrelated">>])},
    assert_health(2, healthy),
    L ! {gun_ws, A, RefA, frame([<<"EVENT">>, IdA, Event])},
    L ! {gun_ws, B, RefB, frame([<<"EVENT">>, IdB, Event])},
    ReplyId = binary:copy(<<"a">>, 64),
    await_response(A, ReplyId),
    await_response(B, ReplyId),
    L ! {gun_ws, A, stale, frame([<<"OK">>, ReplyId, true, <<>>])},
    ?assertMatch(#{replies := #{pending := 1, queued := 1}}, relay(?A)),
    L ! {gun_ws, A, RefA, frame([<<"OK">>, ReplyId, true, <<>>])},
    L ! {gun_ws, A, RefA, frame([<<"OK">>, ReplyId, false, <<"contradiction">>])},
    ?assertMatch(#{replies := #{accepted := 1, rejected := 0, pending := 0}}, relay(?A)),
    ?assertMatch(#{replies := #{accepted := 0, pending := 1, queued := 1}}, relay(?B)),
    L ! {gun_ws, B, RefB, frame([<<"OK">>, ReplyId, false, <<"private reason">>])},
    ?assertMatch(#{replies := #{rejected := 1, pending := 0}}, relay(?B)),
    ?assertEqual(nomatch, binary:match(term_to_binary(relay(?B)), <<"private reason">>)),
    %% Only the matched subscription is removed. The first stays up.
    Closed = erlang:monitor(process, OwnerB),
    L ! {gun_ws, B, RefB, frame([<<"CLOSED">>, IdB, <<"private reason">>, #{}])},
    assert_health(1, degraded),
    down(Closed),
    ?assertMatch(#{state := retrying, attempts := 1, last_failure := subscription_closed}, relay(?B)),
    ?assertMatch(#{state := subscribed}, relay(?A)),
    L ! connect,
    Retry = opening(?B),
    {B2, RefB2, IdB2} = open(Retry),
    L ! {gun_ws, B, RefB, frame([<<"EOSE">>, IdB])},
    L ! {subscription_timeout, ?B, IdB},
    assert_health(1, degraded),
    ?assertMatch(#{state := pending}, relay(?B)),
    L ! {subscription_timeout, ?B, IdB2},
    ?assertMatch(#{attempts := 2, last_failure := confirmation_timeout}, relay(?B)),
    L ! connect,
    Retry2 = opening(?B),
    {B3, RefB3, IdB3} = open(Retry2),
    L ! {gun_ws, B2, RefB2, close},
    L ! {gun_ws, B3, RefB3, frame([<<"EOSE">>, IdB3])},
    assert_health(2, healthy),
    ?assertMatch(#{attempts := 0, last_failure := none, replies := #{queued := 0}}, relay(?B)),
    ok = damage_nwc_listener:add_relays([#{url => ?C}]),
    OwnerC = opening(?C),
    {C, RefC, IdC} = open(OwnerC),
    L ! {gun_ws, C, RefC, frame([<<"EOSE">>, IdC])},
    assert_health(3, healthy),
    L ! {gun_ws, B3, RefB3, {close, 1001, <<>>}},
    assert_health(2, healthy),
    L ! {gun_ws, C, RefC, close},
    assert_health(1, degraded),
    ?assertMatch(#{replies := #{accepted := 1}}, relay(?A)),
    L ! connect,
    Waiting = opening(?B),
    L ! {open_timeout, ?B, Waiting},
    ?assertMatch(#{state := retrying}, relay(?B)),
    L ! connect,
    Opening = opening(?B),
    Refs = [erlang:monitor(process, P) || P <- [OwnerA, Opening]],
    ok = gen_server:stop(L),
    lists:foreach(fun down/1, Refs).

assert_health(N, Health) ->
    ?assertMatch(#{connected_count := N, health_status := Health},
                 damage_nwc_listener:state_summary()).

relay(Url) ->
    #{relay_health := Rows} = damage_nwc_listener:state_summary(),
    [Row] = [R || #{url := U} = R <- Rows, U =:= Url],
    Row.

opening(Url) ->
    receive {opening, Url, Owner} -> Owner after 1500 -> error({not_opening, Url}) end.

open(Owner) ->
    %% A fake socket process follows the lifetime of its Gun owner.
    Pid = spawn(fun() ->
        M = erlang:monitor(process, Owner),
        receive {'DOWN', M, process, Owner, _} -> ok after 15000 -> ok end
    end),
    Ref = make_ref(),
    Owner ! {resolve, {ok, Pid, Ref}},
    receive
        {sent, Pid, Ref, [<<"REQ">>, Id, _]} -> {Pid, Ref, Id}
    after 1500 -> error(no_subscription_request)
    end.

frame(Frame) -> {text, jsx:encode(Frame)}.
await_response(Pid, Id) ->
    receive {sent, Pid, _, [<<"EVENT">>, #{<<"id">> := Id}]} -> ok
    after 1500 -> error(no_reply) end.
await_info(Pid) ->
    receive {sent, Pid, _, [<<"EVENT">>, _]} -> ok after 1500 -> error(no_info) end.
down(Ref) ->
    receive {'DOWN', Ref, process, _, _} -> ok after 1500 -> error(owner_left_running) end.

relay_reply_observations_test() ->
    M = damage_nwc_reply_observations,
    T = -576388298367,
    A = binary:copy(<<"a">>, 64),
    B = binary:copy(<<"b">>, 64),
    First = M:sent(#{}, A, ok, T),
    Other = M:sent(#{}, B, ok, T),
    ?assertMatch(#{accepted := 0, pending := 1}, M:summary(M:ack(Other, A, true, T), T)),
    Accepted = M:ack(First, A, true, T + 1),
    Twice = M:ack(Accepted, A, false, T + 2),
    ?assertMatch(#{queued := 1, accepted := 1, rejected := 0, pending := 0},
                 M:summary(Twice, T + 3)),
    ?assertMatch(#{queued := 1, rejected := 1, accepted := 0, send_failed := 1},
                 M:summary(M:sent(M:ack(Other, B, false, T), A, error, T), T)),
    ?assertMatch(#{accepted := 0, pending := 0, unconfirmed := 1},
                 M:summary(M:ack(First, A, true, T+30000), T+30000)),
    Full = lists:foldl(fun(I, Acc) -> M:sent(Acc, <<I:512>>, ok, T) end, #{}, lists:seq(1, 70)),
    ?assertMatch(#{queued := 70, unconfirmed := 6, pending := 64}, M:summary(Full, T)),
    ?assertMatch(#{queued := 70, unconfirmed := 70, pending := 0}, M:summary(Full, T+30000)),
    ?assertEqual(nomatch, binary:match(term_to_binary(M:summary(First, T)), A)).
