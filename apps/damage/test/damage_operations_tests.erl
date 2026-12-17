-module(damage_operations_tests).
-include_lib("eunit/include/eunit.hrl").

-define(A, <<"wss://nos.lol">>).
-define(B, <<"wss://relay.primal.net">>).
-define(C, <<"wss://relay.damus.io">>).

uri_overlap_test() ->
    Live = fun(U) -> #{url => U, subscribed => true, conn_pid => self()} end,
    A = Live(?A), B = Live(?B), C = Live(?C),
    S = #{health_status => healthy, stopped => false, min_connected_relays => 2,
          connected_relays => [A, B, A, C#{subscribed => false}]},
    Check = fun damage_nwc_relay_policy:check_mint/2,
    ?assertEqual(ok, Check(S, [A, B, C])),
    ?assertEqual({error, insufficient_subscribed_mint_relays}, Check(S, [A, A, C])),
    ?assertEqual({error, no_subscribed_mint_relay}, Check(S, [C])),
    ?assertMatch({error, _}, Check(S#{stopped => true}, [A, B])),
    ?assertMatch({error, _}, Check(S#{health_status => degraded}, [A, B])),
    ?assertMatch({error, _}, Check(maps:remove(min_connected_relays, S), [A, B])),
    {Pid, Ref} = spawn_monitor(fun() -> ok end),
    receive {'DOWN', Ref, process, Pid, _} -> ok end,
    ?assertMatch({error, insufficient_subscribed_mint_relays},
        Check(S#{connected_relays => [A, B#{conn_pid => Pid}]}, [A, B])).

snapshot_redaction_test() ->
    Private = <<"fixture-do-not-export">>,
    A = #{url => ?A, state => subscribed, attempts => 0, sub_id => Private,
          replies => #{queued => 2, accepted => 1, pending => 1, waiting => #{Private => 100}}},
    B = #{url => ?B, state => retrying, attempts => 1, last_failure => Private},
    S = #{min_connected_relays => 2, stopped => false, health_status => healthy,
          relay_health => [A, B], relay_failures => #{?B => Private}, secret => Private},
    L = damage_operations:listener(S),
    ?assertMatch(#{health := degraded, required := 2, subscribed := 1, configured := 2,
                   relays := [#{replies := #{queued := 2, pending := 1}}, #{last_failure := null, replies := null}]}, L),
    ?assertEqual(nomatch, binary:match(term_to_binary(L), Private)),
    ?assertMatch(#{health := healthy, subscribed := 2},
        damage_operations:listener(S#{relay_health => [A, B#{state => subscribed}]})),
    ?assertMatch(#{health := unavailable, subscribed := null}, damage_operations:listener(#{})),
    ?assertMatch(#{health := stopped}, damage_operations:listener(S#{stopped => true})),
    Hist = damage_operations:sample(#{listener => L, metrics => #{available => false},
        observed_at_ms => 123, price => #{price_updated_ms => null}, raw => Private}),
    ?assertMatch(#{relays := [?A], price_updated_ms := null,
                   relay_observations := [#{replies := #{queued := 2}}, _]}, Hist),
    ?assertEqual(nomatch, binary:match(term_to_binary(Hist), Private)),
    Refs = damage_operations:public_references({ok, #{owner => Private, secret => Private}},
        #{registration_tx => Private, unknown => Private}),
    ?assertEqual(nomatch, binary:match(term_to_binary(Refs), Private)),
    ?assertMatch(#{registration_tx := null, owner := null}, Refs).

acceptance_is_configuration_only_test() ->
    P = #{owner => 1, registry_ct => 2, ledger_ct => 3, admin => 4, service_pubkey => 5},
    D = damage_nwc_l402_new:acceptance_digest(P),
    ?assertEqual(legacy, damage_operations:gate(undefined, undefined)),
    ?assertEqual(staged, damage_operations:gate({ok, P}, undefined)),
    ?assertEqual(invalid, damage_operations:gate({ok, #{}}, undefined)),
    ?assertEqual(invalid, damage_operations:gate({ok, P}, {ok, <<"wrong">>})),
    ?assertEqual(acceptance_configured, damage_operations:gate({ok, P}, {ok, D})).

bounded_history_test() ->
    H = lists:foldl(fun damage_operations:retain/2, [], lists:seq(1, 300)),
    ?assertEqual(lists:seq(300, 13, -1), H).

sampler_restart_test() ->
    ?assertEqual(undefined, whereis(damage_operations)),
    {ok, P} = damage_operations:start_link(),
    I = try
        P ! sample,
        {Instance, [_]} = gen_server:call(P, history),
        ?assertEqual(32, byte_size(Instance)),
        {Instance, [_]} = gen_server:call(P, history),
        Instance
    after gen_server:stop(P) end,
    {ok, P2} = damage_operations:start_link(),
    try
        {Other, []} = gen_server:call(P2, history),
        ?assertNotEqual(I, Other)
    after gen_server:stop(P2) end.

%% Use the same handler and (mocked) credential boundaries as production.
%% No node, relay or payment service is needed.
operations_http_test_() -> {timeout, 20, fun http/0}.
http() ->
    Mods = [cowboy_req, damage_access_token, damage_settings_http, damage_operations],
    ok = meck:new(Mods, [non_strict, no_link]),
    try
        ok = meck:expect(cowboy_req, method, fun(R) -> maps:get(method, R, <<"GET">>) end),
        ok = meck:expect(cowboy_req, qs, fun(R) -> maps:get(qs, R, <<>>) end),
        ok = meck:expect(cowboy_req, reply, fun(C, H, B, _) -> {C, H, B} end),
        ok = meck:expect(damage_access_token, get_access_token,
            fun(R) -> maps:get(token, R, {error, missing}) end),
        ok = meck:expect(damage_settings_http, node_admin, fun(R) -> maps:get(admin, R, false) end),
        ok = meck:expect(damage_operations, snapshot, fun() -> #{schema => 1} end),
        Run = fun(R, Code) ->
            {ok, {Code, H, Body}, #{}} = damage_operations_http:init(R, #{}),
            ?assertEqual(<<"private, no-store">>, maps:get(<<"cache-control">>, H)),
            ?assertNot(maps:is_key(<<"www-authenticate">>, H)),
            jsx:decode(Body, [return_maps])
        end,
        Session = #{token => {access_token, <<"fixture">>}},
        Admin = Session#{admin => true},
        Run(#{}, 403),
        Run(Admin#{token => {l402, <<"L402 fixture">>}}, 403),
        Run(Admin#{qs => <<"access_token=fixture">>}, 403),
        Run(Admin#{method => <<"POST">>}, 405),
        ?assertEqual(0, meck:num_calls(damage_settings_http, node_admin, 1)),
        Run(Session, 403),
        ?assertEqual(0, meck:num_calls(damage_operations, snapshot, 0)),
        ?assertEqual(#{<<"schema">> => 1}, Run(Admin, 200)),
        ok = meck:expect(damage_operations, snapshot, fun() -> error(secret_fixture) end),
        ?assertEqual(#{<<"error">> => <<"snapshot_unavailable">>}, Run(Admin, 503))
    after meck:unload(Mods) end.
