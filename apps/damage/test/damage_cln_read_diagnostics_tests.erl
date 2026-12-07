-module(damage_cln_read_diagnostics_tests).
-include_lib("eunit/include/eunit.hrl").

id(N) -> <<"02", (binary:copy(N, 64))/binary>>.
info() -> #{id => id(<<"a">>), num_peers => 0}.
edge() -> #{source => id(<<"b">>), destination => id(<<"c">>),
    short_channel_id => <<"1x2x3">>, amount_msat => 12000000, active => true, public => true}.
rpc(Graph, Nodes) -> fun
    (getinfo, #{}) -> info();
    (listchannels, #{}) -> Graph;
    (listnodes, #{}) -> Nodes
end.
run(Graph) -> damage_cln_peer_discovery:run(undefined, rpc(Graph, #{nodes => []})).

feerates_denied_is_specific_test() ->
    Sources = #{getinfo => #{ok => true}, listfunds => #{ok => true},
        listpeerchannels => #{ok => true}, feerates => #{ok => false, kind => rpc,
        error => #{message => <<"Not permitted">>, response => #{code => 1502}}}},
    [I] = damage_cln_read_health:issues(Sources),
    ?assertEqual(<<"feerates">>, maps:get(source, I)),
    ?assertEqual(permission_denied, maps:get(code, I)),
    ?assertEqual(1502, maps:get(rpc_code, I)),
    ?assertNotEqual(nomatch, binary:match(maps:get(action, I), <<"cln_readonly_rune">>)),
    ?assertNotEqual(nomatch, binary:match(damage_cln_read_health:reason([I]), <<"feerates">>)).

healthy_sources_have_no_issues_test() ->
    ?assertEqual([], damage_cln_read_health:issues(#{feerates => #{ok => true}})),
    ?assertEqual(null, damage_cln_read_health:reason([])).

binary_error_keys_test() ->
    ?assertEqual(1502, damage_cln_read_health:code(#{<<"error">> =>
        #{<<"response">> => #{<<"code">> => 1502}}})).

optional_discovery_amount_test() ->
    ?assertEqual({ok, undefined}, damage_cln_peer_discovery:query_amount([])),
    ?assertEqual({ok, 10000}, damage_cln_peer_discovery:query_amount([{<<"amount_sats">>, <<"10000">>}])),
    ?assertMatch({error, _}, damage_cln_peer_discovery:query_amount([{<<"amount_sats">>, <<>>}])),
    ?assertMatch({error, _}, damage_cln_peer_discovery:query_amount([{<<"amount_sats">>, <<"0">>}])).

empty_gossip_is_not_an_rpc_error_test() ->
    R = run(#{channels => []}),
    ?assertEqual(gossip_empty, maps:get(discovery_state, R)),
    ?assertEqual(null, maps:get(amount_sats, R)),
    ?assertEqual([], maps:get(best_peers, R)),
    ?assertEqual(0, maps:get(connected_peers, maps:get(diagnostics, R))),
    ?assertMatch({200, _}, damage_cln_peer_discovery:response(R)).

permission_error_is_not_empty_gossip_test() ->
    R = run(#{code => 1502, message => <<"Not permitted">>}),
    ?assertEqual(false, maps:get(ok, R)),
    ?assertEqual(unavailable, maps:get(discovery_state, R)),
    [I] = maps:get(issues, R),
    ?assertEqual(<<"listchannels">>, maps:get(source, I)),
    ?assertEqual(1502, maps:get(rpc_code, I)),
    ?assertMatch({503, _}, damage_cln_peer_discovery:response(R)).

transport_error_is_not_empty_gossip_test() ->
    R = run({error, timeout}),
    ?assertEqual(false, maps:get(ok, R)),
    ?assertEqual(unavailable, maps:get(discovery_state, R)).

missing_collection_is_not_empty_gossip_test() ->
    ?assertEqual(false, maps:get(ok, run(#{}))),
    ?assertEqual(false, maps:get(ok, run(#{channels => null}))).

all_invalid_rows_are_reported_test() ->
    R = run(#{channels => [#{}, invalid]}),
    ?assertEqual(invalid_graph, maps:get(discovery_state, R)),
    ?assertEqual(false, maps:get(ok, R)),
    ?assertEqual(2, maps:get(ignored_channel_rows, maps:get(diagnostics, R))).

zero_connections_does_not_hide_persisted_gossip_test() ->
    R = run(#{channels => [edge()]}),
    ?assertEqual(ready, maps:get(discovery_state, R)),
    ?assertEqual(2, length(maps:get(best_peers, R))).

bidirectional_capacity_not_double_counted_test() ->
    E = edge(), Reverse = E#{source => maps:get(destination, E), destination => maps:get(source, E)},
    R = run(#{channels => [E, Reverse, E]}),
    lists:foreach(fun(P) ->
        ?assertEqual(<<"12000000">>, maps:get(network_capacity_msat, P)),
        ?assertEqual(1, maps:get(public_channel_count, P)),
        ?assertEqual(false, maps:get(acceptance_verified, P)),
        ?assertEqual(null, maps:get(min_channel_sats, P))
    end, maps:get(best_peers, R)).

self_and_inactive_channels_excluded_test() ->
    R = run(#{channels => [(edge())#{source => id(<<"a">>)}, (edge())#{active => false}]}),
    [P] = maps:get(best_peers, R),
    ?assertEqual(id(<<"c">>), maps:get(node_id, P)).

aliases_are_optional_test() ->
    R = damage_cln_peer_discovery:run(10000, rpc(#{channels => [edge()]}, #{code => 1502})),
    ?assertEqual(partial, maps:get(discovery_state, R)),
    ?assertEqual(2, length(maps:get(best_peers, R))),
    ?assertMatch([#{source := <<"listnodes">>}], maps:get(issues, R)).

one_rpc_per_method_and_no_mutations_test() ->
    Ref = make_ref(), put(Ref, []),
    R = damage_cln_peer_discovery:run(undefined, fun(Method, Params) ->
        ?assertEqual(#{}, Params),
        put(Ref, [Method | get(Ref)]),
        case Method of
            getinfo -> info();
            listchannels -> #{channels => [edge()]};
            listnodes -> #{nodes => [#{nodeid => id(<<"b">>), alias => <<"Example">>}]}
        end
    end),
    ?assertEqual([listnodes, listchannels, getinfo], erase(Ref)),
    [P | _] = maps:get(best_peers, R),
    ?assertEqual(<<"Example">>, maps:get(alias, P)).

millisatoshi_string_and_binary_keys_test() ->
    E = maps:from_list([{atom_to_binary(K, utf8), V} || {K, V} <- maps:to_list(edge())]),
    R = run(#{<<"channels">> => [E#{<<"amount_msat">> => <<"12000000msat">>}]}),
    [P | _] = maps:get(best_peers, R),
    ?assertEqual(<<"12000000">>, maps:get(network_capacity_msat, P)).

large_amount_does_not_pretend_to_test_peer_acceptance_test() ->
    R = damage_cln_peer_discovery:run(200000, rpc(#{channels => [edge()]}, #{nodes => []})),
    ?assertEqual(2, length(maps:get(best_peers, R))),
    ?assertEqual(200000, maps:get(amount_sats, R)).

json_safe_discovery_response_test() ->
    Report = run(#{channels => [edge()]}),
    Decoded = jsx:decode(jsx:encode(Report), [return_maps]),
    ?assertEqual(true, maps:get(<<"ok">>, Decoded)),
    [Peer | _] = maps:get(<<"best_peers">>, Decoded),
    ?assert(is_binary(maps:get(<<"network_capacity_msat">>, Peer))),
    ?assertEqual(null, maps:get(<<"min_channel_sats">>, Peer)).
