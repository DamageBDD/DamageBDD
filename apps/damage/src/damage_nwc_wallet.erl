%%%-------------------------------------------------------------------
%%% damage_nwc_wallet.erl
%%%
%%% NWC wallet-side handler for DamageBDD.
%%%
%%% The legacy subscriber forwards only the original event. The supervised
%%% listener owns verification, decryption, duplicate suppression, dispatch
%%% and replies. This module also supplies ledger reads for both subscribers.
%%%
%%% Response shape
%%%   #{
%%%      result_type => Method,
%%%      error => null | #{code => ..., message => ...},
%%%      result => map() | null
%%%   }
%%%
%%%-------------------------------------------------------------------

-module(damage_nwc_wallet).

-author("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").

-include_lib("kernel/include/logger.hrl").

-export([
    handle_event/2,
    subscribe_request/1,

    handle_request_event/2,
    send_response/5,
    send_error/5,

    resolve_owner_and_ledger_by_client_pubkey/1,
    ledger_balance_msat/3,
    ledger_policy/3,
    ledger_transactions/5,
    authorize_amount_msat/4,
    debit_after_payment/6,

    wallet_info/1
]).
-import(damage_utils, [to_bin/1]).

-define(NWC_REQ_KIND, 23194).
-define(NWC_RESP_KIND, 23195).

%%%===================================================================
%%% Public entrypoints
%%%===================================================================

-spec subscribe_request(binary()) -> iolist().
subscribe_request(WalletPubKey0) ->
    WalletPubKey = hex64(WalletPubKey0),
    jsx:encode([
        <<"REQ">>,
        <<"nwc_wallet">>,
        #{
            kinds => [?NWC_REQ_KIND],
            '#p' => [WalletPubKey]
        }
    ]).

-spec handle_event(map(), tuple()) -> ok.
handle_event(Event, State) ->
    handle_request_event(#{event => Event}, State).

-spec handle_request_event(map(), tuple()) -> ok.
handle_request_event(#{event := Event}, _State) when is_map(Event) ->
    %% Both subscribers may receive the same event. Never decrypt, respond
    %% or invoke CLN independently here. Ignore unsigned wrapper fields.
    gen_server:cast(damage_nwc_listener, {wallet_request, Event});
handle_request_event(_, _) ->
    ok.

-spec send_response(binary(), binary(), binary(), map(), tuple()) -> ok.
send_response(RequestEventId, ClientPubHex, Method, Result, State) ->
    Payload = #{result_type => Method, error => null, result => Result},
    send_payload(RequestEventId, ClientPubHex, Payload, State).

-spec send_error(binary(), binary(), binary(), binary(), tuple()) -> ok.
send_error(RequestEventId, ClientPubHex, Code, Message, State) ->
    Payload = #{
        result_type => <<"error">>,
        error => #{code => Code, message => Message},
        result => null
    },
    send_payload(RequestEventId, ClientPubHex, Payload, State).

send_payload(RequestEventId, ClientPubHex, Payload, State) ->
    WalletPub = hex64(state_public_key(State)),
    WalletPriv = state_private_key(State),
    Plain = jsx:encode(Payload),
    case nip04_encrypt_content(Plain, WalletPriv, ClientPubHex) of
        {ok, EncContent} ->
            TS = erlang:system_time(seconds),
            Tags = [[<<"p">>, ClientPubHex], [<<"e">>, RequestEventId]],
            Event0 = damage_nostr:construct_event(WalletPub, ?NWC_RESP_KIND, EncContent, TS, Tags),
            Event = damage_nostr:finalize_event(Event0, WalletPriv),
            EventJson = jsx:encode([<<"EVENT">>, Event]),
            ok = gun:ws_send(state_conn_pid(State), state_streamref(State), {text, EventJson}),
            gun:flush(state_conn_pid(State)),
            ok;
        {error, Why} ->
            ?LOG_WARNING("NWC response encryption failed ~p", [Why]),
            ok
    end.

nip04_encrypt_content(Plain, PrivKey32, RemoteHex) ->
    case damage_nostr:nip04_encrypt(Plain, PrivKey32, RemoteHex) of
        {ok, CipherB64, IvB64} ->
            {ok, <<CipherB64/binary, "?iv=", IvB64/binary>>};
        Error ->
            Error
    end.

%%%===================================================================
%%% Wallet metadata
%%%===================================================================

wallet_info(State) ->
    #{
        alias => <<"DamageBDD">>,
        color => <<"#1d4ed8">>,
        pubkey => hex64(state_public_key(State)),
        network => network_name(),
        methods => damage_nwc_request_handler:supported_methods(),
        notifications => []
    }.

network_name() ->
    case application:get_env(damage, ae_network_id) of
        {ok, <<"ae_mainnet">>} -> <<"mainnet">>;
        {ok, <<"mainnet">>} -> <<"mainnet">>;
        {ok, <<"testnet">>} -> <<"testnet">>;
        {ok, X} -> to_bin(X);
        _ -> <<"mainnet">>
    end.

%%%===================================================================
%%% Ledger enforcement
%%%===================================================================

-spec resolve_owner_and_ledger_by_client_pubkey(binary()) ->
    {ok, binary(), binary()} | {error, term()}.
resolve_owner_and_ledger_by_client_pubkey(ClientPubHex0) ->
    ClientPubHex = hex64(ClientPubHex0),
    try damage_nwc_session_index:get(ClientPubHex) of
        {ok, #{owner := Owner, ledger_ct := LedgerCt} = Session} ->
            active_session(ClientPubHex, to_bin(Owner), to_bin(LedgerCt), Session);
        _ ->
            {error, not_found}
    catch
        _:_ -> {error, session_unavailable}
    end.

active_session(Client, Owner, Ct, Session) ->
    Meta = maps:get(meta, Session, #{}),
    Policy = maps:get(<<"policy">>, Meta, #{}),
    Active = maps:get(client_pubkey, Session, Client) =:= Client
        andalso maps:get(<<"revoked">>, Meta, false) =:= false
        andalso maps:get(<<"revoked">>, Policy, false) =:= false,
    case {Active, application:get_env(damage, nwc_l402_new_wallets)} of
        {false, _} -> {error, inactive_session};
        {true, {ok, #{ledger_ct := Ct} = Pins}} ->
            case {Pins, Session, Meta} of
                {#{owner := Owner, service_pubkey := Wallet}, #{client_pubkey := Client},
                 #{<<"wallet_pubkey">> := Wallet}} -> {ok, Owner, Ct};
                _ -> {error, session_mismatch}
            end;
        {true, _} -> {ok, Owner, Ct}
    end.

-spec ledger_balance_msat(binary(), binary(), binary()) ->
    {ok, integer()} | {error, term()}.
ledger_balance_msat(Owner, LedgerCt, ClientPubHex) ->
    case application:get_env(damage, nwc_l402_new_wallets) of
        {ok, #{ledger_ct := LedgerCt, owner := Owner, admin := Admin}} ->
            %% A bounded event window can miss this wallet entirely. A missing
            %% or inconsistent contract response must never become a zero.
            read_client_totals(Admin, LedgerCt, ClientPubHex);
        {ok, #{ledger_ct := LedgerCt}} ->
            {error, session_mismatch};
        _ ->
            damage_nwc_ledger_events:client_balance_msat(LedgerCt, ClientPubHex)
    end.

read_client_totals(Admin, LedgerCt, Client) ->
    try
        Args = [binary_to_list(Client)],
        #{"return_type" := "ok", "return_value" := {false, _, _, _, _}} =
            damage_nwc_http:ledger_call_user_dry(Admin, LedgerCt, "policy_of", Args),
        #{"return_type" := "ok", "return_value" := {Balance, Credits, Debits}} =
            damage_nwc_http:ledger_call_user_dry(Admin, LedgerCt, "client_totals", Args),
        true = is_integer(Balance) andalso Balance >= 0 andalso
               is_integer(Credits) andalso Credits >= 0 andalso
               is_integer(Debits) andalso Debits >= 0 andalso Balance =:= Credits - Debits,
        {ok, Balance}
    catch
        _:_ -> {error, balance_unavailable}
    end.

-spec ledger_policy(binary(), binary(), binary()) ->
    {ok, map()} | {error, term()}.
ledger_policy(_Owner, LedgerCt, ClientPubHex) ->
    %% Policy is reconstructed from local mint metadata plus public policy events.
    %% This keeps Amethyst/NIP-47 hot path free of private-key reads and dry-run.
    damage_nwc_ledger_events:client_policy(LedgerCt, ClientPubHex).

-spec ledger_transactions(binary(), binary(), binary(), integer(), integer()) ->
    {ok, [map()]} | {error, term()}.
ledger_transactions(_Owner, LedgerCt, ClientPubHex, Limit, Offset) ->
    damage_nwc_ledger_events:client_transactions(LedgerCt, ClientPubHex, Limit, Offset).

authorize_amount_msat(Owner, LedgerCt, ClientPubHex, AmountMsat) ->
    authorize_amount_msat(Owner, LedgerCt, ClientPubHex, AmountMsat, current_height()).

authorize_amount_msat(Owner, LedgerCt, ClientPubHex, AmountMsat, Height) ->
    case ledger_policy(Owner, LedgerCt, ClientPubHex) of
        {ok, Policy} ->
            case damage_nwc_payment_policy:amount(Policy, AmountMsat, Height) of
                ok -> damage_nwc_payment_policy:balance(
                    ledger_balance_msat(Owner, LedgerCt, ClientPubHex), AmountMsat);
                Error -> Error
            end;
        {error, Why} ->
            {error, <<"LEDGER_POLICY_FAILED">>, fmt(Why)}
    end.

debit_after_payment(Owner, LedgerCt, ClientPubHex, AmountMsat, Ref, Meta) ->
    case ledger_mode() of
        user_signed ->
            ok;
        server_signed ->
            %% Server-signed mode uses the ledger admin/operator path. It must not
            %% require the user's custodial private key after CLN payment succeeds.
            _ = Owner,
            _ = damage_nwc_http:ledger_call_admin(
                LedgerCt,
                "debit",
                [to_s(ClientPubHex), integer_to_list(AmountMsat), to_s(Ref), to_s(Meta)]
            ),
            ok;
        operator_signed ->
            ok
    end.

current_height() ->
    case erlang:function_exported(damage_ae, top_height, 0) of
        true ->
            try
                damage_ae:top_height()
            catch
                _:_ -> 0
            end;
        false ->
            0
    end.

ledger_mode() ->
    case application:get_env(damage, nwc_ledger_mode) of
        {ok, <<"user_signed">>} -> user_signed;
        {ok, <<"server_signed">>} -> server_signed;
        {ok, <<"operator_signed">>} -> operator_signed;
        {ok, user_signed} -> user_signed;
        {ok, server_signed} -> server_signed;
        {ok, operator_signed} -> operator_signed;
        _ -> server_signed
    end.

%%%===================================================================
%%% Legacy response state access
%%%===================================================================

state_public_key(State) -> element(state_pos(public_key), State).
state_private_key(State) -> element(state_pos(private_key), State).
state_conn_pid(State) -> element(state_pos(conn_pid), State).
state_streamref(State) -> element(state_pos(streamref), State).

state_pos(conn_pid) -> 2;
state_pos(streamref) -> 3;
%% damage_nostr includes heartbeat_timer and reconnect_timer before the keys.
state_pos(public_key) -> 6;
state_pos(private_key) -> 7.

%%%===================================================================
%%% Generic helpers
%%%===================================================================

fmt(Term) -> to_bin(io_lib:format("~p", [Term])).

to_s(B) when is_binary(B) -> binary_to_list(B);
to_s(L) when is_list(L) -> L.

hex64(Bin) when is_binary(Bin) ->
    case classify_key(Bin) of
        {hex, 64} -> lower_hex_ascii64(Bin);
        {raw, 32} -> lower_hex(Bin);
        _ -> error({invalid_hex64, Bin})
    end;
hex64(List) when is_list(List) ->
    hex64(to_bin(List)).

lower_hex(Bin) when is_binary(Bin) ->
    list_to_binary(string:lowercase(binary_to_list(binary:encode_hex(Bin)))).

lower_hex_ascii64(Bin) when is_binary(Bin), byte_size(Bin) =:= 64 ->
    case re:run(Bin, <<"^[0-9a-fA-F]{64}$">>, [{capture, none}]) of
        match -> list_to_binary(string:lowercase(binary_to_list(Bin)));
        nomatch -> error({invalid_hex_ascii64, Bin})
    end.

classify_key(Bin) when is_binary(Bin) ->
    case is_hex_ascii(Bin) of
        true ->
            {hex, byte_size(Bin)};
        false ->
            case byte_size(Bin) of
                32 -> {raw, 32};
                _ -> invalid
            end
    end.

is_hex_ascii(Bin) when is_binary(Bin) ->
    (byte_size(Bin) band 1) =:= 0 andalso bin_all_hex(Bin).

bin_all_hex(<<>>) -> true;
bin_all_hex(<<C, Rest/binary>>) -> is_hex_byte(C) andalso bin_all_hex(Rest).

is_hex_byte(C) when C >= $0, C =< $9 -> true;
is_hex_byte(C) when C >= $a, C =< $f -> true;
is_hex_byte(C) when C >= $A, C =< $F -> true;
is_hex_byte(_) -> false.
