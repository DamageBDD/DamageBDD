%% Run on a standalone test VM, no application supervision tree or real wallet.
-module(damage_nwc_l402_new_tests).
-include_lib("eunit/include/eunit.hrl").

-define(REL, <<"wss://nos.lol">>).
-define(S, #{action => mint}).
-define(NEW, <<"nwc_ledger_l402_v1">>).

gates_and_routing_test_() -> {timeout, 60, fun() -> isolated(fun exercise/1) end}.

staged_diagnostics_test_() -> {timeout, 60, fun() -> isolated(fun stage/1) end}.

stage(Tab) ->
    Check = fun damage_nwc_http:l402_staged_mint_check/0,
    ?assertEqual({error, invalid_new_wallet_pins}, Check()),
    P = pins(),
    ok = application:set_env(damage, nwc_l402_new_wallets, P),
    ?assertEqual({ok, #{state => staged, usable => false, registry_name => ?NEW,
                       ledger_ct => ct(3), registration_simulated => true,
                       simulated_max_fee_aettos => 2}}, Check()),
    ?assertEqual(undefined, application:get_env(damage, nwc_l402_new_wallets_acceptance)),
    ?assertMatch({error, #{usable := false, reason := new_wallet_acceptance_required}},
                 damage_nwc_http:l402_mint_readiness()),
    no_invoice(#{}, 503),
    %% The console may identify a stage but must not echo a dependency
    %% exception, a payload, the affected identity, or an unsigned transaction.
    Fail = fun(Step) -> {error, {new_wallet_check_failed, Step}} end,
    Sensitive = <<"private-fixture-must-never-be-printed">>,
    lists:foreach(fun({K, V, Expected}) ->
        ets:insert(Tab, {K, V}),
        ?assertEqual(Expected, Check()),
        ets:delete(Tab, K)
    end, [{owner, ak(7), Fail(account_registry)},
          {ledger, ct(9), Fail(ledger_binding)},
          {admin, ak(7), Fail(ledger_admin)},
          {default, ct(8), Fail(default_mapping)},
          {listener, hex(8), Fail(nwc_listener)},
          {health, degraded, Fail(nwc_listener)},
          {subscribed, false, {error, no_subscribed_mint_relay}},
          {required, 2, {error, insufficient_subscribed_mint_relays}},
          {store_error, true, {error, new_wallet_index_unavailable}},
          {prior_policy, Sensitive, Fail(client_policy)},
          {totals, Sensitive, Fail(client_totals)},
          {preview, {error, Sensitive}, Fail(registration_preview)},
          {preview, {ok, Sensitive}, Fail(transaction_fields)},
          {account, {error, Sensitive}, Fail(fee_account)},
          {funds, 0, {error, registration_funds_or_nonce_unavailable}}]),
    ?assertEqual(Fail(wallet_identity),
        damage_nwc_l402_new:staged_check(fun(_) -> error(Sensitive) end)),
    ok = application:set_env(damage, nwc_registry_auto_initialize, true),
    ?assertEqual({error, incompatible_global_nwc_settings}, Check()),
    ok = application:set_env(damage, nwc_registry_auto_initialize, false),
    accept(P),
    ?assertEqual({error, acceptance_already_configured}, Check()),
    %% The HTTP response must keep the generic reason for the same fault.
    ets:insert(Tab, {preview, {error, Sensitive}}),
    ?assertMatch({error, #{reason := new_wallet_check_failed, usable := false}},
        damage_nwc_http:l402_mint_readiness()),
    no_invoice(#{}, 503),
    ?assertEqual(0, meck:num_calls(damage_ae, contract_call_tracked, 5)),
    ?assertEqual(0, meck:num_calls(damage_ae, contract_deploy_for, 3)),
    ?assertEqual(0, meck:num_calls(damage_cln, create_invoice, 4)),
    ?assertEqual(0, meck:num_calls(secrets, encrypt_insert_new, 2)).

ak(N) -> aeser_api_encoder:encode(account_pubkey, <<N:256>>).
ct(N) -> aeser_api_encoder:encode(contract_pubkey, <<N:256>>).
hex(N) -> binary:encode_hex(<<N:256>>, lowercase).
pins() -> #{owner => ak(1), registry_ct => ct(2), ledger_ct => ct(3),
            admin => ak(4), service_pubkey => hex(5)}.
accept(Pins) ->
    application:set_env(damage, nwc_l402_new_wallets_acceptance,
                        damage_nwc_l402_new:acceptance_digest(Pins)).
auth(Req) -> damage_nwc_http:is_authorized(Req, ?S).
no_invoice(Req, Code) ->
    Before = meck:num_calls(damage_cln, create_invoice, 4),
    {stop, #{status := Code, headers := Headers, response := Body}, _} = auth(Req),
    ?assertEqual(false, maps:is_key(<<"www-authenticate">>, Headers)),
    ?assertEqual(false, maps:get(<<"usable">>, Body)),
    ?assertEqual(Before, meck:num_calls(damage_cln, create_invoice, 4)).

exercise(Tab) ->
    P = pins(),
    ?assertMatch({error, #{reason := registration_disabled_in_operator_mode}},
                 damage_nwc_http:l402_mint_readiness()),
    ok = application:set_env(damage, nwc_l402_new_wallets, P),
    no_invoice(#{}, 503),
    accept(P),
    ?assertEqual(ok, damage_nwc_http:l402_mint_readiness()),
    ?assertEqual({error, {ledger_absent, ct(2)}}, damage_nwc_http:resolve_user_ledger_ct(ak(1))),
    %% Preflight failures cannot consume payment or mutate any session.
    lists:foreach(fun({Key, Value}) ->
        true = ets:insert(Tab, {Key, Value}),
        no_invoice(#{}, 503),
        true = ets:delete(Tab, Key)
    end, [{owner, ak(8)}, {parent, ct(8)}, {ledger, ct(9)}, {default, ct(8)},
          {admin, ak(7)}, {listener, hex(7)}, {subscribed, false}, {required, 2},
          {funds, 0}, {prior_policy, {false, 1, 2, 0, 0}}, {store_error, true}]),
    no_invoice(#{body => <<"{\"max_single_sat\":0}">>}, 503),
    no_invoice(#{body => <<"{\"ledger_ct\":\"other\"}">>}, 503),
    ?assertEqual(0, meck:num_calls(damage_ae, contract_call_tracked, 5)),
    ?assertEqual(0, meck:num_calls(secrets, encrypt_insert_new, 2)),
    {stop, #{status := 402, nwc_l402_order := Order}, _} = auth(#{}),
    [{Mac, #{uses_left := 1}}] = ets:tab2list(damage_l402_tokens),
    Hash = binary:encode_hex(crypto:hash(sha256, <<6:256>>), lowercase),
    damage_l402 ! {cln_event, invoice_paid, #{payment_hash => Hash, amount_msat => 1000}},
    {ok, #{paid := true}} = damage_l402:get_meta(Mac),
    Header = <<"L402 ", Mac/binary, ":", (hex(6))/binary>>,
    Req = #{auth => Header},
    ?assertEqual({error, wrong_mint_order}, damage_l402:verify_authorization(Header, #{})),
    no_invoice(Req#{body => <<"{\"max_total_sat\":20000}">>}, 401),
    ets:insert(Tab, {listener, hex(8)}),
    no_invoice(Req, 503),
    ets:delete(Tab, listener),
    {ok, #{uses_left := 1}} = damage_l402:get_meta(Mac),
    {true, R, #{nwc_l402_order := Order} = State} = auth(Req),
    no_invoice(Req, 401),
    ?assertEqual(1, meck:num_calls(damage_cln, create_invoice, 4)),
    %% Revalidation after proof consumption. Direct calls model state drift
    %% inside one request, not additional authorized payments.
    Reject = fun(S) ->
        ?assertMatch({stop, #{status := 503, response := #{<<"usable">> := false}}, _},
                     damage_nwc_http:from_json(R, S)),
        ?assertEqual(0, meck:num_calls(damage_ae, contract_call_tracked, 5))
    end,
    Reject(State#{public_key => ak(7)}),
    Reject(State#{auth_type => browser_session}),
    ets:insert(Tab, {ledger, ct(7)}),
    Reject(State),
    ets:delete(Tab, ledger),
    ets:insert(Tab, {listener, hex(8)}),
    Reject(State),
    ets:delete(Tab, listener),
    OldKey = damage_nwc_session_index:secret_key(hex(10)),
    Old = term_to_binary(#{client_pubkey => hex(10), owner => ak(1), ledger_ct => ct(9)}),
    ets:insert(Tab, {OldKey, Old}),
    ets:insert(Tab, {client, <<10:256>>}),
    Reject(State),
    ets:delete(Tab, client),
    {stop, #{status := 200, response := Body, headers := Headers}, _} =
        damage_nwc_http:from_json(R, State),
    ?assertEqual(<<"no-store">>, maps:get(<<"cache-control">>, Headers)),
    ?assertEqual(<<"server_signed">>, maps:get(<<"ledger_mode">>, Body)),
    ?assertEqual(ct(3), maps:get(<<"ledger_ct">>, Body)),
    ?assertEqual(hex(5), maps:get(<<"wallet_pubkey">>, Body)),
    ?assertEqual({ok, operator_signed}, application:get_env(damage, nwc_ledger_mode)),
    ?assertEqual(1, meck:num_calls(damage_ae, contract_call_tracked, 5)),
    ?assertEqual(1, meck:num_calls(secrets, encrypt_insert_new, 2)),
    ?assertEqual([{OldKey, Old}], ets:lookup(Tab, OldKey)),
    {ok, New} = damage_nwc_session_index:get(maps:get(<<"client_pubkey">>, Body)),
    ?assertEqual(ct(3), maps:get(ledger_ct, New)),
    ?assertEqual({error, key_exists},
        damage_nwc_session_index:insert_new(hex(10), ak(1), ct(3), #{})),
    ?assertEqual([{OldKey, Old}], ets:lookup(Tab, OldKey)),
    ?assertEqual(0, meck:num_calls(damage_ae, contract_deploy_for, 3)),
    ?assertEqual(0, meck:num_calls(secrets, encrypt_store, 2)).

isolated(Test) ->
    ?assertEqual(undefined, whereis(damage_l402)),
    [?assertEqual(undefined, ets:info(T)) || T <- [damage_l402_tokens, damage_l402_by_hash,
                                                   damage_l402_by_inv]],
    Mods = [damage_access_token, damage_cln, datestring, damage_nostr, damage_nwc_listener,
            damage_node_registry, damage_ae, damage_ae_node_pool, damage_ae_wallet, cowboy_req, secrets,
            identity_server, steps_utils, nostrlib_schnorr, vanillae, damage_metrics, price_feed],
    Env = [{nwc_ledger_mode, operator_signed}, {nwc_registry_auto_initialize, false},
           {l402_account, ak(1)}, {nwc_relays, [?REL]}, {l402_price_msat, 1000},
           {l402_invoice_expiry, 600}, {l402_uses, 3}],
    Saved = [{K, application:get_env(damage, K)} || K <-
        [nwc_l402_new_wallets, nwc_l402_new_wallets_acceptance | [K || {K, _} <- Env]]],
    Tab = ets:new(fixture, [public, set]),
    ok = meck:new(Mods, [non_strict, no_link]),
    try
        [application:unset_env(damage, K) || {K, _} <- Saved],
        [application:set_env(damage, K, V) || {K, V} <- Env],
        mocks(Tab),
        {ok, Pid} = damage_l402:start_link(),
        try Test(Tab) after gen_server:stop(Pid) end,
        [?assert(meck:validate(M)) || M <- Mods]
    after
        meck:unload(Mods),
        ets:delete(Tab),
        [case V of undefined -> application:unset_env(damage, K);
                   {ok, Val} -> application:set_env(damage, K, Val) end || {K, V} <- Saved]
    end.

mocks(Tab) ->
    G = fun(K, D) -> ets:lookup_element(Tab, K, 2, D) end,
    X = fun(M, F, Fun) -> ok = meck:expect(M, F, Fun) end,
    X(damage_access_token, get_access_token, fun
        (#{auth := Header}) -> {l402, Header};
        (_) -> {error, missing}
    end),
    X(identity_server, get_account, fun(_) -> notfound end),
    X(steps_utils, is_admin, fun(_) -> false end),
    X(cowboy_req, peer, fun(_) -> {{127,0,0,1}, 50000} end),
    X(cowboy_req, header, fun(_, R) -> maps:get(auth, R, undefined) end),
    X(cowboy_req, header, fun(_, _, D) -> D end),
    X(cowboy_req, parse_header, fun(_, _) -> {<<"application">>, <<"json">>, []} end),
    X(cowboy_req, read_body, fun(R) -> {ok, maps:get(body, R, <<"{}">>), R} end),
    X(cowboy_req, reply, fun(S, H, B, R) ->
        R#{status => S, headers => H, response => jsx:decode(B, [return_maps])}
    end),
    X(damage_cln, register_listener, fun(invoice_paid) -> true end),
    X(damage_cln, create_invoice, fun(1000, _, 600, _) ->
        #{bolt11 => <<"lnbc1fixture">>, payment_hash => binary:encode_hex(
              crypto:hash(sha256, <<6:256>>), lowercase)}
    end),
    X(datestring, format, fun(_, _) -> {ok, "20261216000000"} end),
    X(price_feed, sats_to_damage, fun(_) -> 0 end),
    X(damage_metrics, l402_challenged, fun(_) -> ok end),
    X(damage_metrics, l402_paid, fun(_) -> ok end),
    X(damage_metrics, l402_redeemed, fun() -> ok end),
    X(damage_nostr, normalize_relays, fun(_) -> [#{url => ?REL}] end),
    X(damage_nostr, nsec_to_npub, fun(fake_nsec) -> {hex(5), ignored} end),
    X(nostrlib_schnorr, new_publickey, fun(S) -> {ok, G(client, crypto:hash(sha256, S))} end),
    X(damage_nwc_listener, state_summary, fun() ->
        #{service_pubkey => G(listener, hex(5)), stopped => false, health_status => G(health, healthy),
          min_connected_relays => G(required, 1),
          connected_relays => [#{url => ?REL, subscribed => G(subscribed, true), conn_pid => self()}]}
    end),
    X(secrets, ready, fun() -> true end),
    X(secrets, node_keypair, fun() -> #{public_key => ak(4), private_key => fake} end),
    X(secrets, retrieve_secret, fun(K) ->
        case G(store_error, false) of true -> {error, unavailable}; false -> ets:lookup(Tab, K) end
    end),
    X(secrets, retrieve_decrypt, fun
        (damage_nostr_nsec) -> {ok, fake_nsec};
        (K) -> {ok, G(K, <<>>)}
    end),
    X(secrets, encrypt_insert_new, fun(K, V) ->
        case ets:insert_new(Tab, {K,V}) of true -> ok; false -> {error, key_exists} end
    end),
    X(vanillae, network_id, fun() -> "ae_mainnet" end),
    X(damage_node_registry, contract_id, fun() -> ct(6) end),
    X(damage_node_registry, resolve_contract_id, fun() -> {ok, ct(6)} end),
    X(damage_node_registry, get_registry_ct_from_node_registry, fun(A) ->
        case A =:= G(owner, ak(1)) of true -> {ok, G(parent, ct(2))}; false -> {error, absent} end
    end),
    X(damage_ae_wallet, validate_keypair, fun(_) -> ok end),
    X(damage_ae, contract_path, fun(damage, File) -> File end),
    X(damage_ae, contract_call_dry, fun(_, _, _, Method, _) ->
        Val = case Method of
            "get_all_contracts" ->
                D = case G(default, undefined) of undefined -> #{}; V -> #{<<"nwc_ledger">> => V} end,
                D#{?NEW => G(ledger, ct(3))};
            "admin" -> G(admin, ak(4));
            "policy_of" -> G(prior_policy, {true,0,0,0,0});
            "client_totals" -> G(totals, {0,0,0})
        end,
        #{"return_type" => "ok", "return_value" => Val}
    end),
    X(damage_ae, contract_call_prepare_checked, fun(_, _, _, "register", _) ->
        B = aeser_rlp:encode([<<43>>, <<1>>, <<1,4:256>>, <<1>>, <<5,3:256>>,
                              <<3>>, <<1>>, <<0>>, <<0>>, <<1>>, <<1>>, <<42>>]),
        G(preview, {ok, aeser_api_encoder:encode(transaction, B)})
    end),
    X(damage_ae, get_ae_balance, fun(A) ->
        G(account, #{id => A, balance => G(funds, 10), nonce => 0})
    end),
    X(damage_ae, contract_call_tracked, fun(#{public_key := A}, Ct, _, "register", [_,S,T,H]) ->
        true = A =:= ak(4) andalso list_to_binary(Ct) =:= ct(3),
        ets:insert(Tab, {prior_policy, {false, list_to_integer(S), list_to_integer(T), 0,
                                        list_to_integer(H)}}),
        {ok, #{status => confirmed, tx_hash => aeser_api_encoder:encode(tx_hash, <<99:256>>)}}
    end),
    X(damage_ae_node_pool, get_json, fun("v3/transactions/" ++ _, 30000) ->
        {ok, #{status => 200, json => #{call_info =>
             #{return_type => <<"ok">>, return_value => <<"cb_/8CwV/U=">>,
               contract_id => ct(3), caller_id => ak(4), height => 100}}}}
    end).
