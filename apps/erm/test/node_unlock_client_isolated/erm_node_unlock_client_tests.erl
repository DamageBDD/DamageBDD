-module(erm_node_unlock_client_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.

bridge_states_test() ->
    lists:foreach(fun(State) ->
        put(bridge_reply, {ok, #{<<"state">> => atom_to_binary(State)}}),
        ?assertEqual({ok, State}, erm_node_unlock_client:status()),
        ?assertEqual(node_unlock_status, erase(bridge_request))
    end, [uninitialized, locked, unlocked]).

unlock_requires_confirmation_test() ->
    Password = <<"  a test passphrase  ">>,
    lists:foreach(fun({Reply, Expected}) ->
        put(bridge_reply, Reply),
        ?assertEqual(Expected, erm_node_unlock_client:unlock(Password)),
        ?assertEqual({node_unlock, Password}, erase(bridge_request))
    end, [{{ok, #{<<"state">> => <<"locked">>}}, {error, invalid_response}},
          {{ok, #{}}, {error, invalid_response}},
          {{error, uninitialized}, {error, not_initialized}},
          {{error, invalid_password}, {error, invalid_password}},
          {{error, {unexpected, Password}}, {error, unavailable}},
          {{error, invalid_credential}, {error, unauthorized}},
          {{error, untrusted_socket}, {error, invalid_config}},
          {{ok, #{<<"state">> => <<"unlocked">>}}, ok}]).

empty_password_stays_local_test() ->
    ?assertEqual({error, password_required}, erm_node_unlock_client:unlock(<<>>)),
    ?assertEqual(undefined, get(bridge_request)),
    ?assertEqual(undefined, get(embedded_request)).

standalone_grant_failure_never_falls_back_test() ->
    with_server_name(damage_sup, fun() ->
        with_server_name(erm_user_sup, fun() ->
            put(bridge_reply, {error, forbidden}),
            put(embedded_reply, ok),
            ?assertEqual({error, forbidden}, erm_node_unlock_client:unlock(<<"fixture">>)),
            ?assertEqual({node_unlock, <<"fixture">>}, erase(bridge_request)),
            ?assertEqual(undefined, get(embedded_request))
        end)
    end).

embedded_damage_test() ->
    with_server_name(damage_sup, fun() ->
        put(embedded_reply, {ok, locked}),
        ?assertEqual({ok, locked}, erm_node_unlock_client:status()),
        ?assertEqual(status, erase(embedded_request)),
        put(embedded_reply, ok),
        ?assertEqual(ok, erm_node_unlock_client:unlock(<<"fixture">>)),
        ?assertEqual({unlock, <<"fixture">>}, erase(embedded_request)),
        ?assertEqual(undefined, get(bridge_request))
    end).

with_server_name(Name, Fun) ->
    Pid = spawn(fun() -> receive stop -> ok end end),
    true = register(Name, Pid),
    try Fun()
    after unregister(Name), Pid ! stop
    end.
-endif.
