-module(damage_nwc_http).
-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-export([init/2]).
-export([content_types_accepted/2, content_types_provided/2]).
-export([from_json/2, to_json/2, allowed_methods/2, is_authorized/2]).
-export([trails/0]).
-export([resolve_user_ledger_ct/1, l402_mint_readiness/0, with_l402_mint_ready/3]).
-export([l402_staged_mint_check/0]).
-export([ledger_src_path/0]).
-export([ledger_call_user_dry/4]).
-export([ledger_call_user/4]).
-export([ledger_call_admin/3]).
-export([credit_settled_topup/5]).
-export([ledger_events/2, ledger_events/3]).
-export([
    plan_user_ledger/1,
    initialize_user_ledger/1,
    migrate_user_ledger/1,
    migrate_user_ledger/2,
    upsert_registry_contract/4,
    resolve_user_ledger_ct_from_registry/1
]).

-export([test/0]).
-import(damage_utils, [to_bin/1]).

-include_lib("kernel/include/logger.hrl").
-include_lib("damage.hrl").

-define(TRAILS_TAG, ["NWC"]).
-define(NWC_REGISTRY_NAME, <<"nwc_ledger">>).
-define(NWC_LEDGER_SRC_PATH, "contracts/nwc_ledger.aes").
-define(NWC_NOSTR_NSEC, damage_nostr_nsec).

trails() ->
    [
        trails:trail(
            "/api/nwc/mint",
            damage_nwc_http,
            #{action => mint},
            #{
                post =>
                    #{
                        tags => ?TRAILS_TAG,
                        description =>
                            "Mint a Nostr Wallet Connect connection for authenticated user.",
                        produces => ["application/json"]
                    }
            }
        ),
        trails:trail(
            "/api/nwc/revoke",
            damage_nwc_http,
            #{action => revoke},
            #{
                post =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "Revoke an NWC connection.",
                        produces => ["application/json"]
                    }
            }
        ),
        trails:trail(
            "/api/nwc/sessions",
            damage_nwc_http,
            #{action => sessions},
            #{post => #{tags => ?TRAILS_TAG, produces => ["application/json"]}}
        ),
        trails:trail(
            "/api/nwc/ledger/balance",
            damage_nwc_http,
            #{action => ledger_balance},
            #{post => #{tags => ?TRAILS_TAG, produces => ["application/json"]}}
        ),
        trails:trail(
            "/api/nwc/ledger/credit",
            damage_nwc_http,
            #{action => ledger_credit},
            #{post => #{tags => ?TRAILS_TAG, produces => ["application/json"]}}
        ),
        trails:trail(
            "/api/nwc/topup_invoice",
            damage_nwc_http,
            #{action => topup_invoice},
            #{post => #{tags => ?TRAILS_TAG, produces => ["application/json"]}}
        ),
        trails:trail(
            "/api/nwc/topup_status",
            damage_nwc_http,
            #{action => topup_status},
            #{post => #{tags => ?TRAILS_TAG, produces => ["application/json"]}}
        )
    ].

init(Req, Opts) ->
    logger:update_process_metadata(#{domain => [damage, nwc]}),
    {cowboy_rest, Req, Opts}.

allowed_methods(Req, State) -> {[<<"POST">>], Req, State}.

content_types_provided(Req, State) ->
    {[{{<<"application">>, <<"json">>, '*'}, to_json}], Req, State}.

content_types_accepted(Req, State) ->
    {[{{<<"application">>, <<"json">>, '*'}, from_json}], Req, State}.

%% --- Auth: reuse Damage token style (Bearer / cookie) similar to damage_http.erl ---

is_authorized(Req, #{action := mint} = State) ->
    %% Verification spends a macaroon use. Check before verification as well as
    %% before a new invoice, so an outage does not consume an existing proof.
    case cowboy_req:header(?AUTH_HEADER, Req) of
        <<"L402 ", _/binary>> ->
            with_l402_mint_ready(Req, State, fun damage_http:is_authorized/2);
        _ ->
            damage_http:is_authorized(Req, State)
    end;
is_authorized(Req, State) ->
    damage_http:is_authorized(Req, State).

with_l402_mint_ready(Req, #{nwc_l402_order := _} = State, _) ->
    %% Invalid proof returning via the generic authentication error callback.
    %% Do not create a second invoice.
    mint_gate_reply(401, #{error => <<"INVALID_MINT_AUTHORIZATION">>}, Req, State);
with_l402_mint_ready(Req, #{nwc_mint_json := Json} = State, Continue) ->
    case l402_mint_plan(Json) of
        ok -> Continue(Req, State);
        {ok, Order} ->
            Continue(Req#{nwc_l402_order => Order}, State#{nwc_l402_order => Order});
        {error, Body} -> mint_gate_reply(503, Body, Req, State)
    end;
with_l402_mint_ready(Req, State, Continue) ->
    case damage_nwc_registry_safety:call(fun() -> cowboy_req:parse_header(<<"content-type">>, Req) end) of
        {<<"application">>, <<"json">>, _} ->
            case cowboy_req:read_body(Req) of
                {ok, Body, Req1} ->
                    case damage_nwc_registry_safety:call(fun() -> jsx:decode(Body, [return_maps]) end) of
                        Json when is_map(Json) ->
                            with_l402_mint_ready(Req1, State#{nwc_mint_json => Json}, Continue);
                        _ -> mint_gate_reply(400, #{error => <<"INVALID_MINT_JSON">>}, Req1, State)
                    end;
                {more, _, Req1} -> mint_gate_reply(413, #{error => <<"MINT_BODY_TOO_LARGE">>}, Req1, State)
            end;
        _ -> mint_gate_reply(415, #{error => <<"UNSUPPORTED_MINT_CONTENT_TYPE">>}, Req, State)
    end.

mint_gate_reply(Status, Body, Req, State) ->
    Headers = #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
    {stop, cowboy_req:reply(Status, Headers, jsx:encode(Body#{usable => false}), Req), State}.

%% Free, read-only checks for the account a Lightning payer will actually use.
%% Pre-provisioning is required for paid minting. An authenticated owner's
%% explicitly configured bootstrap and signing-intent flows are independent.
l402_mint_readiness() ->
    case l402_mint_plan(#{}) of
        {ok, _} -> ok;
        Other -> Other
    end.

%% Operator console only. No HTTP route, no activation, no L402 order.
l402_staged_mint_check() ->
    damage_nwc_l402_new:staged_check(fun new_wallet_params/1).

l402_mint_plan(Json) ->
    case application:get_env(damage, nwc_l402_new_wallets) of
        undefined -> legacy_l402_mint_readiness(Json);
        {ok, Pins} ->
            case damage_nwc_l402_new:prepare(Pins, Json, fun new_wallet_params/1) of
                {ok, _} = Ready -> Ready;
                {error, Why} -> mint_readiness_error(server_signed, Why)
            end
    end.

new_wallet_params(Json) ->
    {nwc_wallet_pubhex(), sanitize_nwc_relays(mint_relays(Json))}.

legacy_l402_mint_readiness(Json) ->
    Mode = ledger_mode(),
    Result = damage_nwc_registry_safety:call(fun() -> l402_mint_prerequisites(Mode, Json) end),
    case Result of
        ok -> ok;
        {error, Reason} when is_atom(Reason) -> mint_readiness_error(Mode, Reason);
        _ -> mint_readiness_error(Mode, dependency_unavailable)
    end.

mint_readiness_error(Mode, Reason) ->
    {error, #{status => <<"mint_unavailable">>, error => <<"NWC_MINT_UNAVAILABLE">>,
              usable => false, ledger_mode => Mode, reason => Reason}}.

l402_mint_prerequisites(operator_signed, _) -> {error, registration_disabled_in_operator_mode};
l402_mint_prerequisites(user_signed, _) -> {error, registration_requires_user_signature};
l402_mint_prerequisites(server_signed, Json) ->
    case damage_auth:l402_execution_account() of
        {ok, Owner} -> l402_mint_registry_ready(Owner, Json);
        Error -> Error
    end.

l402_mint_registry_ready(Owner, Json) ->
    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt} ->
            case secrets:node_keypair() of
                #{public_key := Pub, private_key := Priv} when is_binary(Priv), byte_size(Priv) > 0 ->
                    Admin = to_bin(Pub),
                    Reply = ledger_call_user_dry(Admin, LedgerCt, "admin", []),
                    case damage_nwc_registry_safety:check_ledger_admin(Admin, Reply) of
                        ok -> l402_mint_listener_ready(Json);
                        Error -> Error
                    end;
                _ -> {error, ledger_signer_unavailable}
            end;
        {error, account_registry_absent} -> {error, account_registry_absent};
        {error, {ledger_absent, _}} -> {error, ledger_absent};
        _ -> {error, registry_read_unavailable}
    end.

l402_mint_listener_ready(Json) ->
    case damage_nwc_registry_safety:call(fun nwc_wallet_pubhex/0) of
        Wallet when is_binary(Wallet), byte_size(Wallet) =:= 64 ->
            case damage_nwc_registry_safety:call(fun damage_nwc_listener:state_summary/0) of
                #{service_pubkey := Wallet, connected_relays := Connected} ->
                    Issued = [Url || #{url := Url} <- sanitize_nwc_relays(mint_relays(Json))],
                    case lists:any(fun
                        (#{url := Url, subscribed := true, conn_pid := Pid}) when is_pid(Pid) ->
                            is_process_alive(Pid) andalso lists:member(Url, Issued);
                        (_) -> false
                    end, Connected) of
                        true -> ok;
                        false -> {error, no_subscribed_mint_relay}
                    end;
                _ -> {error, wallet_listener_unavailable}
            end;
        _ -> {error, wallet_identity_unavailable}
    end.

to_json(Req, State) ->
    Body = maps:get(resp_body, State, #{}),
    {jsx:encode(Body), Req, State}.

%% -------------------------------------------------------------------
%% Execution mode
%%
%% user_signed:
%%   - server does NOT sign user ledger mutations (register/revoke/credit)
%%   - handler returns "intents" for a wallet to sign + broadcast
%%
%% server_signed:
%%   - server has custodial access to user's AE key in identity_server
%%   - handler executes ledger mutations immediately (no intents)
%%
%% operator_signed:
%%   - reserved for future: service key signs debits once operator is set.
%%   - mint/revoke/register/credit are admin-only; keep as intents unless server_signed.
%% -------------------------------------------------------------------

ledger_mode() ->
    damage_nwc_registry_safety:mode(application:get_env(damage, nwc_ledger_mode, user_signed)).

relay_query(Relays0) ->
    Relays =
        case damage_nostr:normalize_relays(Relays0) of
            [] -> damage_nostr:configured_relays();
            Rs -> Rs
        end,
    string:join(
        [
            "relay=" ++ uri_string:quote(binary_to_list(maps:get(url, R)))
         || R <- Relays
        ],
        "&"
    ).

%% An authenticated new-wallet order has no route into legacy provisioning.
from_json_mint(Req, #{nwc_l402_order := _, nwc_mint_json := Json} = State) ->
    case damage_nwc_l402_new:redeem(State, Json, fun new_wallet_params/1) of
        {ok, #{wallet_pubkey := Pub, relays := Relays, secret_hex := Secret} = Data} ->
            URI = build_nwc_uri(Pub, relay_query(Relays), Secret),
            Headers = #{<<"content-type">> => <<"application/json">>,
                        <<"cache-control">> => <<"no-store">>},
            Body = mint_usable_body(Data#{nwc_uri => URI, intents => []}),
            {stop, cowboy_req:reply(200, Headers, jsx:encode(Body), Req), State};
        {error, Why} ->
            {error, Body} = mint_readiness_error(server_signed, Why),
            mint_gate_reply(503, Body, Req, State)
    end;
from_json_mint(Req, #{nwc_mint_json := Json} = State) ->
    mint_session(Json, Req, maps:remove(nwc_mint_json, State));
from_json_mint(Req0, State = #{action := mint}) ->
    {ok, Raw, Req} = cowboy_req:read_body(Req0),
    mint_session(jsx:decode(Raw, [return_maps]), Req, State).

mint_session(Json, Req, #{auth_type := l402} = State) ->
    case application:get_env(damage, nwc_l402_new_wallets) of
        undefined -> legacy_mint_session(Json, Req, State);
        _ -> mint_gate_reply(503, #{error => <<"MISSING_MINT_PREFLIGHT">>}, Req, State)
    end;
mint_session(Json, Req, State) -> legacy_mint_session(Json, Req, State).

legacy_mint_session(Json, Req, State) ->

    Owner = to_bin(maps:get(public_key, State)),
    Relays = mint_relays(Json),
    MaxSingleSat = mint_int(Json, [<<"max_single_sat">>, <<"max_single_sats">>], 10000),
    MaxTotalSat = mint_int(Json, [<<"max_total_sat">>, <<"max_total_sats">>], 100000),
    ExpiresHeight = mint_int(Json, [<<"expires_height">>, <<"expires_at_height">>], 0),

    Secret = crypto:strong_rand_bytes(32),
    SecretHex = lower_hex_hex(Secret),
    {ok, ClientPubBin} = nostrlib_schnorr:new_publickey(Secret),
    ClientPubHex = lower_hex_hex(ClientPubBin),

    Mode = ledger_mode(),
    MaxSingleMsat = MaxSingleSat * 1000,
    MaxTotalMsat = MaxTotalSat * 1000,
    WalletPubHex = ensure_hex_pubkey(nwc_wallet_pubhex()),
    NormalizedRelays = sanitize_nwc_relays(Relays),
    RelayQuery = relay_query(NormalizedRelays),
    NwcUri = build_nwc_uri(WalletPubHex, RelayQuery, SecretHex),

    ?LOG_INFO(
        "NWC mint auth owner=~p mode=~p client_pubkey=~p relays=~p",
        [Owner, Mode, ClientPubHex, NormalizedRelays]
    ),

    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt0} ->
            LedgerCt = to_bin(LedgerCt0),
            case Mode of
                user_signed ->
                    %% Do not return a scannable URI for an unsigned registration
                    %% intent. A client/probe would treat it as usable while the
                    %% ledger policy may still reject it.
                    Intents = [
                        damage_ledger_intent:ledger_register_intent(
                            LedgerCt,
                            ClientPubHex,
                            <<"">>,
                            MaxSingleMsat,
                            MaxTotalMsat,
                            ExpiresHeight
                        )
                    ],
                    log_mint_not_usable(
                        Owner, ClientPubHex, Mode, {registration_requires_user_signature, LedgerCt}
                    ),
                    reply_json_stop(
                        409,
                        mint_not_usable_body(#{
                            status => <<"registration_required">>,
                            error => <<"NWC_REGISTRATION_REQUIRES_SIGNATURE">>,
                            owner => Owner,
                            ledger_ct => LedgerCt,
                            ledger_mode => atom_to_binary(Mode, utf8),
                            client_pubkey => ClientPubHex,
                            wallet_pubkey => WalletPubHex,
                            relays => NormalizedRelays,
                            intents => Intents
                        }),
                        Req,
                        State
                    );
                server_signed ->
                    RegisterResult = ledger_call_admin(
                        LedgerCt,
                        "register",
                        [
                            to_s(ClientPubHex),
                            integer_to_list(MaxSingleMsat),
                            integer_to_list(MaxTotalMsat),
                            integer_to_list(ExpiresHeight)
                        ]
                    ),
                    case ledger_call_ok(RegisterResult) of
                        true ->
                            ok = persist_nwc_session_index(
                                ClientPubHex,
                                Owner,
                                LedgerCt,
                                WalletPubHex,
                                NormalizedRelays,
                                #{
                                    max_single_msat => MaxSingleMsat,
                                    max_total_msat => MaxTotalMsat,
                                    expires_height => ExpiresHeight,
                                    revoked => false
                                }
                            ),
                            ok = notify_nwc_listener_relays(NormalizedRelays),
                            log_mint_usable(Owner, ClientPubHex, LedgerCt, Mode, NormalizedRelays),
                            reply_json_stop(
                                200,
                                mint_usable_body(#{
                                    owner => Owner,
                                    ledger_ct => LedgerCt,
                                    ledger_mode => atom_to_binary(Mode, utf8),
                                    client_pubkey => ClientPubHex,
                                    secret_hex => SecretHex,
                                    nwc_uri => NwcUri,
                                    wallet_pubkey => WalletPubHex,
                                    relays => NormalizedRelays,
                                    intents => []
                                }),
                                Req,
                                State
                            );
                        false ->
                            log_mint_not_usable(
                                Owner, ClientPubHex, Mode, {ledger_register_failed, RegisterResult}
                            ),
                            reply_json_stop(
                                400,
                                mint_not_usable_body(#{
                                    status => <<"error">>,
                                    error => <<"LEDGER_REGISTER_FAILED">>,
                                    owner => Owner,
                                    ledger_ct => LedgerCt,
                                    client_pubkey => ClientPubHex,
                                    wallet_pubkey => WalletPubHex,
                                    relays => NormalizedRelays,
                                    result => normalize_json(RegisterResult)
                                }),
                                Req,
                                State
                            )
                    end;
                operator_signed ->
                    log_mint_not_usable(
                        Owner, ClientPubHex, Mode, operator_mode_register_not_allowed
                    ),
                    reply_json_stop(
                        400,
                        mint_not_usable_body(#{
                            status => <<"error">>,
                            error => <<"REGISTER_NOT_ALLOWED_IN_OPERATOR_MODE">>,
                            owner => Owner,
                            ledger_ct => LedgerCt,
                            client_pubkey => ClientPubHex,
                            wallet_pubkey => WalletPubHex,
                            relays => NormalizedRelays
                        }),
                        Req,
                        State
                    )
            end;
        {error, _} when map_get(auth_type, State) =:= l402 ->
            %% Registry state changed after preflight. A paid mint must never
            %% enter the optional owner bootstrap path or replace an old ledger.
            {error, Body} = mint_readiness_error(Mode, registry_changed_after_preflight),
            mint_gate_reply(503, Body, Req, State);
        {error, Why} ->
            case
                maybe_setup_missing_ledger(
                    Why,
                    Owner,
                    ClientPubHex,
                    MaxSingleMsat,
                    MaxTotalMsat,
                    ExpiresHeight
                )
            of
                {ok, RegistryCt, LedgerCt} ->
                    ok = persist_nwc_session_index(
                        ClientPubHex,
                        Owner,
                        LedgerCt,
                        WalletPubHex,
                        NormalizedRelays,
                        #{
                            max_single_msat => MaxSingleMsat,
                            max_total_msat => MaxTotalMsat,
                            expires_height => ExpiresHeight,
                            revoked => false
                        }
                    ),
                    ok = notify_nwc_listener_relays(NormalizedRelays),
                    log_mint_usable(Owner, ClientPubHex, LedgerCt, Mode, NormalizedRelays),
                    reply_json_stop(
                        200,
                        mint_usable_body(#{
                            setup_executed => true,
                            owner => Owner,
                            account_registry_ct => RegistryCt,
                            ledger_ct => LedgerCt,
                            ledger_mode => atom_to_binary(Mode, utf8),
                            client_pubkey => ClientPubHex,
                            secret_hex => SecretHex,
                            nwc_uri => NwcUri,
                            wallet_pubkey => WalletPubHex,
                            relays => NormalizedRelays,
                            intents => []
                        }),
                        Req,
                        State
                    );
                {error, SetupWhy} ->
                    log_mint_not_usable(Owner, ClientPubHex, Mode, SetupWhy),
                    Status = case damage_nwc_registry_safety:confirmed_missing(Why) of
                        true -> 409;
                        false -> 503
                    end,
                    reply_json_stop(
                        Status,
                        mint_not_usable_body(#{
                            status => <<"registry_setup_blocked">>,
                            error => <<"NWC_REGISTRY_SETUP_BLOCKED">>,
                            owner => Owner,
                            ledger_mode => atom_to_binary(Mode, utf8)
                        }), Req, State)
            end
    end.

build_nwc_uri(WalletPubHex, RelayQuery, SecretHex) ->
    iolist_to_binary([
        <<"nostr+walletconnect://">>,
        WalletPubHex,
        <<"?">>,
        RelayQuery,
        <<"&secret=">>,
        SecretHex
    ]).

mint_usable_body(Body0) ->
    Body0#{status => <<"ok">>, usable => true}.

mint_not_usable_body(Body0) ->
    Body0#{usable => false}.

log_mint_usable(Owner, ClientPubHex, LedgerCt, Mode, Relays) ->
    ?LOG_INFO(
        "NWC mint usable owner=~p client_pubkey=~p ledger_ct=~p mode=~p relays=~p",
        [Owner, ClientPubHex, LedgerCt, Mode, Relays]
    ).

log_mint_not_usable(Owner, ClientPubHex, Mode, Reason) ->
    ?LOG_WARNING(
        "NWC mint not usable yet owner=~p client_pubkey=~p mode=~p reason=~p",
        [Owner, ClientPubHex, Mode, Reason]
    ).

mint_relays(Json) ->
    DefaultRelays =
        case application:get_env(damage, nwc_relays) of
            {ok, Rs} when is_list(Rs), Rs =/= [] -> Rs;
            _ -> []
        end,
    case maps:get(<<"relays">>, Json, undefined) of
        Rs0 when is_list(Rs0), Rs0 =/= [] -> Rs0;
        _ ->
            case maps:get(<<"relay">>, Json, undefined) of
                R when is_binary(R); is_list(R) -> [R];
                _ -> DefaultRelays
            end
    end.

mint_int(Json, Keys, Default) ->
    case [maps:get(K, Json, undefined) || K <- Keys, maps:is_key(K, Json)] of
        [V | _] -> to_nonneg_int(V, Default);
        [] -> Default
    end.

to_nonneg_int(V, _Default) when is_integer(V), V >= 0 ->
    V;
to_nonneg_int(V, Default) when is_integer(V) ->
    Default;
to_nonneg_int(V, Default) when is_binary(V) ->
    try
        I = binary_to_integer(V),
        case I >= 0 of
            true -> I;
            false -> Default
        end
    catch
        _:_ -> Default
    end;
to_nonneg_int(V, Default) when is_list(V) ->
    try
        I = list_to_integer(V),
        case I >= 0 of
            true -> I;
            false -> Default
        end
    catch
        _:_ -> Default
    end;
to_nonneg_int(_, Default) ->
    Default.

sanitize_nwc_relays(Relays0) ->
    Relays1 = damage_nostr:normalize_relays(Relays0),
    Allowed = maps:from_list([{canonical_url(U), true} || U <- nwc_relay_allowlist()]),
    Relays2 =
        [
            R#{url => canonical_url(maps:get(url, R)), proxy => direct}
         || R <- Relays1,
            maps:is_key(canonical_url(maps:get(url, R)), Allowed)
        ],
    %% Do not silently expand to the entire allowlist. The mint endpoint and
    %% listener must use the same explicitly configured NWC relay vector.
    take_unique_relays(5, Relays2).

nwc_relay_allowlist() ->
    [
        <<"wss://nos.lol">>,
        <<"wss://offchain.pub">>,
        <<"wss://relay.primal.net">>,
        <<"wss://relay.damus.io">>,
        <<"wss://nostr-01.yakihonne.com">>
    ].

canonical_url(Url0) ->
    Url1 = to_bin(Url0),
    Url2 =
        case byte_size(Url1) of
            0 ->
                Url1;
            N ->
                case binary:at(Url1, N - 1) of
                    $/ -> binary:part(Url1, 0, N - 1);
                    _ -> Url1
                end
        end,
    list_to_binary(string:lowercase(binary_to_list(Url2))).

take_unique_relays(Max, Relays) ->
    take_unique_relays(Max, Relays, #{}, []).

take_unique_relays(0, _Relays, _Seen, Acc) ->
    lists:reverse(Acc);
take_unique_relays(_Max, [], _Seen, Acc) ->
    lists:reverse(Acc);
take_unique_relays(Max, [#{url := Url} = R | Rest], Seen, Acc) ->
    case maps:is_key(Url, Seen) of
        true -> take_unique_relays(Max, Rest, Seen, Acc);
        false -> take_unique_relays(Max - 1, Rest, Seen#{Url => true}, [R | Acc])
    end.
from_json(Req0, State = #{action := mint}) ->
    try
        from_json_mint(Req0, State)
    catch
        Class:Reason:Stack ->
            ?LOG_ERROR(
                "NWC mint crashed class=~p reason=~p stack=~p state_keys=~p",
                [Class, Reason, Stack, maps:keys(State)]
            ),
            reply_json_stop(
                500,
                #{
                    status => <<"error">>,
                    error => <<"NWC_MINT_CRASH">>,
                    reason => to_bin(io_lib:format("~p:~p", [Class, Reason]))
                },
                Req0,
                State
            )
    end;
%% -------------------------------------------------------------------
%% revoke
%% -------------------------------------------------------------------
from_json(Req0, State = #{action := revoke}) ->
    {ok, Raw, Req} = cowboy_req:read_body(Req0),
    Json = jsx:decode(Raw, [return_maps]),

    Owner = to_bin(maps:get(public_key, State)),
    ClientPubHex = maps:get(<<"client_pubkey">>, Json),

    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt0} ->
            LedgerCt = to_bin(LedgerCt0),
            Mode = ledger_mode(),

            Intents =
                case Mode of
                    user_signed ->
                        [damage_ledger_intent:ledger_revoke_intent(LedgerCt, ClientPubHex, <<"">>)];
                    _ ->
                        []
                end,

            case Mode of
                user_signed ->
                    ok = mark_nwc_session_revoked(ClientPubHex),
                    reply_json_stop(
                        200,
                        #{
                            status => <<"ok">>,
                            revoked => false,
                            client_pubkey => ClientPubHex,
                            ledger_ct => LedgerCt,
                            intents => Intents
                        },
                        Req,
                        State
                    );
                server_signed ->
                    CallResult = ledger_call_admin(LedgerCt, "revoke", [to_s(ClientPubHex)]),
                    case ledger_call_ok(CallResult) of
                        true ->
                            ok = mark_nwc_session_revoked(ClientPubHex),
                            reply_json_stop(
                                200,
                                #{
                                    status => <<"ok">>,
                                    revoked => true,
                                    client_pubkey => ClientPubHex,
                                    ledger_ct => LedgerCt,
                                    intents => []
                                },
                                Req,
                                State
                            );
                        false ->
                            reply_json_stop(
                                400,
                                #{
                                    status => <<"error">>,
                                    error => <<"LEDGER_REVOKE_FAILED">>,
                                    client_pubkey => ClientPubHex,
                                    ledger_ct => LedgerCt,
                                    result => normalize_json(CallResult)
                                },
                                Req,
                                State
                            )
                    end;
                operator_signed ->
                    reply_json_stop(
                        400,
                        #{
                            status => <<"error">>,
                            error => <<"REVOKE_NOT_ALLOWED_IN_OPERATOR_MODE">>,
                            client_pubkey => ClientPubHex,
                            ledger_ct => LedgerCt
                        },
                        Req,
                        State
                    )
            end;
        {error, Why} ->
            reply_json_stop(
                404,
                #{
                    status => <<"error">>,
                    error => <<"NO_LEDGER">>,
                    reason => to_bin(io_lib:format("~p", [Why]))
                },
                Req,
                State
            )
    end;
%% -------------------------------------------------------------------
%% ledger balance
%% -------------------------------------------------------------------
from_json(Req0, State = #{action := ledger_balance}) ->
    {ok, Raw, Req} = cowboy_req:read_body(Req0),
    Json = jsx:decode(Raw, [return_maps]),

    Owner = to_bin(maps:get(public_key, State)),
    ClientPubHex = maps:get(<<"client_pubkey">>, Json),

    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt0} ->
            LedgerCt = to_bin(LedgerCt0),
            case damage_nwc_wallet:ledger_balance_msat(Owner, LedgerCt, ClientPubHex) of
                {ok, BalanceMsat} ->
                    reply_json_stop(
                        200,
                        #{
                            status => <<"ok">>,
                            owner => Owner,
                            ledger_ct => LedgerCt,
                            client_pubkey => ClientPubHex,
                            source => <<"aeternity_middleware_contract_logs">>,
                            balance_msat => BalanceMsat,
                            balance_sat => BalanceMsat div 1000
                        },
                        Req,
                        State
                    );
                {error, WhyBalance} ->
                    reply_json_stop(
                        400,
                        #{
                            status => <<"error">>,
                            error => <<"LEDGER_BALANCE_FAILED">>,
                            owner => Owner,
                            ledger_ct => LedgerCt,
                            client_pubkey => ClientPubHex,
                            reason => to_bin(io_lib:format("~p", [WhyBalance]))
                        },
                        Req,
                        State
                    )
            end;
        {error, Why} ->
            reply_json_stop(
                404,
                #{
                    status => <<"error">>,
                    error => <<"NO_LEDGER">>,
                    reason => to_bin(io_lib:format("~p", [Why]))
                },
                Req,
                State
            )
    end;
%% -------------------------------------------------------------------
%% session history: reconstructed from public ledger events
%% -------------------------------------------------------------------
from_json(Req0, State = #{action := sessions}) ->
    {ok, Raw, Req} = cowboy_req:read_body(Req0),
    Json = decode_json_body(Raw),
    Owner = to_bin(maps:get(public_key, State)),
    Limit = clamp_int(json_int(Json, [<<"limit">>], 200), 1, 1000),
    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt0} ->
            LedgerCt = to_bin(LedgerCt0),
            case damage_nwc_ledger_events:sessions(LedgerCt, Limit) of
                {ok, Sessions} ->
                    AccountBalanceMsat = lists:sum([maps:get(balance_msat, S, 0) || S <- Sessions]),
                    reply_json_stop(
                        200,
                        #{
                            status => <<"ok">>,
                            owner => Owner,
                            ledger_ct => LedgerCt,
                            source => <<"aeternity_middleware_contract_logs">>,
                            account_balance_msat => AccountBalanceMsat,
                            account_balance_sat => AccountBalanceMsat div 1000,
                            sessions => Sessions
                        },
                        Req,
                        State
                    );
                {error, WhyEvents} ->
                    reply_json_stop(
                        502,
                        #{
                            status => <<"error">>,
                            error => <<"LEDGER_EVENTS_FAILED">>,
                            reason => to_bin(io_lib:format("~p", [WhyEvents])),
                            sessions => []
                        },
                        Req,
                        State
                    )
            end;
        {error, Why} ->
            reply_json_stop(
                404,
                #{
                    status => <<"error">>,
                    error => <<"NO_LEDGER">>,
                    reason => to_bin(io_lib:format("~p", [Why])),
                    sessions => []
                },
                Req,
                State
            )
    end;
%% -------------------------------------------------------------------
%% ledger credit (admin-only endpoint)
%% -------------------------------------------------------------------
from_json(Req0, State = #{action := ledger_credit}) ->
    from_json_ledger_credit(Req0, State);
from_json(Req0, State = #{action := topup_invoice}) ->
    {ok, Raw, Req} = cowboy_req:read_body(Req0),
    Json = jsx:decode(Raw, [return_maps]),

    Owner = to_bin(maps:get(public_key, State)),
    ClientPubHex = maps:get(<<"client_pubkey">>, Json),
    AmountSat = maps:get(<<"amount_sat">>, Json, 0),
    AmountMsat = AmountSat * 1000,

    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt0} ->
            LedgerCt = to_bin(LedgerCt0),
            case damage_nwc_wallet:ledger_policy(Owner, LedgerCt, ClientPubHex) of
                {ok, _Policy} ->
                    Label = make_topup_label(Owner, ClientPubHex, AmountSat),
                    Desc = <<"Damage NWC top-up">>,
                    case damage_cln:create_invoice(AmountMsat, Desc, Label) of
                        #{bolt11 := Bolt11, payment_hash := PaymentHash} ->
                            ok = damage_nwc_topup_store:put(#{
                                payment_hash => to_bin(PaymentHash),
                                owner => Owner,
                                ledger_ct => LedgerCt,
                                client_pubkey => ClientPubHex,
                                amount_msat => AmountMsat,
                                amount_sat => AmountSat,
                                label => Label,
                                status => pending,
                                created_at => erlang:system_time(second)
                            }),
                            reply_json_stop(
                                200,
                                #{
                                    status => <<"ok">>,
                                    topup => #{
                                        invoice => to_bin(Bolt11),
                                        payment_hash => to_bin(PaymentHash),
                                        amount_sat => AmountSat,
                                        amount_msat => AmountMsat,
                                        client_pubkey => ClientPubHex
                                    }
                                },
                                Req,
                                State
                            );
                        {error, Why} ->
                            reply_json_stop(
                                400,
                                #{
                                    status => <<"error">>,
                                    error => <<"INVOICE_CREATE_FAILED">>,
                                    reason => to_bin(io_lib:format("~p", [Why]))
                                },
                                Req,
                                State
                            )
                    end;
                {error, Why} ->
                    reply_json_stop(
                        404,
                        #{
                            status => <<"error">>,
                            error => <<"UNKNOWN_CLIENT">>,
                            reason => to_bin(io_lib:format("~p", [Why]))
                        },
                        Req,
                        State
                    )
            end;
        {error, Why} ->
            reply_json_stop(
                404,
                #{
                    status => <<"error">>,
                    error => <<"NO_LEDGER">>,
                    reason => to_bin(io_lib:format("~p", [Why]))
                },
                Req,
                State
            )
    end;
from_json(Req0, State = #{action := topup_status}) ->
    {ok, Raw, Req} = cowboy_req:read_body(Req0),
    Json = jsx:decode(Raw, [return_maps]),
    PaymentHash = maps:get(<<"payment_hash">>, Json),
    case damage_nwc_topup_store:get(PaymentHash) of
        {ok, Topup} ->
            reply_json_stop(
                200,
                #{
                    status => <<"ok">>,
                    topup => Topup
                },
                Req,
                State
            );
        {error, not_found} ->
            reply_json_stop(
                404,
                #{
                    status => <<"error">>,
                    error => <<"NOT_FOUND">>
                },
                Req,
                State
            )
    end.

from_json_ledger_credit(Req0, State) ->
    {ok, Raw, Req} = cowboy_req:read_body(Req0),
    Json = jsx:decode(Raw, [return_maps]),

    Owner = to_bin(maps:get(public_key, State)),

    case steps_utils:is_admin(Owner) of
        false ->
            reply_json_stop(
                403,
                #{
                    status => <<"error">>,
                    error => <<"FORBIDDEN">>,
                    reason => <<"not_admin">>
                },
                Req,
                State
            );
        true ->
            ClientPubHex = maps:get(<<"client_pubkey">>, Json),
            AmountSat = maps:get(<<"amount_sat">>, Json, 0),
            Ref = maps:get(<<"ref">>, Json, <<"">>),
            Meta = maps:get(<<"meta">>, Json, <<"{}">>),

            AmountMsat = AmountSat * 1000,

            case resolve_user_ledger_ct(Owner) of
                {ok, LedgerCt0} ->
                    LedgerCt = to_bin(LedgerCt0),
                    Mode = ledger_mode(),

                    Intents =
                        case Mode of
                            user_signed ->
                                [
                                    damage_ledger_intent:ledger_credit_intent(
                                        LedgerCt, ClientPubHex, AmountMsat, Ref, Meta, <<"">>
                                    )
                                ];
                            _ ->
                                []
                        end,

                    case Mode of
                        user_signed ->
                            reply_json_stop(
                                200,
                                #{
                                    status => <<"ok">>,
                                    owner => Owner,
                                    ledger_ct => LedgerCt,
                                    client_pubkey => ClientPubHex,
                                    credited_sat => AmountSat,
                                    credited_msat => AmountMsat,
                                    intents => Intents
                                },
                                Req,
                                State
                            );
                        server_signed ->
                            CallResult = ledger_call_admin(
                                LedgerCt,
                                "credit",
                                [
                                    to_s(ClientPubHex),
                                    integer_to_list(AmountMsat),
                                    to_s(Ref),
                                    to_s(Meta)
                                ]
                            ),
                            case ledger_call_ok(CallResult) of
                                true ->
                                    ok = record_local_credit(
                                        Owner,
                                        LedgerCt,
                                        ClientPubHex,
                                        AmountMsat,
                                        Ref,
                                        #{source => http_ledger_credit, meta => to_bin(Meta)}
                                    ),
                                    reply_json_stop(
                                        200,
                                        #{
                                            status => <<"ok">>,
                                            owner => Owner,
                                            ledger_ct => LedgerCt,
                                            client_pubkey => ClientPubHex,
                                            credited_sat => AmountSat,
                                            credited_msat => AmountMsat,
                                            intents => []
                                        },
                                        Req,
                                        State
                                    );
                                false ->
                                    reply_json_stop(
                                        400,
                                        #{
                                            status => <<"error">>,
                                            error => <<"LEDGER_CREDIT_FAILED">>,
                                            owner => Owner,
                                            ledger_ct => LedgerCt,
                                            client_pubkey => ClientPubHex,
                                            requested_sat => AmountSat,
                                            requested_msat => AmountMsat,
                                            result => normalize_json(CallResult)
                                        },
                                        Req,
                                        State
                                    )
                            end;
                        operator_signed ->
                            reply_json_stop(
                                400,
                                #{
                                    status => <<"error">>,
                                    error => <<"CREDIT_NOT_ALLOWED_IN_OPERATOR_MODE">>,
                                    owner => Owner,
                                    ledger_ct => LedgerCt,
                                    client_pubkey => ClientPubHex
                                },
                                Req,
                                State
                            )
                    end;
                {error, Why} ->
                    reply_json_stop(
                        404,
                        #{
                            status => <<"error">>,
                            error => <<"NO_LEDGER">>,
                            reason => to_bin(io_lib:format("~p", [Why]))
                        },
                        Req,
                        State
                    )
            end
    end.

credit_settled_topup(Owner0, LedgerCt0, ClientPubHex0, AmountSat0, PaymentHash0) ->
    Owner = to_bin(Owner0),
    LedgerCt = to_bin(LedgerCt0),
    ClientPubHex = to_bin(ClientPubHex0),
    AmountSat = int_value(AmountSat0, 0),
    AmountMsat = AmountSat * 1000,
    Ref = to_bin(PaymentHash0),
    MetaMap = #{
        source => nwc_topup,
        payment_hash => Ref
    },
    Meta = jsx:encode(MetaMap),

    case AmountMsat > 0 of
        false ->
            {error, bad_topup_amount};
        true ->
            CallResult =
                ledger_call_admin(
                    LedgerCt,
                    "credit",
                    [
                        to_s(ClientPubHex),
                        integer_to_list(AmountMsat),
                        to_s(Ref),
                        to_s(Meta)
                    ]
                ),
            case ledger_call_ok(CallResult) of
                true ->
                    ok = record_local_credit(
                        Owner,
                        LedgerCt,
                        ClientPubHex,
                        AmountMsat,
                        Ref,
                        MetaMap
                    ),
                    ok;
                false ->
                    {error, {ledger_credit_failed, CallResult}}
            end
    end.

record_local_credit(Owner, LedgerCt, ClientPubHex, AmountMsat, Ref, Meta) ->
    ignore_cache_effect(
        fun() ->
            damage_nwc_ledger_cache:apply_local_credit(
                LedgerCt, ClientPubHex, AmountMsat, Ref, Meta
            )
        end,
        nwc_ledger_cache_local_credit
    ),
    ignore_cache_effect(
        fun() -> damage_nwc_balance_cache:invalidate(Owner) end, nwc_balance_cache_invalidate
    ),
    ok.

ignore_cache_effect(Fun, Label) ->
    try Fun() of
        _ -> ok
    catch
        Class:Reason:Stack ->
            ?LOG_DEBUG(
                "Ignoring cache side effect label=~p class=~p reason=~p stack=~p",
                [Label, Class, Reason, Stack]
            ),
            ok
    end.

%% ---------------- JSON / event helpers ----------------
decode_json_body(<<>>) ->
    #{};
decode_json_body(Raw) ->
    try jsx:decode(Raw, [return_maps]) of
        Map when is_map(Map) -> Map;
        _ -> #{}
    catch
        _:_ -> #{}
    end.

json_int(Map, Keys, Default) ->
    int_value(get_any(Map, Keys, Default), Default).

get_any(_Map, [], Default) ->
    Default;
get_any(Map, [K | Rest], Default) when is_map(Map) ->
    case maps:find(K, Map) of
        {ok, V} -> V;
        error -> get_any(Map, Rest, Default)
    end;
get_any(_Other, _Keys, Default) ->
    Default.

int_value(V, _Default) when is_integer(V) -> V;
int_value(V, _Default) when is_float(V) -> trunc(V);
int_value(V, Default) when is_binary(V) ->
    try binary_to_integer(V) of
        I -> I
    catch
        _:_ -> Default
    end;
int_value(V, Default) when is_list(V) ->
    try list_to_integer(V) of
        I -> I
    catch
        _:_ -> Default
    end;
int_value(_, Default) ->
    Default.

clamp_int(I, Min, _Max) when is_integer(I), I < Min -> Min;
clamp_int(I, _Min, Max) when is_integer(I), I > Max -> Max;
clamp_int(I, _Min, _Max) when is_integer(I) -> I;
clamp_int(_, Min, _Max) -> Min.

ledger_events(LedgerCt, Limit) ->
    damage_nwc_ledger_events:ledger_events(LedgerCt, Limit).

ledger_events(LedgerCt, Limit, Direction) ->
    damage_nwc_ledger_events:ledger_events(LedgerCt, Limit, Direction).

mark_nwc_session_revoked(ClientPubHex) ->
    case erlang:function_exported(damage_nwc_session_index, mark_revoked, 1) of
        true -> damage_nwc_session_index:mark_revoked(ClientPubHex);
        false -> damage_nwc_session_index:delete(ClientPubHex)
    end.

%% ---------------- helpers ----------------
reply_json(Status, Body, Req) ->
    cowboy_req:reply(
        Status,
        #{<<"content-type">> => <<"application/json">>},
        jsx:encode(normalize_json(Body)),
        Req
    ).

reply_json_stop(Status, Body, Req, State) ->
    {stop, reply_json(Status, Body, Req), State}.

normalize_json(Map) when is_map(Map) ->
    maps:from_list([{to_bin(K), normalize_json(V)} || {K, V} <- maps:to_list(Map)]);
normalize_json(List) when is_list(List) ->
    [normalize_json(V) || V <- List];
normalize_json(V) ->
    V.

-spec make_topup_label(binary(), binary(), integer()) -> binary().
make_topup_label(Owner, ClientPubHex, AmountSat) ->
    Ts = integer_to_binary(erlang:system_time(millisecond)),
    Rand = base64:encode(crypto:strong_rand_bytes(6)),
    <<
        "nwc_topup:",
        (short(Owner))/binary,
        ":",
        (short(ClientPubHex))/binary,
        ":",
        (integer_to_binary(AmountSat))/binary,
        ":",
        Ts/binary,
        ":",
        Rand/binary
    >>.
short(Bin) when is_binary(Bin) ->
    N = byte_size(Bin),
    case N of
        Size when Size > 12 ->
            Middle = Size - 12,
            <<Prefix:6/binary, _Skip:Middle/binary, Suffix:6/binary>> = Bin,
            <<Prefix/binary, "...", Suffix/binary>>;
        _ ->
            Bin
    end.

to_s(B) when is_binary(B) -> binary_to_list(B);
to_s(L) when is_list(L) -> L.

lower_hex_hex(Bin) ->
    list_to_binary(string:lowercase(binary_to_list(binary:encode_hex(Bin)))).

%% Resolution is read-only. Neither a stale local secret nor a failed read
%% may authorize creating or replacing a contract.
resolve_user_ledger_ct(OwnerAkBin0) ->
    resolve_user_ledger_ct_from_registry(OwnerAkBin0).

%% Preserve the exported API used by current callers.
resolve_user_ledger_ct_from_registry(OwnerAkBin0) ->
    OwnerAkBin = to_bin(OwnerAkBin0),
    case damage_node_registry:get_registry_ct_from_node_registry(OwnerAkBin) of
        {ok, RegistryCt} ->
            resolve_user_ledger_ct_from_registry(OwnerAkBin, RegistryCt);
        {error, not_registered} -> {error, account_registry_absent};
        {error, Why} -> {error, {node_registry_read_failed, Why}}
    end.

resolve_user_ledger_ct_from_registry(OwnerAkBin, RegistryCt) ->
    case damage_nwc_registry_safety:read_contract(OwnerAkBin, RegistryCt, ?NWC_REGISTRY_NAME) of
        {ok, LedgerCt} -> {ok, LedgerCt};
        {error, absent} -> {error, {ledger_absent, RegistryCt}};
        {error, Why} -> {error, {registry_read_failed, Why}}
    end.

maybe_user_keypair_from_owner(OwnerAkBin) ->
    damage_nwc_registry_safety:keypair(OwnerAkBin).

user_keypair_from_owner(OwnerAkBin) ->
    case maybe_user_keypair_from_owner(OwnerAkBin) of
        {ok, KP} -> KP;
        {error, Why} -> error({custodial_signing_unavailable, Why})
    end.

ledger_src_path() ->
    damage_ae:contract_path(damage, ?NWC_LEDGER_SRC_PATH).

ledger_call_admin(LedgerCt, Fun, Args) ->
    damage_ae:contract_call(
        secrets:node_keypair(),
        to_s(LedgerCt),
        ledger_src_path(),
        Fun,
        Args
    ).

ledger_call_ok(#{<<"return_type">> := <<"ok">>}) ->
    true;
ledger_call_ok(#{"return_type" := "ok"}) ->
    true;
ledger_call_ok(_) ->
    false.
ledger_call_user(OwnerAkBin, LedgerCt, Fun, Args) ->
    KP = user_keypair_from_owner(OwnerAkBin),
    AeAccount = maps:get(public_key, KP),
    PrivateKey = maps:get(private_key, KP),
    damage_ae:set_private_key(to_s(AeAccount), PrivateKey),
    ?LOG_DEBUG("ledger_call_user ~p, ~p ~p ~p ~p", [
        AeAccount,
        to_s(LedgerCt),
        ledger_src_path(),
        Fun,
        Args
    ]),
    damage_ae:contract_call_payfor_user(
        AeAccount,
        to_s(LedgerCt),
        ledger_src_path(),
        Fun,
        Args
    ).

ledger_call_user_dry(OwnerAkBin, LedgerCt, Fun, Args) ->
    %% Only the public caller address is needed by the unsigned simulator.
    KP = #{public_key => to_bin(OwnerAkBin), private_key => undefined},
    damage_ae:contract_call_dry(
        KP,
        to_s(LedgerCt),
        ledger_src_path(),
        Fun,
        Args
    ).

nwc_wallet_pubhex() ->
    %% An unavailable vault is not a new wallet. Provision/recover the existing
    %% NWC identity separately; never rotate it as a side effect of minting.
    case secrets:retrieve_decrypt(?NWC_NOSTR_NSEC) of
        {ok, Existing} ->
            {PublicKey, _PrivateKey} = damage_nostr:nsec_to_npub(Existing),
            ensure_hex_pubkey(PublicKey);
        _ -> error(nwc_wallet_identity_unavailable)
    end.

ensure_hex_pubkey(Bin) when is_binary(Bin) ->
    case is_hex_64(Bin) of
        true -> Bin;
        false -> lower_hex_hex(Bin)
    end;
ensure_hex_pubkey(List) when is_list(List) ->
    ensure_hex_pubkey(unicode:characters_to_binary(List)).

is_hex_64(B) when is_binary(B), byte_size(B) =:= 64 ->
    re:run(B, <<"^[0-9a-fA-F]{64}$">>, [{capture, none}]) =:= match;
is_hex_64(_) ->
    false.
%% A transport/identity/ABI error is NOT permission to initialize. Bootstrap
%% is opt-in; the shell initializer also rechecks absence under its lock.
maybe_setup_missing_ledger(Why, Owner, Client, MaxSingle, MaxTotal, Expires) ->
    case damage_nwc_registry_safety:confirmed_missing(Why) of
        false -> {error, Why};
        true -> maybe_setup_confirmed_missing_ledger(Owner, Client, MaxSingle, MaxTotal, Expires)
    end.

maybe_setup_confirmed_missing_ledger(Owner, Client, MaxSingle, MaxTotal, Expires) ->
    case {ledger_mode(), application:get_env(damage, nwc_registry_auto_initialize, false)} of
        {server_signed, true} ->
            case initialize_user_ledger(Owner) of
                {ok, #{registry_ct := RegistryCt, ledger_ct := LedgerCt}} ->
                    Result = ledger_call_admin(LedgerCt, "register", [
                        to_s(Client), integer_to_list(MaxSingle),
                        integer_to_list(MaxTotal), integer_to_list(Expires)]),
                    case ledger_call_ok(Result) of
                        true -> {ok, RegistryCt, LedgerCt};
                        false -> {error, ledger_registration_unconfirmed}
                    end;
                Error -> Error
            end;
        {user_signed, _} -> {error, wallet_bootstrap_requires_verified_create_only_intents};
        _ -> {error, registry_initialization_disabled}
    end.

%% Initialize only; an existing ledger is returned unchanged. No migration,
%% owner-key recovery, key generation, or registry replacement is attempted.
-spec initialize_user_ledger(binary()) -> {ok, map()} | {error, term()}.
initialize_user_ledger(Owner0) ->
    Owner = to_bin(Owner0),
    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt} ->
            case damage_node_registry:get_registry_ct_from_node_registry(Owner) of
                {ok, RegistryCt} ->
                    %% Re-read against the selected registry; no mixed pointers.
                    case damage_nwc_registry_safety:read_contract(
                            Owner, RegistryCt, ?NWC_REGISTRY_NAME) of
                        {ok, LedgerCt} ->
                            {ok, #{registry_ct => RegistryCt, ledger_ct => LedgerCt,
                                   initialized => false}};
                        _ -> {error, registry_changed_during_lookup}
                    end;
                Error -> Error
            end;
        {error, account_registry_absent} -> initialize_missing_user_ledger(Owner);
        {error, {ledger_absent, _}} -> initialize_missing_user_ledger(Owner);
        Error -> Error
    end.

initialize_missing_user_ledger(Owner) ->
    case ledger_mode() of
        server_signed ->
            case maybe_user_keypair_from_owner(Owner) of
                {ok, KP} ->
                    case damage_node_registry:ensure_account_registry(Owner, <<"node">>) of
                        {ok, RegistryCt} -> initialize_ledger_at(Owner, KP, RegistryCt);
                        Error -> Error
                    end;
                Error -> Error
            end;
        _ -> {error, wallet_signature_required}
    end.

initialize_ledger_at(Owner, KP, RegistryCt) ->
    Read = fun() ->
        %% Reject a changed parent mapping, even while resuming a candidate.
        case damage_node_registry:get_registry_ct_from_node_registry(Owner) of
            {ok, RegistryCt} ->
                damage_nwc_registry_safety:read_contract(Owner, RegistryCt, ?NWC_REGISTRY_NAME);
            _ -> {error, account_registry_changed}
        end
    end,
    Create = fun() ->
        #{public_key := Admin} = secrets:node_keypair(),
        Reply = damage_ae:contract_deploy_for(KP, ledger_src_path(), [Admin]),
        damage_nwc_registry_safety:deployment_contract_id(Reply)
    end,
    Publish = fun(Ct) ->
        %% The supplied AccountRegistry.register_contract is create-only.
        %% Existing bindings, including a concurrent winner, must be preserved.
        account_registry:register_contract(KP, RegistryCt, ?NWC_REGISTRY_NAME, Ct)
    end,
    case damage_nwc_registry_safety:initialize_once(
            {nwc_ledger, Owner, RegistryCt}, Read, Create, Publish) of
        {ok, LedgerCt} ->
            %% Cache refresh is best effort; authoritative reads do not use it.
            _ = damage_nwc_registry_safety:call(fun() -> persist_user_ledger_ct(Owner, LedgerCt) end),
            {ok, #{registry_ct => RegistryCt, ledger_ct => LedgerCt, initialized => true}};
        Error -> Error
    end.

%% Retained API name for callers, but replacement is explicitly forbidden.
%% Do not silently change an existing ledger through a generic "upsert".
upsert_registry_contract(KP, RegistryCt, Name, ContractCt0) ->
    case damage_nwc_registry_safety:contract_id(ContractCt0) of
        {ok, ContractCt} ->
            case KP of
                #{public_key := Owner0} ->
                    Owner = to_bin(Owner0),
                    Read = fun() -> damage_nwc_registry_safety:read_contract(Owner, RegistryCt, Name) end,
                    case Read() of
                        {ok, ContractCt} -> {ok, true};
                        {ok, _} -> {error, registry_replacement_requires_state_migration};
                        {error, absent} ->
                            case damage_nwc_registry_safety:validate_keypair(Owner, KP) of
                                {ok, SafeKP} ->
                                    case damage_nwc_registry_safety:initialize_once(
                                            registry_binding_key(Owner, RegistryCt, Name), Read,
                                            fun() -> {ok, ContractCt} end,
                                            fun(Ct) -> account_registry:register_contract(
                                                SafeKP, RegistryCt, Name, Ct) end) of
                                        {ok, ContractCt} -> {ok, true};
                                        {ok, _} -> {error, registry_pointer_conflict};
                                        Error -> Error
                                    end;
                                Error -> Error
                            end;
                        Error -> Error
                    end;
                _ -> {error, invalid_keypair}
            end;
        Error -> Error
    end.

registry_binding_key(Owner, RegistryCt, ?NWC_REGISTRY_NAME) ->
    {nwc_ledger, Owner, RegistryCt};
registry_binding_key(Owner, RegistryCt, Name) ->
    {registry_name, Owner, RegistryCt, Name}.

%% Read-only inspection. Does not deploy, mutate pointers, or clear caches.
plan_user_ledger(Owner0) ->
    Owner = to_bin(Owner0),
    case resolve_user_ledger_ct(Owner) of
        {ok, LedgerCt} ->
            {ok, #{owner => Owner, ledger_ct => LedgerCt,
                   action => preserve_existing_ledger,
                   migration => requires_verified_state_snapshot_and_cutover}};
        {error, account_registry_absent} ->
            {ok, #{owner => Owner, action => initialize_account_registry_and_ledger}};
        {error, {ledger_absent, RegistryCt}} ->
            {ok, #{owner => Owner, registry_ct => RegistryCt, action => initialize_ledger}};
        Error -> Error
    end.

%% The old implementation was a destructive pointer rotation, not a migration.
%% Keep both arities, but require a real snapshot/import/cutover implementation
%% before ever enabling replacement. No force/reset override is provided.
migrate_user_ledger(Owner) -> migrate_user_ledger(Owner, #{}).
migrate_user_ledger(Owner, #{dry_run := true}) -> plan_user_ledger(Owner);
migrate_user_ledger(_Owner, _Opts) ->
    {error, migration_requires_verified_state_transfer}.

%% This is only a compatibility cache. Authoritative reads never trust it.
%% Keep the current account-scoped storage API; do not restore global secrets.
persist_user_ledger_ct(OwnerAkBin, <<"ct_", _/binary>> = CtId) ->
    case secrets:encrypt_store({account, OwnerAkBin}, <<"nwc_ledger_ct">>, CtId) of
        ok -> secrets:sync();
        Error -> Error
    end.

persist_nwc_session_index(ClientPubHex, Owner, LedgerCt, WalletPubHex, Relays, PolicyMeta0) ->
    PolicyMeta = maps:merge(
        #{revoked => false, max_single_msat => 0, max_total_msat => 0, expires_height => 0},
        PolicyMeta0
    ),
    damage_nwc_session_index:put(
        ClientPubHex,
        Owner,
        LedgerCt,
        #{
            wallet_pubkey => WalletPubHex,
            relays => Relays,
            created_at => erlang:system_time(second),
            policy => PolicyMeta,
            max_single_msat => maps:get(max_single_msat, PolicyMeta, 0),
            max_total_msat => maps:get(max_total_msat, PolicyMeta, 0),
            expires_height => maps:get(expires_height, PolicyMeta, 0)
        }
    ).
notify_nwc_listener_relays(Relays0) ->
    Relays = damage_nostr:normalize_relays(Relays0),
    case whereis(damage_nwc_listener) of
        undefined ->
            ?LOG_WARNING("damage_nwc_listener not running; relays persisted only: ~p", [Relays]),
            ok;
        _Pid ->
            damage_nwc_listener:add_relays(Relays),
            ok
    end.
test() ->
    Owner = "ct_4SUjjufRpMD6KmhZwX3sAdih2FTV1Qry11TJpEGdmrdPh8bdy",
    LedgerCt =
        "/home/steven/DamageInc/DamageBDD/_build/default/lib/damage/priv/contracts/nwc_ledger.aes",
    ClientPubHex = "e9c3305715c9fabdbab6c2fcbe027bd78e056a97cbab5c85e106b9eaa80b2f2a",
    MaxSingleMsat =
        10000,
    MaxTotalMsat = 50000,
    ExpiresHeight = 0,
    _Results = ledger_call_user(
        Owner,
        LedgerCt,
        "register",
        [
            to_s(ClientPubHex),
            integer_to_list(MaxSingleMsat),
            integer_to_list(MaxTotalMsat),
            integer_to_list(ExpiresHeight)
        ]
    ).
