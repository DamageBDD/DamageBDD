%% Local transaction and signature tests. There is no chain or wallet backend.
-module(damage_ae_external_spend_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("damage.hrl").

-define(PRICE, 1000000000).
-define(HEIGHT, 1234567).
-define(GAS, 120000).
-define(HITS, 420000000).
-define(HASH, <<"th_local_test_hash">>).

account(Pub) -> aeser_api_encoder:encode(account_pubkey, Pub).
feature() -> binary:copy(<<"a">>, 64).
quote() -> binary:copy(<<"b">>, 64).
node_id() -> account(<<2:256>>).
intent(Caller) -> damage_ae:wallet_spend_data(Caller, node_id(), ?HITS, feature(), quote()).

tx(Spend) -> tx(Spend, ?GAS, ?PRICE, ?HEIGHT + 10).
tx(Spend, Gas, Price, TTL) ->
    %% Independently fit the fee to the serialized bytes.
    Encode = fun(Fee) ->
        {ok, Tx} = damage_ae:wallet_spend_call(Spend, 1, {Gas, Price, Fee}, TTL),
        Tx
    end,
    {transaction, Raw} = aeser_api_encoder:decode(Encode(damage_ae:min_fee())),
    Fee = damage_ae_gas:tx_fee(contract_call_tx, Raw, Price) * damage_ae:fee_multiplier(),
    Encode(Fee).

matches(Spend, Tx) ->
    damage_ae:wallet_spend_matches(Spend, Tx, 1, ?HEIGHT, ?PRICE).

spend_wire_format_test() ->
    Spend = intent(account(<<1:256>>)),
    Tx = tx(Spend),
    #{caller_id := Caller, contract_id := Contract, amount := 0, abi_version := 3,
      nonce := 1, ttl := TTL, call_data := Data} = vanillae:decode_contract_call(Tx),
    ?assertEqual(<<1:256>>, aeser_id:specialize(Caller, account)),
    ?assertEqual(list_to_binary(?DAMAGE_TOKEN_CONTRACT),
                 aeser_api_encoder:encode(contract_pubkey, aeser_id:specialize(Contract, contract))),
    ?assertEqual(?HEIGHT + 10, TTL),
    ?assertEqual({ok, [{address, <<2:256>>}, ?HITS, feature(), quote()]},
                 aeb_fate_abi:decode_calldata("spend", Data)),
    %% Fixed FATE prefix and 64-byte string framing used by the independent client.
    ?assertEqual(<<16#2b,16#11,16#975bccdc:32,16#4b,16#9f,0,16#a0,2:256,
                   16#6f,16#84,(?HITS - 64):32,1,0,(feature())/binary,1,0,(quote())/binary>>, Data),
    ?assert(matches(Spend, Tx)).

external_signer_is_bound_to_the_inner_network_and_bytes_test() ->
    {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
    Spend = intent(account(Pub)),
    Tx = tx(Spend),
    {transaction, Bin} = aeser_api_encoder:decode(Tx),
    Network = <<"ae_uat">>,
    Sign = fun(M) -> crypto:sign(eddsa, none, M, [Priv, ed25519]) end,
    Sig = Sign(<<Network/binary, "-inner_tx", Bin/binary>>),
    Verify = fun(S, T, Signature, Net) -> damage_ae:wallet_spend_signature(S, T, Signature, Net) end,
    ?assert(Verify(Spend, Tx, Sig, Network)),
    ?assertNot(Verify(Spend, Tx, Sign(<<Network/binary, Bin/binary>>), Network)),
    ?assertNot(Verify(Spend, Tx, Sig, <<"ae_mainnet">>)),
    ?assertNot(Verify(intent(account(<<4:256>>)), Tx, Sig, Network)),
    ?assertNot(Verify(Spend, tx(Spend, ?GAS, ?PRICE, ?HEIGHT + 9), Sig, Network)),
    ?assertNot(Verify(Spend, Tx, <<1:256>>, Network)),
    ?assertNot(Verify(Spend, <<"tx_bad">>, Sig, Network)).

quote_and_fee_policy_test() ->
    C = account(<<1:256>>),
    Spend = intent(C),
    Tx = tx(Spend),
    ?assertNot(damage_ae:wallet_spend_matches(Spend, Tx, 2, ?HEIGHT, ?PRICE)),
    ?assertNot(damage_ae:wallet_spend_matches(Spend, Tx, 1, ?HEIGHT + 10, ?PRICE)),
    ?assertNot(matches(Spend, tx(Spend, ?GAS, ?PRICE, ?HEIGHT + 11))),
    ?assertNot(matches(Spend, tx(Spend, ?GAS, ?PRICE, 0))),
    ?assertNot(matches(Spend, tx(Spend, ?GAS, ?PRICE + 1, ?HEIGHT + 10))),
    ?assertNot(matches(Spend, tx(Spend, ?GAS, ?PRICE - 1, ?HEIGHT + 10))),
    ?assertNot(matches(Spend, tx(Spend, 6000001, ?PRICE, ?HEIGHT + 10))),
    {ok, BadFee} = damage_ae:wallet_spend_call(Spend, 1, {?GAS, ?PRICE, 1}, ?HEIGHT + 10),
    ?assertNot(matches(Spend, BadFee)),
    Other = account(<<3:256>>),
    lists:foreach(fun(S) -> ?assertNot(matches(S, Tx)) end, [
        intent(Other),
        damage_ae:wallet_spend_data(C, Other, ?HITS, feature(), quote()),
        damage_ae:wallet_spend_data(C, node_id(), ?HITS + 1, feature(), quote()),
        damage_ae:wallet_spend_data(C, node_id(), ?HITS, quote(), quote()),
        damage_ae:wallet_spend_data(C, node_id(), ?HITS, feature(), feature())
    ]),
    #{fee := Fee, call_data := CallData} = vanillae:decode_contract_call(Tx),
    lists:foreach(fun({Contract, Amount, Data}) ->
        {ok, Wrong} = vanillae:contract_call_with_ttl(
            C, 1, ?GAS, ?PRICE, Fee, Amount, Contract, Data, ?HEIGHT + 10
        ),
        ?assertNot(matches(Spend, Wrong))
    end, [
        {aeser_api_encoder:encode(contract_pubkey, <<5:256>>), 0, CallData},
        {?DAMAGE_TOKEN_CONTRACT, 1, CallData},
        {?DAMAGE_TOKEN_CONTRACT, 0, <<"something else">>}
    ]).

invalid_inputs_cannot_reach_sponsor_test() ->
    C = account(<<1:256>>),
    Checkpoint = fun(_) -> self() ! checkpoint, ok end,
    lists:foreach(fun({Caller, Cost, Feature, Quote}) ->
        Args = [Caller, node_id(), Cost, Feature, Quote],
        ?assertMatch({error, _}, apply(damage_ae, prepare_wallet_spend, Args)),
        ?assertMatch({not_submitted, _}, apply(damage_ae, submit_wallet_spend,
                                               Args ++ [<<"tx_bad">>, <<>>, Checkpoint]))
    end, [
        {node_id(), 10, feature(), quote()}, {C, 0, feature(), quote()},
        {C, -1, feature(), quote()}, {C, 0.1, feature(), quote()},
        {C, 10, binary:copy(<<"A">>, 64), quote()}, {C, 10, feature(), <<"bad">>}
    ]),
    receive checkpoint -> ?assert(false) after 0 -> ok end.

receipt() ->
    #{"caller_id" => binary_to_list(account(<<1:256>>)), "caller_nonce" => 1,
      "contract_id" => ?DAMAGE_TOKEN_CONTRACT, "height" => 1234568,
      "return_type" => "ok", "return_value" => {}}.

receipt_requires_correct_call_and_outcome_test() ->
    Check = fun(Call) ->
        damage_ae:wallet_spend_result(account(<<1:256>>), 1, {confirmed, ?HASH, Call})
    end,
    ?assertEqual({confirmed, ?HASH}, Check(receipt())),
    ?assertEqual({confirmed, ?HASH}, Check((receipt())#{
        "caller_id" => account(<<1:256>>), "contract_id" => list_to_binary(?DAMAGE_TOKEN_CONTRACT)
    })),
    ?assertEqual({rejected, ?HASH}, Check((receipt())#{"return_type" => "revert"})),
    ?assertEqual({rejected, ?HASH}, Check((receipt())#{"return_type" => <<"error">>})),
    lists:foreach(fun({Key, Value}) ->
        ?assertMatch({uncertain, ?HASH, _}, Check((receipt())#{Key => Value}))
    end, [{"height", 0}, {"caller_nonce", 2}, {"contract_id", <<"ct_other">>},
          {"caller_id", node_id()}, {"return_value", unexpected}, {"return_type", unknown}]).

checkpoint_precedes_single_submission_test() ->
    Mark = fun(H) -> self() ! {checkpoint, H}, ok end,
    Post = fun(T) -> self() ! {post, T}, {ok, #{tx_hash => ?HASH}} end,
    Wait = fun(H) -> self() ! {observe, H}, receipt() end,
    lists:foreach(fun(Refuse) ->
        ?assertEqual({not_submitted, checkpoint_failed},
                     damage_ae:wallet_spend_post(<<"tx_mock">>, ?HASH, Refuse, Post, Wait))
    end, [fun(_) -> error end, fun(_) -> error(interrupted) end]),
    ?assertMatch({confirmed, ?HASH, _},
                 damage_ae:wallet_spend_post(<<"tx_mock">>, ?HASH, Mark, Post, Wait)),
    Read = fun() ->
        receive
            {Kind, _} = Msg when Kind =:= checkpoint; Kind =:= post; Kind =:= observe -> Msg
        after 0 -> empty
        end
    end,
    ?assertEqual([{checkpoint, ?HASH}, {post, <<"tx_mock">>}, {observe, ?HASH}, empty],
                 [Read(), Read(), Read(), Read()]),
    ?assertMatch({uncertain, ?HASH, _},
                 damage_ae:wallet_spend_post(<<"tx_mock">>, ?HASH, Mark, Post, fun(_) -> timeout end)),
    ?assertEqual([{checkpoint, ?HASH}, {post, <<"tx_mock">>}, empty], [Read(), Read(), Read()]).

%% Exercise the public API with a brand-new account, a real Ed25519 caller
%% and payer, real FATE/RLP and a simulated node. No funded account is used.
sponsored_first_call_test() ->
    Mods = [secrets, vanillae_man, damage_ae_node_pool, damage_balance_cache],
    ok = meck:new(Mods, [non_strict, no_link]),
    try
        {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
        Caller = account(Pub),
        #{public := Payer, secret := Secret} = enacl:sign_keypair(),
        Node = account(Payer),
        mock_node(Caller, Node, Secret),
        {ok, Tx} = damage_ae:prepare_wallet_spend(Caller, Node, ?HITS, feature(), quote()),
        {transaction, Raw} = aeser_api_encoder:decode(Tx),
        Sig = crypto:sign(eddsa, none, <<"ae_uat-inner_tx", Raw/binary>>, [Priv, ed25519]),
        Send = fun() ->
            damage_ae:submit_wallet_spend(Caller, Node, ?HITS, feature(), quote(), Tx, Sig,
                fun(H) -> put(checkpoint_hash, H), ok end)
        end,
        %% The token balance may change after the quote. A fresh dry-run
        %% rejection must not checkpoint or sign a payer transaction.
        put(preflight, <<"revert">>),
        ?assertMatch({not_submitted, _}, Send()),
        ?assertEqual(0, meck:num_calls(secrets, node_keypair, 0)),
        ?assertEqual(undefined, get(checkpoint_hash)),
        ?assertEqual(undefined, get(posted)),
        erase(preflight),
        {confirmed, Hash} = Send(),
        ?assertEqual(Hash, get(checkpoint_hash)),
        [Signed] = get(posted),
        ?assertEqual(Hash, damage_ae:tracked_tx_hash(Signed)),
        {transaction, Outer} = aeser_api_encoder:decode(Signed),
        {signed_tx, 1, [[PayerSig], Wrapper]} = aeser_chain_objects:deserialize_type_and_vsn(Outer),
        ?assert(crypto:verify(eddsa, none, <<"ae_uat", Wrapper/binary>>, PayerSig, [Payer, ed25519])),
        {paying_for_tx, 1, [<<1, Payer:32/binary>>, <<8>>, _, Inner]} =
            aeser_chain_objects:deserialize_type_and_vsn(Wrapper),
        ?assertEqual({signed_tx, 1, [[Sig], Raw]}, aeser_chain_objects:deserialize_type_and_vsn(Inner)),
        ?assert(meck:validate(Mods))
    after
        erase(preflight), erase(checkpoint_hash), erase(posted),
        meck:unload(Mods)
    end.

mock_node(Caller, Node, Secret) ->
    Pool = damage_ae_node_pool,
    Header = #{height => ?HEIGHT, hash => <<"kh_fixture">>},
    Absent = #{reason => <<"Account not found">>},
    NewPath = "v3/accounts/" ++ binary_to_list(Caller),
    NodePath = "v3/accounts/" ++ binary_to_list(Node),
    ok = meck:expect(secrets, node_wallet_address, fun() -> {ok, Node} end),
    ok = meck:expect(secrets, node_keypair, fun() -> #{public_key => Node, private_key => Secret} end),
    ok = meck:expect(vanillae_man, network_id, fun() -> "ae_uat" end),
    ok = meck:expect(damage_balance_cache, invalidate, fun(_) -> ok end),
    ok = meck:expect(Pool, checkout, fun() -> {ok, #{conn_pid => self(), node_id => wallet_test}} end),
    ok = meck:expect(Pool, get_json_cached, fun
        (_, top_header, _, _, _) -> {ok, #{status => 200, json => Header}};
        (_, recent_gas_prices, _, _, _) -> {error, unavailable}
    end),
    ok = meck:expect(Pool, get_json, fun
        (_, "v3/headers/top", _) -> {ok, #{status => 200, json => Header}};
        (_, _, _) -> {ok, #{status => 404, json => Absent}}
    end),
    ok = meck:expect(Pool, get, fun(_, Path, _) ->
        case Path of
            NewPath -> {ok, #{status => 404, body => jsx:encode(Absent)}};
            NodePath -> {ok, #{status => 200, node => #{}, body => jsx:encode(#{nonce => 7})}};
            "v3/transactions/" ++ _ ->
                Call = #{caller_id => Caller, contract_id => list_to_binary(?DAMAGE_TOKEN_CONTRACT),
                    caller_nonce => 1, height => ?HEIGHT + 1, gas_price => ?PRICE, gas_used => 1300,
                    log => [], return_type => <<"ok">>,
                    return_value => aeser_api_encoder:encode(contract_bytearray, <<16#3f>>)},
                {ok, #{status => 200, body => jsx:encode(#{call_info => Call})}}
        end
    end),
    ok = meck:expect(Pool, post_json, fun
        (_, "v3/dry-run", #{accounts := [#{pub_key := Who, amount := Funds}]}, _)
            when Who =:= Caller, Funds > 0 ->
            Type = case get(preflight) of undefined -> <<"ok">>; Value -> Value end,
            Data = #{results => [#{result => ok, call_obj => #{gas_used => 1300, return_type => Type}}]},
            {ok, #{status => 200, body => jsx:encode(Data), node => #{}}};
        (_, "v3/transactions", #{tx := Signed}, _) ->
            Hash = damage_ae:tracked_tx_hash(Signed),
            Hash = get(checkpoint_hash),
            Previous = case get(posted) of undefined -> []; List -> List end,
            put(posted, [Signed | Previous]),
            {ok, #{status => 200, body => jsx:encode(#{tx_hash => Hash}), headers => [], node => #{}}}
    end).
