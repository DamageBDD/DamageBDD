%% Isolated, explicitly accepted L402 registrations only. No provisioning,
%% no use of the ordinary owner pointer and no change to global signing mode.
-module(damage_nwc_l402_new).
-license("Apache-2.0").
-export([acceptance_digest/1, prepare/3, redeem/3, staged_check/1]).

-define(NAME, <<"nwc_ledger_l402_v1">>).

%% Operational interlock, not an attestation. Setting the pins alone must
%% never expose a challenge. Acceptance has to match the exact deployment.
acceptance_digest(Pins) ->
    binary:encode_hex(digest({nwc_ledger_l402_v1, Pins})).

digest(Term) -> crypto:hash(sha256, term_to_binary(Term, [deterministic])).

%% Run the same unsigned registration checks while the public gate is closed.
%% Neither an order nor a keypair ever leaves this diagnostic.
staged_check(Params) ->
    protected(staged, fun() ->
        Pins = staged_pins(),
        {Client, _} = checked(client_generation, fun fresh_client/0),
        {_, _, _, _, Ceiling} = check_ledger(Pins, #{}, Params, Client),
        Pins = staged_pins(),
        {ok, #{state => staged, usable => false, registry_name => ?NAME,
               ledger_ct => maps:get(ledger_ct, Pins), registration_simulated => true,
               simulated_max_fee_aettos => Ceiling}}
    end).

staged_pins() ->
    need(application:get_env(damage, nwc_l402_new_wallets_acceptance) =:= undefined,
         acceptance_already_configured),
    case application:get_env(damage, nwc_l402_new_wallets) of
        {ok, Pins} when is_map(Pins), map_size(Pins) =:= 5 ->
            global_mode(), Pins;
        _ -> throw({stop, invalid_new_wallet_pins})
    end.

prepare(Pins, Json, Params) ->
    protected(fun() ->
        accepted(Pins),
        {Client, _} = fresh_client(),
        {Order, _, _, _} = preflight(Pins, Json, Params, Client),
        {ok, Order}
    end).

redeem(#{action := mint, authenticated := true, auth_type := l402, public_key := Owner,
         nwc_l402_order := Order,
         l402 := #{paid := true, scope := <<"/mint">>, uses_left := 0,
                   nwc_l402_order := Order}}, Json, Params) ->
    protected(fun() ->
        {ok, #{owner := Owner, ledger_ct := Ct, service_pubkey := Wallet} = Pins} =
            application:get_env(damage, nwc_l402_new_wallets),
        accepted(Pins),
        {Client, Secret} = fresh_client(),
        {Current, KeyPair, Relays, Policy} = preflight(Pins, Json, Params, Client),
        need(Current =:= Order, mint_order_changed),
        register(Pins, KeyPair, Client, Policy, Relays),
        {ok, #{owner => Owner, ledger_ct => Ct, client_pubkey => Client,
               wallet_pubkey => Wallet, secret_hex => Secret, relays => Relays,
               ledger_mode => <<"server_signed">>}}
    end);
redeem(_, _, _) -> {error, mint_authentication_required}.

%% Only a fixed step name can cross the operator diagnostic boundary.
%% In particular never log exceptions, stack arguments or response bodies.
checked(Step, Fun) ->
    try Fun()
    catch
        throw:{stop, Reason} when is_atom(Reason) -> throw({stop, Reason});
        _:_ -> throw({check_failed, Step})
    end.

protected(Fun) -> protected(public, Fun).

protected(Context, Fun) ->
    %% Keys, errors from external services and exception args must never
    %% appear in a client response or reach the generic mint error logger.
    try Fun()
    catch
        throw:{stop, Reason} when is_atom(Reason) -> {error, Reason};
        throw:{check_failed, Step} when Context =:= staged, is_atom(Step) ->
            {error, {new_wallet_check_failed, Step}};
        _:_ -> {error, new_wallet_check_failed}
    end.

need(true, _) -> ok;
need(false, Why) -> throw({stop, Why}).

accepted(Pins) ->
    need(is_map(Pins) andalso map_size(Pins) =:= 5, invalid_new_wallet_pins),
    need(application:get_env(damage, nwc_l402_new_wallets) =:= {ok, Pins}
         andalso application:get_env(damage, nwc_l402_new_wallets_acceptance)
                    =:= {ok, acceptance_digest(Pins)}, new_wallet_acceptance_required),
    global_mode().

global_mode() ->
    need(damage_nwc_registry_safety:mode(application:get_env(damage, nwc_ledger_mode, undefined))
         =:= operator_signed andalso
         application:get_env(damage, nwc_registry_auto_initialize, false) =:= false,
         incompatible_global_nwc_settings).

fresh_client() ->
    Secret = crypto:strong_rand_bytes(32),
    {ok, <<Pub:32/binary>>} = nostrlib_schnorr:new_publickey(Secret),
    Client = binary:encode_hex(Pub, lowercase),
    need(secrets:retrieve_secret(damage_nwc_session_index:secret_key(Client)) =:= [],
         new_wallet_index_unavailable),
    {Client, binary:encode_hex(Secret, lowercase)}.

preflight(Pins, Json, Params, Client) ->
    {Order, KeyPair, Relays, Policy, _} = check_ledger(Pins, Json, Params, Client),
    accepted(Pins),
    {Order, KeyPair, Relays, Policy}.

check_ledger(#{owner := Owner, registry_ct := Parent, ledger_ct := Ct,
            admin := Admin, service_pubkey := Wallet} = Pins, Json, Params, Client) ->
    Policy = policy(Json),
    checked(settlement_listener, fun() ->
        need(damage_l402:subscription_ready() =:= true, settlement_listener_unavailable)
    end),
    Relays = checked(wallet_identity, fun() ->
        {Wallet, Rs} = Params(Json),
        Rs
    end),
    checked(nwc_listener, fun() -> live_listener(Wallet, Relays) end),
    need(Owner =/= Admin andalso Parent =/= Ct, invalid_new_wallet_pins),
    checked(network, fun() ->
        <<"ae_mainnet">> = damage_utils:to_bin(vanillae:network_id())
    end),
    checked(node_registry, fun() ->
        {ok, Active} = damage_node_registry:resolve_contract_id(),
        Active = damage_node_registry:contract_id()
    end),
    checked(execution_account, fun() -> {ok, Owner} = damage_auth:l402_execution_account() end),
    checked(account_registry, fun() ->
        {ok, Parent} = damage_node_registry:get_registry_ct_from_node_registry(Owner)
    end),
    checked(ledger_binding, fun() ->
        {ok, Ct} = damage_nwc_registry_safety:read_contract(Owner, Parent, ?NAME)
    end),
    %% This profile is deliberately unavailable if a legacy default appears.
    checked(default_mapping, fun() ->
        {error, absent} = damage_nwc_registry_safety:read_contract(Owner, Parent, <<"nwc_ledger">>)
    end),
    KeyPair = checked(node_signer, fun() ->
        #{public_key := Pub} = KP = secrets:node_keypair(),
        Admin = damage_utils:to_bin(Pub),
        ok = damage_ae_wallet:validate_keypair(KP),
        KP
    end),
    checked(ledger_admin, fun() ->
        Reply = damage_nwc_http:ledger_call_user_dry(Admin, Ct, "admin", []),
        ok = damage_nwc_registry_safety:check_ledger_admin(Admin, Reply)
    end),
    %% The contract's register() overwrites an existing policy. Refuse any
    %% non-default policy and any historical credits or debits.
    checked(client_policy, fun() ->
        {true, 0, 0, 0, 0} = read(Admin, Ct, "policy_of", Client)
    end),
    checked(client_totals, fun() ->
        {0, 0, 0} = read(Admin, Ct, "client_totals", Client)
    end),
    Ceiling = check_registration_funds(Admin, Ct, args(Client, Policy)),
    {digest({?NAME, Pins, Json, Relays}), KeyPair, Relays, Policy, Ceiling}.

live_listener(Wallet, Relays) ->
    true = is_binary(Wallet) andalso byte_size(Wallet) =:= 64,
    32 = byte_size(binary:decode_hex(Wallet)),
    #{service_pubkey := Wallet, stopped := false, health_status := healthy,
      connected_relays := Connected} = damage_nwc_listener:state_summary(),
    Issued = [Url || #{url := Url} <- Relays],
    need(lists:any(fun
        (#{url := Url, subscribed := true, conn_pid := Pid}) when is_pid(Pid) ->
            is_process_alive(Pid) andalso lists:member(Url, Issued);
        (_) -> false
    end, Connected), no_subscribed_mint_relay).

policy(Json) ->
    %% No client-directed ledger, owner, key, mode or unbounded limit.
    S = [<<"max_single_sat">>, <<"max_single_sats">>],
    T = [<<"max_total_sat">>, <<"max_total_sats">>],
    H = [<<"expires_height">>, <<"expires_at_height">>],
    Allowed = S ++ T ++ H ++ [<<"relay">>, <<"relays">>],
    need(maps:without(Allowed, Json) =:= #{}, invalid_new_wallet_parameters),
    Single = limit(S, Json, 10000),
    Total = limit(T, Json, 100000),
    Height = limit(H, Json, 0),
    need(Single > 0 andalso Single =< 10000 andalso Total >= Single
         andalso Total =< 100000 andalso Height >= 0, invalid_new_wallet_limits),
    case Height of
        0 -> ok;
        _ ->
            {ok, #{status := 200, json := Header}} =
                damage_ae_node_pool:get_json("v3/headers/top", 30000),
            Top = field(height, Header),
            need(is_integer(Top) andalso Top > 0 andalso Height > Top, invalid_new_wallet_expiry)
    end,
    {Single*1000, Total*1000, Height}.

limit(Keys, Json, Default) ->
    case [maps:get(K, Json) || K <- Keys, maps:is_key(K, Json)] of
        [] -> Default;
        [I] when is_integer(I) -> I;
        _ -> throw({stop, invalid_new_wallet_parameters})
    end.

args(Client, {Single, Total, Height}) ->
    [binary_to_list(Client), integer_to_list(Single), integer_to_list(Total),
     integer_to_list(Height)].

read(Admin, Ct, Method, Client) ->
    #{"return_type" := "ok", "return_value" := Value} =
        damage_nwc_http:ledger_call_user_dry(Admin, Ct, Method, [binary_to_list(Client)]),
    Value.

%% Protected dry-run may give the caller a synthetic balance. Also require
%% the real node account to cover the full fee and execution ceiling.
check_registration_funds(Admin, Ct, Args) ->
    {ok, Tx} = checked(registration_preview, fun() ->
        {ok, _} = damage_ae:contract_call_prepare_checked(#{public_key => Admin},
            binary_to_list(Ct), damage_nwc_http:ledger_src_path(), "register", Args)
    end),
    [Nonce, Fee, 0, Gas, Price] = checked(transaction_fields, fun() ->
        {transaction, Bin} = aeser_api_encoder:decode(Tx),
        {account_pubkey, AK} = aeser_api_encoder:decode(Admin),
        {contract_pubkey, CT} = aeser_api_encoder:decode(Ct),
        [<<43>>, <<1>>, <<1, AK:32/binary>>, N, <<5, CT:32/binary>>, <<3>>,
         F, _, A, G, P, _] = aeser_rlp:decode(Bin),
        [_, _, 0, _, _] = [binary:decode_unsigned(B) || B <- [N,F,A,G,P]]
    end),
    Info = checked(fee_account, fun() ->
        Account = damage_ae:get_ae_balance(Admin),
        Admin = damage_utils:to_bin(field(id, Account)),
        Account
    end),
    Balance = field(balance, Info),
    need(Fee > 0 andalso Gas > 0 andalso Price > 0 andalso Nonce > 0
         andalso field(nonce, Info) =:= Nonce - 1 andalso is_integer(Balance)
         andalso Balance >= Fee + Gas*Price, registration_funds_or_nonce_unavailable),
    Fee + Gas*Price.

field(K, M) ->
    maps:get(K, M, maps:get(atom_to_binary(K), M, maps:get(atom_to_list(K), M, undefined))).

register(#{owner := Owner, ledger_ct := Ct, admin := Admin, service_pubkey := Wallet} = Pins,
         KeyPair, Client, {Single, Total, Height} = Policy, Relays) ->
    %% Use the exact verified signer, never reselect a signer on this path.
    %% No retries. An inconclusive outcome must not release a wallet URI.
    try
        {ok, #{status := confirmed, tx_hash := Hash}} =
            damage_ae:contract_call_tracked(KeyPair, binary_to_list(Ct),
                damage_nwc_http:ledger_src_path(), "register", args(Client, Policy)),
        {tx_hash, <<_:256>>} = aeser_api_encoder:decode(damage_utils:to_bin(Hash)),
        InfoPath = "v3/transactions/" ++ binary_to_list(damage_utils:to_bin(Hash)) ++ "/info",
        {ok, #{status := 200, json := Envelope}} = damage_ae_node_pool:get_json(InfoPath, 30000),
        Call = field(call_info, Envelope),
        Ct = damage_utils:to_bin(field(contract_id, Call)),
        Admin = damage_utils:to_bin(field(caller_id, Call)),
        <<"ok">> = damage_utils:to_bin(field(return_type, Call)),
        {contract_bytearray, <<255>>} =
            aeser_api_encoder:decode(damage_utils:to_bin(field(return_value, Call))),
        H = field(height, Call),
        true = is_integer(H) andalso H > 0,
        {false, Single, Total, 0, Height} = read(Admin, Ct, "policy_of", Client),
        accepted(Pins),
        live_listener(Wallet, Relays),
        Meta = #{wallet_pubkey => Wallet, relays => Relays, created_at => erlang:system_time(second),
                 policy => #{revoked => false, max_single_msat => Single,
                             max_total_msat => Total, expires_height => Height}},
        ok = damage_nwc_session_index:insert_new(Client, Owner, Ct, Meta)
    catch
        _:_ -> throw({stop, registration_requires_reconciliation})
    end.
