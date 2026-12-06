-module(damage_node_wallet_channel_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S, damage_node_wallet_channel).

peer_id() -> <<"02", (binary:copy(<<"ab">>, 32))/binary>>.

raw_peer_tuple_regression_test() ->
    Raw = [{peer_id(), <<"Small peer">>, 1.25, 50000000000}],
    ?assertError(badarg, jsx:encode(#{best_peers => Raw})),
    {200, Body} = ?S:peer_response(10000, Raw),
    Decoded = jsx:decode(jsx:encode(Body), [return_maps]),
    [Peer] = maps:get(<<"best_peers">>, Decoded),
    ?assertEqual(peer_id(), maps:get(<<"node_id">>, Peer)),
    ?assertEqual(<<"50000000000">>, maps:get(<<"network_capacity_msat">>, Peer)),
    ?assertEqual(10000000, maps:get(<<"amount_msat">>, Decoded)).

empty_discovery_is_success_test() ->
    {200, #{ok := true, best_peers := []}} = ?S:peer_response(10000, []),
    ok.

unavailable_discovery_is_not_empty_success_test() ->
    {503, #{ok := false}} = ?S:peer_response(10000, {error, timeout}),
    ok.

invalid_discovery_is_rejected_test() ->
    lists:foreach(fun(Invalid) ->
        {502, #{ok := false}} = ?S:peer_response(10000, [Invalid])
    end, [{peer_id(), <<255>>, 1.0, 10}, {peer_id(), <<"a">>, self(), 10},
        {<<"not-a-node">>, <<"a">>, 1, 10}, {peer_id(), <<"a">>, 1, -1}, #{}]).

wrapped_and_case_normalized_peer_test() ->
    Upper = string:uppercase(peer_id()),
    %% Prefix 02 is unchanged; hexadecimal payload is canonicalized.
    {200, #{best_peers := [#{node_id := Id}]}} =
        ?S:peer_response(10000, {ok, [{Upper, "Alias", 1, 1000}]}),
    ?assertEqual(peer_id(), Id).

query_units_test() ->
    ?assertEqual({ok, 10000}, ?S:query_amount([{<<"amount_sats">>, <<"10000">>}])),
    ?assertEqual({ok, 10000}, ?S:query_amount([{<<"amount_msat">>, <<"10000000">>}])),
    ?assertEqual({ok, 200000}, ?S:query_amount([])).

invalid_queries_test_() ->
    Values = [<<"0">>, <<"-1">>, <<"10000.5">>, <<"1e4">>, <<" ">>, <<"16777216">>, true],
    [?_assertMatch({error, _}, ?S:query_amount([{<<"amount_sats">>, V}])) || V <- Values].

ambiguous_or_fractional_query_test() ->
    ?assertMatch({error, _}, ?S:query_amount([{<<"amount_msat">>, <<"10000001">>}])),
    ?assertMatch({error, _}, ?S:query_amount([{<<"amount_sats">>, <<"1">>}, {<<"amount_sats">>, <<"2">>}])),
    ?assertMatch({error, _}, ?S:query_amount([{<<"amount_sats">>, <<"1">>}, {<<"amount_msat">>, <<"1000">>}])).

input() -> #{<<"peer">> => peer_id(), <<"amount_sats">> => <<"10000">>,
    <<"holdback_sats">> => <<"25000">>, <<"fee_allowance_sats">> => <<"1000">>,
    <<"announce">> => false, <<"feerate">> => <<"normal">>}.

strict_inputs_test() ->
    {ok, Params} = ?S:input(input()),
    ?assertEqual(10000, maps:get(amount_sats, Params)),
    ?assertEqual(false, maps:get(announce, Params)),
    ?assertEqual(1, maps:get(minconf, Params)),
    ?assertMatch({error, _}, ?S:input((input())#{<<"amount_sats">> => 10000.5})),
    ?assertMatch({error, _}, ?S:input((input())#{<<"announce">> => <<"false">>})),
    ?assertMatch({error, _}, ?S:input((input())#{<<"fee_allowance_sats">> => 0})),
    ?assertMatch({error, _}, ?S:input(maps:remove(<<"holdback_sats">>, input()))).

summary() -> #{sources => #{listfunds => #{ok => true},
    listpeerchannels => #{ok => true, data => #{channels => []}}},
    balances => #{onchain => #{confirmed_spendable_sats => 39969}},
    capabilities => #{send_onchain => true}}.

screenshot_budget_test() ->
    {ok, Params} = ?S:input(input()),
    Plan = ?S:plan(Params, summary()),
    ?assertEqual(true, maps:get(affordable_estimate, Plan)),
    ?assertEqual(13969, maps:get(max_channel_sats_estimate, Plan)),
    ?assertEqual(28969, maps:get(estimated_remaining_sats, Plan)),
    Blocked = ?S:plan(Params#{holdback_sats => 50000}, summary()),
    ?assertEqual(false, maps:get(affordable_estimate, Blocked)),
    ?assertEqual(0, maps:get(max_channel_sats_estimate, Blocked)).

unknown_and_syncing_block_funding_test() ->
    {ok, Params} = ?S:input(input()),
    Missing = ?S:plan(Params, #{}),
    ?assertEqual(false, maps:get(affordable_estimate, Missing)),
    ?assertEqual(null, maps:get(max_channel_sats_estimate, Missing)),
    Blocked = ?S:plan(Params, (summary())#{capabilities => #{send_onchain => false}}),
    ?assertEqual(false, maps:get(affordable_estimate, Blocked)).

existing_peer_blocks_new_open_test() ->
    {ok, Params} = ?S:input(input()),
    S = summary(), Sources = maps:get(sources, S),
    Known = S#{sources => Sources#{listpeerchannels => #{ok => true,
        data => #{channels => [#{peer_id => peer_id(), state => <<"DUALOPEND_OPEN_INIT">>}]}}}},
    ?assertEqual(false, maps:get(affordable_estimate, ?S:plan(Params, Known))).

healthy_empty_and_failed_channel_sources_test() ->
    Funds = #{ok => true, data => #{outputs => [], channels => []}},
    Empty = damage_node_wallet_http:wallet_balances(Funds,
        #{ok => true, data => #{channels => []}}),
    ?assertEqual(0, maps:get(spendable_msat, maps:get(lightning, Empty))),
    ?assertEqual(true, maps:get(spendable_complete, maps:get(lightning, Empty))),
    Failed = damage_node_wallet_http:wallet_balances(Funds, #{ok => false}),
    ?assertEqual(null, maps:get(spendable_msat, maps:get(lightning, Failed))),
    ?assertEqual(false, maps:get(source_available, maps:get(lightning, Failed))).

malformed_collections_fail_closed_test() ->
    ?assertMatch(#{ok := false}, damage_node_wallet_http:probe(listpeerchannels, fun() -> #{} end)),
    ?assertMatch(#{ok := false}, damage_node_wallet_http:probe(listpeerchannels,
        fun() -> #{channels => [#{}]} end)),
    ?assertMatch(#{ok := false}, damage_node_wallet_http:probe(listfunds,
        fun() -> #{outputs => [#{amount_msat => -1, reserved => false, status => <<"confirmed">>}], channels => []} end)),
    ?assertMatch(#{ok := true}, damage_node_wallet_http:probe(listfunds,
        fun() -> #{outputs => [], channels => []} end)).

spent_outputs_not_funds_test() ->
    Funds = #{ok => true, data => #{outputs => [
        #{status => <<"spent">>, reserved => false, amount_msat => 9000000},
        #{status => <<"confirmed">>, reserved => false, amount_msat => 39969000}
    ], channels => []}},
    Balances = damage_node_wallet_http:wallet_balances(Funds, #{ok => true, data => #{channels => []}}),
    Onchain = maps:get(onchain, Balances),
    ?assertEqual(39969, maps:get(confirmed_spendable_sats, Onchain)),
    ?assertEqual(0, maps:get(unconfirmed_sats, Onchain)).

offline_channels_are_not_currently_spendable_test() ->
    Funds = #{ok => true, data => #{outputs => [], channels => []}},
    Peer = #{peer_id => peer_id(), state => <<"CHANNELD_NORMAL">>, peer_connected => false,
        spendable_msat => 55000000, receivable_msat => 35000000},
    Balances = damage_node_wallet_http:wallet_balances(Funds, #{ok => true, data => #{channels => [Peer]}}),
    Lightning = maps:get(lightning, Balances),
    ?assertEqual(0, maps:get(spendable_msat, Lightning)),
    ?assertEqual(0, maps:get(connected_channels, Lightning)).
