-module(damage_account_exchange_tests).
-include_lib("eunit/include/eunit.hrl").

owner() -> <<"ak_11111111111111111111111111111111111111111111111111">>.
other() -> <<"ak_22222222222222222222222222222222222222222222222222">>.
account() -> damage_inventory_controller:new_account(owner()).
state() -> #{accounts => #{}, exchange => damage_inventory_test_exchange,
             config => #{<<"live">> => false, <<"liveOwners">> => [],
                         <<"autoOwners">> => [], <<"makerSymbols">> => [<<"DAMAGEUSDT">>]}}.
input() -> #{<<"api_key">> => <<"FIXTURE_KEY">>, <<"api_secret">> => <<"FIXTURE_SECRET_DO_NOT_RETURN">>,
             <<"permissions_acknowledged">> => true}.
connect(A,S) -> damage_inventory_controller:command(<<"exchange_connect">>,input(),A,S).

missing_connection_is_not_node_credentials_test() ->
    {V,A} = damage_inventory_controller:command(<<"exchange_connection_status">>,#{},account(),state()),
    ?assertEqual(false,maps:get(connected,V)),
    ?assertEqual(account(),A),
    ?assertEqual(false,maps:get(node_treasury_access,V)).

connect_pauses_and_pins_identity_test() ->
    {V,A} = connect(account(),state()),
    ?assertEqual(true,maps:get(connected,V)),
    ?assertEqual(true,maps:get(paused,A)),
    ?assertEqual(<<"42">>,maps:get(venue_uid,A)),
    ?assertEqual(damage_inventory_policy:default(),maps:get(policy,A)),
    ?assertEqual(false,maps:get(permissions_verified,V)),
    ?assertEqual(null,maps:get(nwc_uri,A)).

rotation_cannot_resume_existing_auto_policy_test() ->
    erase(test_place_count),
    A0 = (account())#{policy := (damage_inventory_policy:default())#{<<"mode">> := <<"auto">>},
                      venue_uid := <<"42">>},
    {_,A} = connect(A0,state()),
    ?assertEqual(true,maps:get(paused,A)),
    ?assertEqual(undefined,get(test_place_count)).

status_never_returns_secrets_test() ->
    {V,A} = connect(account(),state()),
    {Read,_} = damage_inventory_controller:command(<<"exchange_connection_status">>,#{},A,state()),
    ?assertEqual(nomatch,binary:match(term_to_binary({V,Read,maps:get(audit,A)}),<<"FIXTURE_SECRET_DO_NOT_RETURN">>)).

owner_injection_rejected_test() ->
    ?assertThrow({inventory,unknown_field},damage_inventory_controller:command(
        <<"exchange_connect">>,(input())#{<<"owner">> => other()},account(),state())).
nwc_injection_rejected_test() ->
    ?assertThrow({inventory,unknown_field},damage_inventory_controller:command(
        <<"exchange_connect">>,(input())#{<<"nwc_uri">> => <<"secret">>},account(),state())).
acknowledgement_required_test() ->
    ?assertThrow({inventory,permissions_acknowledgement_required},damage_inventory_controller:command(
        <<"exchange_connect">>,(input())#{<<"permissions_acknowledged">> := false},account(),state())).
account_pin_conflict_test() ->
    ?assertThrow({inventory,exchange_account_change_forbidden},connect((account())#{venue_uid := <<"99">>},state())).
duplicate_exchange_uid_test() ->
    Other = (damage_inventory_controller:new_account(other()))#{venue_uid := <<"42">>},
    ?assertThrow({inventory,connection_already_owned},connect(account(),(state())#{accounts := #{other() => Other}})).

unresolved_actions_block_key_changes_test() ->
    A = (account())#{actions := #{<<"old">> => #{state => unknown}}},
    ?assertThrow({inventory,unresolved_action},connect(A,state())),
    ?assertThrow({inventory,unresolved_action},damage_inventory_controller:command(<<"exchange_disconnect">>,#{},A,state())).
disconnect_keeps_uid_pin_test() ->
    {_,A} = connect(account(),state()),
    {V,D} = damage_inventory_controller:command(<<"exchange_disconnect">>,#{},A,state()),
    ?assertEqual(false,maps:get(connected,V)),
    ?assertEqual(null,maps:get(credentials,D)),
    ?assertEqual(<<"42">>,maps:get(venue_uid,D)),
    ?assertEqual(true,maps:get(paused,D)).

schema_allowlist_test() ->
    ?assertEqual({ok,input()},damage_account_exchange_http:decode(connect,input())),
    ?assertMatch({error,_},damage_account_exchange_http:decode(connect,(input())#{<<"owner">> => other()})),
    ?assertMatch({error,_},damage_account_exchange_http:decode(connect,(input())#{<<"api_secret">> := <<"x y">>})),
    ?assertMatch({error,_},damage_account_exchange_http:decode(connect,(input())#{<<"api_key">> := <<>>})),
    ?assertMatch({error,_},damage_account_exchange_http:decode(connect,(input())#{<<"permissions_acknowledged">> := <<"true">>})),
    ?assertEqual({ok,#{}},damage_account_exchange_http:decode(disconnect,#{})),
    ?assertMatch({error,_},damage_account_exchange_http:decode(disconnect,#{<<"owner">>=>other()})).

public_response_allowlist_test() ->
    {ok,V} = damage_account_exchange_http:public_result(#{owner=>owner(),connected=>true,
        api_secret=><<"DO_NOT_RETURN">>,credentials=>#{},private_key=><<"DO_NOT_RETURN">>,
        scope=>account_connection}),
    ?assertEqual([connected,owner,scope],lists:sort(maps:keys(V))),
    ?assertEqual(error,damage_account_exchange_http:public_result(#{connected=>true})).

owner_from_server_auth_only_test() ->
    ?assertEqual({ok,owner()},damage_account_exchange_http:account_from_auth(
        {ok,#{authenticated=>true,public_key=>owner(),node_admin=>false}})),
    ?assertEqual(error,damage_account_exchange_http:account_from_auth(
        {ok,#{authenticated=>false,public_key=>owner()}})),
    ?assertEqual(error,damage_account_exchange_http:account_from_auth({anonymous,#{}})).

wallet_session_scope_remains_narrow_test() ->
    ?assert(damage_wallet_policy:allowed(<<"GET">>,<<"/api/account/exchanges/coinstore/status">>,wallet)),
    ?assert(damage_wallet_policy:allowed(<<"POST">>,<<"/api/account/exchanges/coinstore/connect">>,wallet)),
    ?assert(damage_wallet_policy:allowed(<<"POST">>,<<"/api/account/exchanges/coinstore/disconnect">>,wallet)),
    lists:foreach(fun(Path)->
        ?assertNot(damage_wallet_policy:allowed(<<"POST">>,Path,wallet))
    end,[<<"/api/admin/mm/allocation/confirm">>,<<"/api/inventory/execute">>,
         <<"/api/account/exchanges/coinstore/execute">>,<<"/api/account/exchanges/coinstore/status">>]),
    ?assertNot(damage_wallet_policy:allowed(<<"GET">>,<<"/api/admin/mm/allocation/status">>,wallet)).
