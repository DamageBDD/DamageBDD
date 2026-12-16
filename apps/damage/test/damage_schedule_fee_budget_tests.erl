-module(damage_schedule_fee_budget_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ADDRESS, "ak_UhKiqnN7AeHZpCT29ow1xV6W6QDtx1H3ypiqKkrKCVLAAvqob").
-define(ACCOUNT, <<?ADDRESS>>).
-define(ACCOUNT_PATH, "v3/accounts/" ?ADDRESS).
-define(PRICE, 335724000000).
-define(GAS, 58139).

preferred_fee_fits_test() ->
    with_fixture(fun() ->
        Required = 124285024800000000 + ?GAS * ?PRICE,
        set_balance(Required),
        {ok, Tx} = prepare(),
        ?assertEqual({19088, ?GAS, ?PRICE, 124285024800000000}, fields(Tx)),
        ?assertEqual(255, byte_size(tx_bytes(Tx))),
        ?assertEqual(1, nonce_lookups())
    end).

fallback_fits_exactly_after_reserialization_test() ->
    with_fixture(fun() ->
        %% Dropping one fee byte also removes 20 units of static fee gas.
        Fee = (180000 + 20 * 254) * ?PRICE,
        set_balance(Fee + ?GAS * ?PRICE),
        {ok, Tx} = prepare(),
        ?assertEqual(254, byte_size(tx_bytes(Tx))),
        ?assertEqual({19088, ?GAS, ?PRICE, Fee}, fields(Tx)),
        ?assertEqual(1, nonce_lookups())
    end).

underfunded_custodial_call_stops_before_submission_test() ->
    with_fixture(fun() ->
        Fee = (180000 + 20 * 254) * ?PRICE,
        Required = Fee + ?GAS * ?PRICE,
        lists:foreach(fun(Balance) ->
            set_balance(Balance),
            ?assertEqual({error, {insufficient_ae_fee_balance, #{
                balance => Balance, required => Required, shortfall => Required - Balance
            }}}, custodial_call())
        end, [94549, Fee, Required - 1]),
        ?assertEqual(0, meck:num_calls(damage_ae_node_pool, post_json, '_'))
    end).

ambiguous_post_submits_only_the_affordable_bytes_once_test() ->
    with_fixture(fun() ->
        Fee = (180000 + 20 * 254) * ?PRICE,
        set_balance(Fee + ?GAS * ?PRICE),
        meck:expect(vanillae, network_id, fun() -> "ae_fee_budget_test" end),
        meck:expect(damage_ae_node_pool, post_json,
            fun(_, "v3/transactions", _, _) -> {error, timeout} end),
        KeyPair = test_keypair(),
        {ok, Tx} = prepare(),
        Sig = damage_ae:make_transaction_signature_base58(maps:get(private_key, KeyPair), Tx),
        Signed = damage_ae:attach_signature_base58(Tx, Sig),
        ?assertEqual({error, {tx_post_node_unavailable, {error, timeout}}},
            custodial_call(KeyPair)),
        ?assertEqual(1, meck:num_calls(damage_ae_node_pool, post_json, '_')),
        ?assert(meck:called(damage_ae_node_pool, post_json,
            ['_', "v3/transactions", #{tx => Signed}, '_']))
    end).

funded_custodial_call_confirms_test() ->
    with_fixture(fun() ->
        Fee = (180000 + 20 * 254) * ?PRICE,
        set_balance(Fee + ?GAS * ?PRICE),
        meck:expect(vanillae, network_id, fun() -> "ae_fee_budget_test" end),
        meck:expect(vanillae, decode_bytearray_fate, fun("cb_test") -> {ok, true} end),
        meck:expect(damage_ae_node_pool, post_json, fun(_, "v3/transactions", _, _) ->
            {ok, #{status => 200, headers => [], node => #{}, body => <<"{\"tx_hash\":\"th_fixture\"}">>}}
        end),
        meck:expect(damage_ae_node_pool, get, fun
            (_, ?ACCOUNT_PATH, _) -> nonce_reply();
            (_, "v3/transactions/th_fixture/info", _) ->
                Call = #{caller_id => ?ACCOUNT, caller_nonce => 19088, contract_id => <<"ct_vault">>,
                    gas_price => ?PRICE, gas_used => 8139, height => 10000, log => [],
                    return_type => <<"ok">>, return_value => <<"cb_test">>},
                {ok, #{status => 200, body => jsx:encode(#{call_info => Call})}}
        end),
        ?assertMatch(#{"height" := 10000, "return_type" := "ok"}, custodial_call()),
        ?assertEqual(1, meck:num_calls(damage_ae_node_pool, post_json, '_'))
    end).

balance_lookup_failure_stops_before_submission_test() ->
    with_fixture(fun() ->
        lists:foreach(fun(Reply) ->
            set_account_reply(Reply),
            ?assertEqual({error, ae_fee_balance_unavailable}, custodial_call())
        end, [
            {error, timeout},
            {ok, #{status => 200, json => #{}}},
            {ok, #{status => 200, json => #{balance => -1}}},
            {ok, #{status => 503, json => #{balance => 1000000000000000000}}}
        ]),
        ?assertEqual(0, meck:num_calls(damage_ae_node_pool, post_json, '_'))
    end).

prepare() ->
    damage_ae:contract_call_prepare_with_fee_budget(
        #{public_key => ?ACCOUNT}, <<"ct_vault">>, "schedule_v2.aes", "create_schedule", []
    ).

test_keypair() ->
    #{secret := Private} = enacl:sign_seed_keypair(<<7:256>>),
    #{public_key => ?ACCOUNT, private_key => Private}.

custodial_call() ->
    custodial_call(test_keypair()).

custodial_call(KeyPair) ->
    damage_ae:contract_call_with_fee_budget(
        KeyPair,
        <<"ct_vault">>, "schedule_v2.aes", "create_schedule", []
    ).

set_balance(Balance) ->
    set_account_reply({ok, #{status => 200, json => #{balance => Balance, nonce => 19087}}}).

set_account_reply(Reply) ->
    meck:expect(damage_ae_node_pool, get_json, fun(_, ?ACCOUNT_PATH, _) ->
        Reply
    end).

nonce_lookups() ->
    meck:num_calls(damage_ae_node_pool, get, ['_', ?ACCOUNT_PATH, '_']).

%% Exercise the production price selection, nonce allocator and fixed-point fee
%% builder using the contract call wire format and a fixed-size calldata fixture.
tx_bytes(Tx) ->
    {transaction, Bytes} = aeser_api_encoder:decode(Tx),
    Bytes.

fields(Tx) ->
    Map = maps:from_list(aeser_chain_objects:deserialize(contract_call_tx, 1, template(), tx_bytes(Tx))),
    {maps:get(nonce, Map), maps:get(gas, Map), maps:get(gas_price, Map), maps:get(fee, Map)}.

template() ->
    [{caller_id, id}, {nonce, int}, {contract_id, id}, {abi_version, int}, {fee, int},
     {ttl, int}, {amount, int}, {gas, int}, {gas_price, int}, {call_data, binary}].

serialize_call(?ACCOUNT, Nonce, Gas, Price, Fee, 0, aaci, <<"ct_vault">>, "create_schedule", []) ->
    {account_pubkey, Public} = aeser_api_encoder:decode(?ACCOUNT),
    Values = [{caller_id, aeser_id:create(account, Public)}, {nonce, Nonce},
              {contract_id, aeser_id:create(contract, <<0:256>>)}, {abi_version, 3}, {fee, Fee},
              {ttl, 0}, {amount, 0}, {gas, Gas}, {gas_price, Price},
              {call_data, binary:copy(<<1>>, 157)}],
    Bytes = aeser_chain_objects:serialize(contract_call_tx, 1, template(), Values),
    {ok, aeser_api_encoder:encode(transaction, Bytes)}.

with_fixture(Test) ->
    Settings = [
        {ae_nonce_strategy, chain}, {ae_dynamic_gas_price, true},
        {ae_contract_gas_estimation, false}, {ae_contract_call_gas_limit, ?GAS},
        {ae_gas_price_multiplier, 4}, {ae_fee_multiplier, 2}
    ],
    Old = [{Key, application:get_env(damage, Key)} || {Key, _} <- Settings],
    try
        lists:foreach(fun({Key, Val}) -> application:set_env(damage, Key, Val) end, Settings),
        with_mocks([vanillae, damage_ae_node_pool], fun() ->
            mock_node(),
            meck:expect(vanillae, min_fee, fun() -> 20000000000000 end),
            meck:expect(vanillae, min_gas_price, fun() -> 1000000000 end),
            meck:expect(vanillae, prepare_contract, fun(_) -> {ok, aaci} end),
            meck:expect(vanillae, contract_call, fun serialize_call/10),
            Test()
        end)
    after
        lists:foreach(fun
            ({Key, undefined}) -> application:unset_env(damage, Key);
            ({Key, {ok, Val}}) -> application:set_env(damage, Key, Val)
        end, Old)
    end.

mock_node() ->
    meck:expect(damage_ae_node_pool, checkout, fun() -> {ok, #{conn_pid => self()}} end),
    meck:expect(damage_ae_node_pool, get, fun(_, ?ACCOUNT_PATH, _) -> nonce_reply() end),
    meck:expect(damage_ae_node_pool, get_json_cached,
        fun(_, recent_gas_prices, "v3/recent-gas-prices", _, _) ->
            {ok, #{status => 200, node => #{}, json => [
                #{min_gas_price => 83100000000, utilization => 71}
            ]}}
        end).

nonce_reply() ->
    {ok, #{status => 200, node => #{}, body => <<"{\"nonce\":19087}">>}}.

with_mocks([], Run) ->
    Run();
with_mocks([Module | Rest], Run) ->
    ok = meck:new(Module, [non_strict]),
    try with_mocks(Rest, Run)
    after meck:unload(Module)
    end.
