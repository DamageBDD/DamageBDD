-module(damage_inventory_native_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_inventory_util,[dec/1,fmt/1,g/2]).

owner() -> <<"ak_11111111111111111111111111111111111111111111111111">>.
other_owner() -> <<"ak_22222222222222222222222222222222222222222222222222">>.
config() ->
    {ok,Raw} = file:read_file(filename:join([code:priv_dir(damage),"inventory","operator.example.json"])),
    C = jsx:decode(Raw,[return_maps]),
    Rs = g(symbols,C), B = maps:get(<<"BTCUSDT">>,Rs),
    Pub = maps:get(pubkey,damage_inventory_test_vectors:get()),
    C#{<<"live">> := true,<<"liveOwners">> := [owner()],<<"autoOwners">> := [owner()],
       <<"nwcPayOwners">> := [owner()],<<"acceptRestFreshness">> := true,
       <<"symbols">> := Rs#{<<"BTCUSDT">> := B#{<<"confirmed">> := true}},
       <<"fundingRoutes">> := #{<<"test">> => #{<<"owner">> => owner(),<<"venue_uid">> => <<"42">>,
          <<"enabled">> => true,<<"chain">> => <<"BTC">>,<<"address">> => <<"bc1q-test-only">>,
          <<"tag">> => <<>>,<<"payee_pubkey">> => Pub,<<"max_btc">> => <<"0.001">>}}}.
policy() -> (damage_inventory_policy:default())#{
    <<"mode">> := <<"gated">>,<<"single_quote">> := <<"25">>,<<"daily_quote">> := <<"100">>,
    <<"lifetime_quote">> := <<"250">>,<<"target_usdt_low">> := <<"10">>,<<"target_usdt">> := <<"20">>,
    <<"funding_single_msat">> := <<"1000000">>,<<"funding_daily_msat">> := <<"3000000">>,
    <<"funding_lifetime_msat">> := <<"5000000">>,<<"fee_reserve_msat">> := <<"1000">>,
    <<"wallet_fee_limit_acknowledged">> := true}.
with_state(F) ->
    _ = application:ensure_all_started(crypto),
    lists:foreach(fun erase/1,[test_active,test_place_count,test_before_place,test_timeout,
        test_order,test_cancel_called,test_deposits,test_nwc_paid]),
    Dir = filename:join("/tmp", "damage-inventory-test-"++binary_to_list(damage_inventory_util:id())),
    {ok,Key} = damage_inventory_store:setup(Dir),
    Store = damage_inventory_store:open(filename:join(Dir,"state.dets"),Key),
    A = (damage_inventory_controller:new_account(owner()))#{policy := policy(),venue_uid := <<"42">>,
        credentials := #{api_key => <<"TEST">>,api_secret => <<"TEST_SECRET">>},nwc_uri := <<"offline-test-wallet">>},
    ok = damage_inventory_store:put(Store,owner(),A),
    S = #{store => Store,config => config(),accounts => #{owner() => A},
        exchange => damage_inventory_test_exchange,nwc => damage_inventory_test_nwc,decoder => damage_inventory_test_invoice},
    try F(A,S) after damage_inventory_store:close(Store),file:del_dir_r(Dir) end.
cmd(Op,I,A,S) ->
    {R,A1} = damage_inventory_controller:command(Op,I,A,S),
    ok = damage_inventory_store:put(maps:get(store,S),maps:get(owner,A1),A1),{R,A1}.
trade_input() -> #{<<"symbol">> => <<"BTCUSDT">>,<<"side">> => <<"SELL">>,
    <<"price">> => <<"50010">>,<<"quantity">> => <<"0.0002">>}.
propose(A,S) -> cmd(<<"propose">>,trade_input(),A,S).
approval(P) -> #{<<"id">> => maps:get(id,P),<<"digest">> => maps:get(digest,P),<<"approve">> => true}.
funding_input() -> #{<<"route_id">> => <<"test">>,<<"invoice">> => <<"offline-test-invoice">>,
    <<"expected_btc">> => <<"0.000004">>,<<"provider_reference">> => <<"offline quote">>}.

amount_roundtrip_test() ->
    lists:foreach(fun(V)->?assertEqual(V,fmt(dec(V))) end,
        [<<"0">>,<<"1">>,<<"0.00000001">>,<<"123456789012345678.123456789012345678">>]).
float_rejected_test() -> ?assertThrow({inventory,invalid_decimal},dec(0.1)).
scientific_amount_rejected_test() -> ?assertThrow({inventory,invalid_decimal},dec(<<"1e-8">>)).
negative_amount_rejected_test() -> ?assertThrow({inventory,invalid_decimal},dec(<<"-1">>)).
rounding_test() ->
    ?assertEqual(3,damage_inventory_util:ceil_div(5,2)),
    ?assertEqual(10,damage_inventory_util:floor_step(19,10)),
    ?assertEqual(20,damage_inventory_util:ceil_step(11,10)).
json_precision_test() ->
    J = damage_inventory_util:decode_exchange(<<"{\"id\":18446744073709551615,\"amount\":0.100000000000000001,\"s\":\"123 \\\"hi\\\"\"}">>),
    ?assertEqual(<<"18446744073709551615">>,g(id,J)),
    ?assertEqual(<<"0.100000000000000001">>,g(amount,J)),?assertEqual(<<"123 \"hi\"">>,g(s,J)).
encrypted_account_test() ->
    K = <<7:256>>,A = #{owner => owner(),api_secret => <<"never-plaintext">>},
    B = damage_inventory_store:seal(K,owner(),A),
    ?assertEqual(nomatch,binary:match(B,<<"never-plaintext">>)),
    ?assertEqual(A,damage_inventory_store:unseal(K,owner(),B)),
    ?assertThrow({inventory,inventory_decryption_failed},damage_inventory_store:unseal(K,other_owner(),B)).
wrong_key_test() ->
    B = damage_inventory_store:seal(<<1:256>>,owner(),#{}),
    ?assertThrow({inventory,inventory_decryption_failed},damage_inventory_store:unseal(<<2:256>>,owner(),B)).
journal_roundtrip_test() -> with_state(fun(A,S)->
    ?assertEqual(A,maps:get(owner(),damage_inventory_store:all(maps:get(store,S)))) end).
operator_defaults_test() ->
    C = config(),?assertEqual(C,damage_inventory_policy:validate_config(C)).
operator_limits_test() ->
    ?assertThrow({inventory,operator_limit_exceeded},damage_inventory_policy:validate((policy())#{<<"single_quote">> := <<"999">>},config())).
identity_injection_test() -> with_state(fun(A,S)->
    ?assertThrow({inventory,unknown_field},cmd(<<"propose">>,(trade_input())#{<<"owner">> => other_owner()},A,S)) end).
credentials_not_returned_test() -> with_state(fun(A,S)->
    Raw = jsx:encode(damage_inventory_controller:view(A,S)),
    ?assertEqual(nomatch,binary:match(Raw,<<"TEST_SECRET">>)),
    ?assertEqual(nomatch,binary:match(Raw,<<"offline-test-wallet">>)) end).
proposal_does_not_trade_test() -> with_state(fun(A,S)->
    {P,_} = propose(A,S),?assertEqual(proposed,maps:get(state,P)),?assertEqual(undefined,get(test_place_count)) end).
exact_approval_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),
    ?assertThrow({inventory,exact_approval_required},cmd(<<"execute">>,(approval(P))#{<<"digest">> := <<"wrong">>},A1,S)),
    ?assertEqual(undefined,get(test_place_count)) end).
live_off_test() -> with_state(fun(A,S)->
    C = maps:get(config,S),S0 = S#{config := C#{<<"live">> := false}},
    {P,A1} = propose(A,S0),?assertThrow({inventory,live_execution_disabled},cmd(<<"execute">>,approval(P),A1,S0)) end).
observe_only_test() -> with_state(fun(A,S)->
    A0 = A#{policy := (policy())#{<<"mode">> := <<"observe">>}},
    {P,A1} = propose(A0,S),?assertThrow({inventory,observe_mode},cmd(<<"execute">>,approval(P),A1,S)) end).
revision_gate_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),A2 = A1#{revision := 100},
    ?assertThrow({inventory,proposal_invalidated},cmd(<<"execute">>,approval(P),A2,S)) end).
pause_gate_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),{_,A2} = cmd(<<"pause">>,#{<<"paused">> => true},A1,S),
    ?assertThrow({inventory,account_halted_or_paused},cmd(<<"execute">>,approval(P),A2,S)) end).
durable_before_submit_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),
    put(test_before_place,fun()->
        Saved = maps:get(owner(),damage_inventory_store:all(maps:get(store,S))),
        PA = maps:get(maps:get(id,P),maps:get(actions,Saved)),
        ?assertEqual(submitting,maps:get(state,PA)),?assertEqual(1,length(maps:get(charges,Saved))) end),
    {Done,_} = cmd(<<"execute">>,approval(P),A1,S),?assertEqual(submitted,maps:get(state,Done)) end).
execution_replay_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),{_,A2} = cmd(<<"execute">>,approval(P),A1,S),
    {_,_} = cmd(<<"execute">>,approval(P),A2,S),?assertEqual(1,get(test_place_count)) end).
unknown_never_retried_test() -> with_state(fun(A,S)->
    put(test_timeout,true),{P,A1} = propose(A,S),{R,A2} = cmd(<<"execute">>,approval(P),A1,S),
    ?assertEqual(unknown,maps:get(state,R)),{_,A3} = cmd(<<"execute">>,approval(P),A2,S),
    ?assertEqual(1,get(test_place_count)),?assertEqual(1,length(maps:get(charges,A3))) end).
unknown_blocks_next_test() -> with_state(fun(A,S)->
    put(test_timeout,true),{P,A1} = propose(A,S),{_,A2} = cmd(<<"execute">>,approval(P),A1,S),
    {Next,A3} = propose(A2,S),
    ?assertThrow({inventory,unresolved_action},cmd(<<"execute">>,approval(Next),A3,S)) end).
not_found_not_failure_test() -> with_state(fun(A,S)->
    put(test_timeout,true),{P,A1} = propose(A,S),{_,A2} = cmd(<<"execute">>,approval(P),A1,S),
    {R,_} = cmd(<<"reconcile">>,#{<<"id">> => maps:get(id,P)},A2,S),?assertEqual(unknown,maps:get(state,R)) end).
cancel_ack_not_confirmation_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),{_,A2} = cmd(<<"execute">>,approval(P),A1,S),
    {R,_} = cmd(<<"cancel">>,#{<<"id">> => maps:get(id,P)},A2,S),
    ?assertEqual(cancel_pending,maps:get(state,R)),?assertEqual(true,get(test_cancel_called)) end).
existing_orders_block_test() -> with_state(fun(A,S)->
    put(test_active,[#{}]),?assertThrow({inventory,symbol_has_existing_orders},propose(A,S)) end).
restart_state_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),Id = maps:get(id,P),Actions = maps:get(actions,A1),Internal = maps:get(Id,Actions),
    Recovered = damage_inventory_controller:recover(A1#{actions := Actions#{Id := Internal#{state := submitting}}}),
    ?assertEqual(unknown,maps:get(state,maps:get(Id,maps:get(actions,Recovered)))) end).
cross_account_action_test() -> with_state(fun(A,S)->
    {P,_} = propose(A,S),B = damage_inventory_controller:new_account(other_owner()),
    ?assertThrow({inventory,action_not_found},cmd(<<"execute">>,approval(P),B,S)) end).
shared_exchange_identity_test() -> with_state(fun(_,S)->
    B = damage_inventory_controller:new_account(other_owner()),
    ?assertThrow({inventory,connection_already_owned},cmd(<<"credentials">>,#{<<"api_key">> => <<"k">>,<<"api_secret">> => <<"s">>},B,S)) end).
funding_always_requires_ack_test() -> with_state(fun(A,S)->
    {P,A1} = cmd(<<"funding">>,funding_input(),A,S),
    ?assertThrow({inventory,external_route_acknowledgement_required},cmd(<<"execute">>,approval(P),A1,S)),
    ?assertEqual(undefined,get(test_nwc_paid)) end).
funding_not_exchange_credit_test() -> with_state(fun(A,S)->
    {P,A1} = cmd(<<"funding">>,funding_input(),A,S),
    {R,A2} = cmd(<<"execute">>,(approval(P))#{<<"acknowledge_external_route">> => true},A1,S),
    ?assertEqual(paid_awaiting_deposit,maps:get(state,R)),
    ?assertEqual(false,maps:get(exchange_credited,maps:get(result,R))),
    ?assertEqual(1,length(damage_inventory_controller:active(A2))) end).
funding_replay_test() -> with_state(fun(A,S)->
    {_,A1} = cmd(<<"funding">>,funding_input(),A,S),
    ?assertThrow({inventory,payment_hash_already_recorded},cmd(<<"funding">>,funding_input(),A1,S)) end).
old_deposit_rejected_test() -> with_state(fun(A,S)->
    put(test_deposits,[#{<<"id">> => <<"old">>}]),
    {P,A1} = cmd(<<"funding">>,funding_input(),A,S),
    {_,A2} = cmd(<<"execute">>,(approval(P))#{<<"acknowledge_external_route">> => true},A1,S),
    ?assertThrow({inventory,preexisting_deposit_not_eligible},cmd(<<"settlement">>,
        #{<<"id">> => maps:get(id,P),<<"tx_id">> => binary:copy(<<"a">>,64),<<"deposit_id">> => <<"old">>},A2,S)) end).
payment_proof_test() ->
    H = damage_inventory_util:hex(crypto:hash(sha256,<<0:256>>)),
    ?assertEqual(<<"100">>,maps:get(fees_paid_msat,damage_inventory_nwc:verify_payment(
        #{<<"preimage">> => binary:copy(<<"0">>,64),<<"fees_paid">> => 100},H))).
missing_payment_fees_fail_closed_test() ->
    H = damage_inventory_util:hex(crypto:hash(sha256,<<0:256>>)),
    ?assertThrow({inventory,invalid_integer},damage_inventory_nwc:verify_payment(#{<<"preimage">> => binary:copy(<<"0">>,64)},H)).

nip44_reference_vector_test() ->
    V = damage_inventory_test_vectors:get(),
    <<_:8,Pub2:32/binary>> = damage_inventory_util:unhex(maps:get(pubkey2,V)),
    ?assertEqual(maps:get(nip44_conversation_key,V),damage_inventory_util:hex(damage_inventory_cipher:conversation_key(<<1:256>>,Pub2))),
    ?assertEqual(<<"native Erlang inventory">>,damage_inventory_cipher:decrypt(nip44,<<1:256>>,Pub2,maps:get(nip44_payload,V))).
nip44_roundtrip_test() -> cipher_roundtrip(nip44).
nip04_roundtrip_test() -> cipher_roundtrip(nip04).
cipher_roundtrip(Mode) ->
    {Pub1,_} = crypto:generate_key(ecdh,secp256k1,<<1:256>>),{Pub2,_} = crypto:generate_key(ecdh,secp256k1,<<2:256>>),
    <<4,X1:32/binary,_/binary>> = Pub1,<<4,X2:32/binary,_/binary>> = Pub2,
    lists:foreach(fun(N)->Plain = binary:copy(<<"x">>,N),
        CT = damage_inventory_cipher:encrypt(Mode,<<1:256>>,X2,Plain),
        ?assertEqual(Plain,damage_inventory_cipher:decrypt(Mode,<<2:256>>,X1,CT)) end,[1,31,32,33,255,256,257,1024]).
nip44_bad_mac_test() ->
    V = damage_inventory_test_vectors:get(),<<_:8,Pub:32/binary>> = damage_inventory_util:unhex(maps:get(pubkey2,V)),
    Data = base64:decode(maps:get(nip44_payload,V)),N = byte_size(Data)-1,<<First:N/binary,Last>> = Data,
    Bad = base64:encode(<<First/binary,(Last bxor 1)>>),
    ?assertThrow({inventory,invalid_nwc_mac},damage_inventory_cipher:decrypt(nip44,<<1:256>>,Pub,Bad)).
bolt11_pinned_signature_test() ->
    V = damage_inventory_test_vectors:get(),R = damage_inventory_bolt11:decode(maps:get(bolt11,V),maps:get(pubkey,V)),
    ?assertEqual(<<"2000000">>,maps:get(amount_msat,R)),?assertEqual(maps:get(payment_hash,V),maps:get(payment_hash,R)).
bolt11_wrong_provider_test() ->
    V = damage_inventory_test_vectors:get(),?assertThrow({inventory,invalid_invoice_signature},
        damage_inventory_bolt11:decode(maps:get(bolt11,V),maps:get(pubkey2,V))).
bolt11_bad_checksum_test() ->
    V = damage_inventory_test_vectors:get(),B = maps:get(bolt11,V),N = byte_size(B)-1,
    <<Prefix:N/binary,Last>> = B,New = case Last of $q -> $p;_ -> $q end,
    ?assertThrow({inventory,invalid_invoice_checksum},damage_inventory_bolt11:decode(<<Prefix/binary,New>>,maps:get(pubkey,V))).

balance_case_and_id_test() ->
    R = damage_inventory_coinstore:balances([
        #{<<"uid">> => <<"18446744073709551615">>,<<"currency">> => <<"btc">>,
          <<"type">> => <<"1">>,<<"balance">> => <<"0.12345678">>}]),
    ?assertEqual(<<"18446744073709551615">>,g(uid,R)),
    ?assertEqual(<<"0.12345678">>,g(available,maps:get(<<"BTC">>,g(balances,R)))).
status_redaction_test() ->
    R = damage_inventory_bridge:format_status(#{state => #{api_secret => <<"SECRET">>},
        message => {credentials,<<"SECRET">>},reason => {failed,<<"SECRET">>},log => [<<"SECRET">>]}),
    ?assertEqual(#{state => redacted,message => redacted,reason => redacted,log => []},R).
second_writer_rejected_test() -> with_state(fun(_,S)->
    Store = maps:get(store,S), Lock = maps:get(lock,Store),
    Path = filename:join(filename:dirname(Lock),"state.dets"),
    Key = filename:join(filename:dirname(Path),"master.key"),
    ?assertThrow({inventory,inventory_writer_lock_exists},damage_inventory_store:open(Path,Key)) end).
unapproved_relay_rejected_test() ->
    %% Strict relay selection without accessing the network.
    V = damage_inventory_test_vectors:get(),<<_:2/binary,Wallet/binary>> = maps:get(pubkey,V),
    URI = <<"nostr+walletconnect://",Wallet/binary,"?relay=wss%3A%2F%2Fexample.invalid&secret=",
            (binary:copy(<<"0">>,63))/binary,"1">>,
    ?assertThrow({inventory,nwc_relay_not_allowed},damage_inventory_nwc:connection(URI,[])).
expired_approval_test() -> with_state(fun(A,S)->
    {P,A1} = propose(A,S),Id = maps:get(id,P),Actions = maps:get(actions,A1),Internal = maps:get(Id,Actions),
    A2 = A1#{actions := Actions#{Id := Internal#{expires_at := 0}}},
    ?assertThrow({inventory,proposal_expired},cmd(<<"execute">>,approval(P),A2,S)) end).
auto_does_not_pay_wallet_test() -> with_state(fun(A,S)->
    A0 = A#{policy := (policy())#{<<"mode">> := <<"auto">>}},
    {_,A1} = cmd(<<"funding">>,funding_input(),A0,S),
    _ = damage_inventory_controller:tick(A1,S),
    ?assertEqual(undefined,get(test_nwc_paid)) end).

coinstore_signature_vector_test() ->
    ?assertEqual(<<"51276c0a85401e6f29b1846ccdaac723667fad2108dc016db2284466d542a356">>,
        damage_inventory_coinstore:sign(<<"fixture-secret">>,1700000000000,<<"symbol=BTCUSDT">>)).
mainnet_wallet_info_test() ->
    R = #{<<"network">> => <<"mainnet">>,<<"methods">> => [<<"get_balance">>,<<"pay_invoice">>,<<"lookup_invoice">>]},
    ?assertEqual(<<"mainnet">>,maps:get(network,damage_inventory_nwc:validate_info(R,<<"unused">>))).
non_mainnet_wallet_info_test() ->
    lists:foreach(fun(Net)->
        ?assertThrow({inventory,nwc_mainnet_required},damage_inventory_nwc:validate_info(
            #{<<"network">> => Net,<<"methods">> => []},<<"unused">>))
    end,[<<"testnet">>,<<"signet">>,<<"regtest">>]).
legacy_wallet_not_implicitly_mainnet_test() ->
    Old = application:get_env(damage,inventory_nwc_legacy_mainnet_pubkeys),
    application:set_env(damage,inventory_nwc_legacy_mainnet_pubkeys,[]),
    try ?assertThrow({inventory,nwc_mainnet_required},damage_inventory_nwc:validate_info(
        #{<<"network">> => <<"bitcoin">>,<<"methods">> => []},<<"nostr+walletconnect://example">>))
    after case Old of undefined -> application:unset_env(damage,inventory_nwc_legacy_mainnet_pubkeys);
            {ok,V} -> application:set_env(damage,inventory_nwc_legacy_mainnet_pubkeys,V) end end.
signed_nwc_event_test() ->
    E = damage_inventory_nwc:sign_event(<<1:256>>,23194,[[<<"p">>,binary:copy(<<"0">>,64)]],<<"fixture">>),
    ?assertEqual(true,damage_inventory_nwc:verify_event(E)),
    ?assertEqual(false,damage_inventory_nwc:verify_event(E#{content := <<"tampered">>})).
signed_event_wrong_signature_test() ->
    E = damage_inventory_nwc:sign_event(<<1:256>>,23194,[],<<"fixture">>),
    ?assertEqual(false,damage_inventory_nwc:verify_event(E#{sig := <<"00">>})).
daily_budget_not_released_test() ->
    A = #{charges => [#{unit => quote,amount => dec(<<"10">>),day => damage_inventory_util:day()}]},
    ?assertThrow({inventory,daily_budget_exceeded},damage_inventory_policy:budget(A,quote,dec(<<"1">>),dec(<<"10">>),dec(<<"100">>))).
maker_symbol_protected_test() -> with_state(fun(A,S)->
    A1 = A#{policy := (policy())#{<<"symbols">> := [<<"BTCUSDT">>,<<"DAMAGEUSDT">>]}},
    C = maps:get(config,S),Rs = g(symbols,C),DR = maps:get(<<"DAMAGEUSDT">>,Rs),
    S1 = S#{config := C#{<<"symbols">> := Rs#{<<"DAMAGEUSDT">> := DR#{<<"confirmed">> := true}}}},
    ?assertThrow({inventory,managed_maker_owns_symbol},cmd(<<"propose">>,
        (trade_input())#{<<"symbol">> := <<"DAMAGEUSDT">>},A1,S1)) end).
