%% Offline receipt tests. No credentials, exchange requests, or production state.
-module(damage_mm_submission_tests).
-include_lib("eunit/include/eunit.hrl").
-export([place/2]).

intent() ->
    #{client_id => <<"dmm2-fixture-00000000000000000000">>,
      symbol => <<"BTCUSDT">>, side => <<"SELL">>,
      price => damage_mm_math:dec(<<"64576.55">>),
      quantity => damage_mm_math:dec(<<"0.000015">>), filled => 0,
      status => unknown, phase => place_pending, created_ms => 1794811566591}.

details() -> #{method => post, endpoint => <<"/api/trade/order/place">>,
               http_status => 200, proxy => direct, message => <<"Fixture refusal">>}.

application_error_details_test() ->
    Expected = {exchange_rejected, <<"4999">>, details()},
    ?assertEqual({unknown, Expected}, damage_mm_coinstore:place_with(
        intent(), fun(_) -> error(Expected) end)).

known_rejection_details_test() ->
    Expected = {exchange_rejected, <<"3113">>, details()},
    ?assertEqual({rejected, Expected}, damage_mm_coinstore:place_with(
        intent(), fun(_) -> error(Expected) end)).

duplicate_still_unknown_test() ->
    E = {exchange_rejected, <<"3111">>, details()},
    ?assertEqual({unknown, E}, damage_mm_coinstore:place_with(
        intent(), fun(_) -> error(E) end)).

transport_still_unknown_test() ->
    ?assertEqual({unknown, exchange_transport_error},
        damage_mm_coinstore:place_with(intent(), fun(_) -> error(exchange_transport_error) end)).

malformed_ack_still_unknown_test() ->
    ?assertEqual({unknown, invalid_exchange_identifier},
        damage_mm_coinstore:place_with(intent(), fun(_) -> #{} end)).

exception_arguments_not_exposed_test() ->
    Secret = <<"fixture-private-argument">>,
    {unknown, Public} = damage_mm_coinstore:place_with(
        intent(), fun(_) -> error({badmatch, Secret}) end),
    ?assertEqual(nomatch, binary:match(term_to_binary(Public), Secret)),
    ?assertMatch({unexpected_exception, #{reason := badmatch}}, Public).

post_only_request_preserved_test() ->
    Intent = intent(),
    TestPid = self(),
    Ref = make_ref(),
    %% No assertions inside the adapter callback: place_with/2 catches errors.
    %% Also avoid nesting assertion macros in another assertion's expression.
    Request = fun(Body) ->
        TestPid ! {Ref, Body},
        #{<<"order_id">> => 123456}
    end,
    Result = damage_mm_coinstore:place_with(Intent, Request),
    Body = receive
        {Ref, Captured} -> Captured
    after 0 ->
        error(request_callback_not_called)
    end,
    %% The request callback is synchronous. Check its call count separately.
    receive
        {Ref, _Extra} -> error(request_callback_called_more_than_once)
    after 0 ->
        ok
    end,
    ?assertEqual({ok, <<"123456">>}, Result),
    ?assertMatch(#{symbol := <<"BTCUSDT">>, side := <<"SELL">>,
                  ordType := <<"POST_ONLY">>, timeInForce := <<"GTC">>,
                  ordPrice := <<"64576.55">>, ordQty := <<"0.000015">>}, Body),
    ?assertEqual(maps:get(client_id, Intent), maps:get(clOrdId, Body)),
    ?assert(is_integer(maps:get(timestamp, Body))),
    ?assert(maps:get(timestamp, Body) > 0).

receipt_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun(P) -> ?_test(unknown_is_durable(P)) end,
        fun(P) -> ?_test(rejection_retains_receipt_and_counters(P)) end,
        fun(P) -> ?_test(ack_retains_id_before_lookup(P)) end,
        fun(P) -> ?_test(adapter_exception_is_durable(P)) end,
        fun(P) -> ?_test(legacy_intent_stays_unresolved(P)) end,
        fun(P) -> ?_test(unexpected_reply_stays_unresolved(P)) end
    ]}.

setup() ->
    {ok, _} = application:ensure_all_started(crypto),
    Path = filename:join("/tmp", "damage-mm-submission-test-" ++
        os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    I = intent(),
    J = #{version => 1, uid => <<"fixture">>, orders => #{maps:get(client_id, I) => I},
          submitted => 123, lifetime_btc_submitted => 456},
    ok = damage_mm_disk:write(Path, J),
    Path.
cleanup(Path) -> file:delete(Path), ok.

submit(Path, Reply) ->
    put({?MODULE, path}, Path), put({?MODULE, reply}, Reply), put({?MODULE, calls}, 0),
    J = damage_mm_disk:read(Path, #{}),
    Result = damage_mm_cycle:submit_once(?MODULE, fixture_credentials, Path, J, intent()),
    ?assertEqual(1, get({?MODULE, calls})),
    Result.

%% The fake verifies that the durable intent exists BEFORE the adapter call.
place(fixture_credentials, I) ->
    put({?MODULE, calls}, get({?MODULE, calls}) + 1),
    J = damage_mm_disk:read(get({?MODULE, path}), #{}),
    ?assertEqual(I, maps:get(maps:get(client_id, I), maps:get(orders, J))),
    case get({?MODULE, reply}) of
        {raise_fixture, E} -> error(E);
        Reply -> Reply
    end.

unknown_is_durable(Path) ->
    E = {exchange_rejected, <<"4999">>, details()},
    {unknown, J} = submit(Path, {unknown, E}),
    ?assertEqual(J, damage_mm_disk:read(Path, #{})),
    O = maps:get(maps:get(client_id, intent()), maps:get(orders, J)),
    ?assertMatch(#{outcome := unknown, reason := E}, maps:get(submission, O)),
    ?assertEqual(maps:get(submission, O), maps:get(last_submission, J)),
    ?assertEqual(123, maps:get(submitted, J)),
    ?assertEqual(456, maps:get(lifetime_btc_submitted, J)),
    [Public] = damage_mm_cycle:pending_orders(Path, #{expected_uid => <<"fixture">>}),
    ?assertEqual(maps:get(submission, O), maps:get(submission, Public)).

rejection_retains_receipt_and_counters(Path) ->
    {rejected, J} = submit(Path, {rejected, <<"3113">>}),
    ?assertEqual(#{}, maps:get(orders, J)),
    ?assertMatch(#{outcome := rejected, reason := {exchange_rejected, <<"3113">>}},
                 maps:get(last_submission, J)),
    ?assertEqual(123, maps:get(submitted, J)),
    ?assertEqual(456, maps:get(lifetime_btc_submitted, J)),
    ?assertEqual(J, damage_mm_disk:read(Path, #{})).

ack_retains_id_before_lookup(Path) ->
    {acknowledged, J} = submit(Path, {ok, <<"123456">>}),
    O = maps:get(maps:get(client_id, intent()), maps:get(orders, J)),
    ?assertEqual(<<"123456">>, maps:get(order_id, O)),
    ?assertMatch(#{outcome := acknowledged, order_id := <<"123456">>}, maps:get(submission, O)),
    ?assertEqual(unknown, maps:get(status, O)),
    ?assertEqual(J, damage_mm_disk:read(Path, #{})).

adapter_exception_is_durable(Path) ->
    {unknown, J} = submit(Path, {raise_fixture, {badmatch, <<"private-fixture-data">>}}),
    R = maps:get(last_submission, J),
    ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"private-fixture-data">>)),
    ?assertMatch(#{outcome := unknown, reason := {unexpected_exception, _}}, R),
    ?assertEqual(1, map_size(maps:get(orders, J))).

legacy_intent_stays_unresolved(Path) ->
    Before = damage_mm_disk:read(Path, #{}),
    [Public] = damage_mm_cycle:pending_orders(Path, #{expected_uid => <<"fixture">>}),
    ?assertEqual(not_recorded, maps:get(submission, Public)),
    ?assertEqual(Before, damage_mm_disk:read(Path, #{})),
    ?assertEqual(1, map_size(maps:get(orders, Before))).

unexpected_reply_stays_unresolved(Path) ->
    {unknown, J} = submit(Path, #{payload => <<"private-fixture-data">>}),
    ?assertMatch(#{outcome := unknown, reason := unexpected_placement_reply},
                 maps:get(last_submission, J)),
    ?assertEqual(1, map_size(maps:get(orders, J))).
