-module(damage_node_wallet_http).

-author("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").

-export([init/2]).
-export([content_types_accepted/2, content_types_provided/2]).
-export([from_json/2, to_json/2, allowed_methods/2, is_authorized/2]).
-export([trails/0]).
-ifdef(TEST).
-export([wallet_balances/2, probe/2, wallet_get_summary/1]).
-endif.

-include_lib("kernel/include/logger.hrl").
-include_lib("damage.hrl").

-define(TRAILS_TAG, ["Node Admin", "Wallet"]).
-define(MAX_BODY_BYTES, 65536).
-define(OPS_TABLE, damage_node_wallet_operations).
-define(DEFAULT_ACTIVITY_LIMIT, 50).
-define(MAX_ACTIVITY_LIMIT, 200).
-define(WALLET_READ_TIMEOUT_MS, 10000).
-define(MAX_INVOICE_BYTES, 8192).
-define(MAX_DESCRIPTION_BYTES, 2048).
-define(MAX_SATS, 2100000000000000).

trails() ->
    [
        trail("/api/node_admin/wallet/summary", wallet_summary, get,
            "Truthful Core Lightning node-wallet status, balances and capabilities."),
        trail("/api/node_admin/wallet/damage", wallet_damage, get,
            "Read the node wallet's DAMAGE token balance."),
        trail("/api/node_admin/wallet/activity", wallet_activity, get,
            "Inspectable on-chain transactions, outgoing payments and incoming invoices."),
        trail("/api/node_admin/wallet/address", wallet_address, post,
            "Generate a receive address from the Core Lightning internal wallet."),
        trail("/api/node_admin/wallet/invoice", wallet_invoice, post,
            "Create a Core Lightning receive invoice."),
        trail("/api/node_admin/wallet/decode", wallet_decode, post,
            "Decode and validate a Lightning invoice before payment."),
        trail("/api/node_admin/wallet/pay", wallet_pay, post,
            "Pay a reviewed Lightning invoice with xpay and duplicate reconciliation."),
        trail("/api/node_admin/wallet/channel/preview", wallet_channel_preview, post,
            "Estimate a single channel funding budget without spending."),
        trail("/api/node_admin/wallet/channel/connect", wallet_channel_connect, post,
            "Connect to a reviewed peer; this does not fund a channel."),
        trail("/api/node_admin/wallet/channel/open", wallet_channel_open, post,
            "Fund one explicitly confirmed channel with duplicate protection."),
        trail("/api/node_admin/wallet/withdraw", wallet_withdraw, post,
            "Send an on-chain withdrawal from the Core Lightning internal wallet.")
    ].

trail(Path, Action, Method, Description) ->
    Meta0 = #{
        tags => ?TRAILS_TAG,
        description => Description,
        produces => ["application/json"]
    },
    Meta =
        case Method of
            post -> Meta0#{consumes => ["application/json"]};
            get -> Meta0
        end,
    trails:trail(Path, ?MODULE, #{action => Action}, #{Method => Meta}).

init(Req, Opts) ->
    {cowboy_rest, Req, Opts}.

allowed_methods(Req, State = #{action := Action}) ->
    Methods =
        case Action of
            wallet_summary -> [<<"GET">>];
            wallet_damage -> [<<"GET">>];
            wallet_activity -> [<<"GET">>];
            wallet_address -> [<<"POST">>];
            wallet_invoice -> [<<"POST">>];
            wallet_decode -> [<<"POST">>];
            wallet_pay -> [<<"POST">>];
            wallet_channel_preview -> [<<"POST">>];
            wallet_channel_connect -> [<<"POST">>];
            wallet_channel_open -> [<<"POST">>];
            wallet_withdraw -> [<<"POST">>]
        end,
    {Methods, Req, State}.

content_types_provided(Req, State) ->
    {[{{<<"application">>, <<"json">>, []}, to_json}], Req, State}.

content_types_accepted(Req, State) ->
    {[{{<<"application">>, <<"json">>, '*'}, from_json}], Req, State}.

is_authorized(Req, State) ->
    case damage_http:is_authorized(Req, State) of
        {true, Req1, AuthState} ->
            case maps:get(node_admin, AuthState, false) of
                true ->
                    {true, Req1, AuthState};
                false ->
                    ?LOG_WARNING(
                        "forbidden node wallet request public_key=~p action=~p",
                        [
                            maps:get(public_key, AuthState, undefined),
                            maps:get(action, State, undefined)
                        ]
                    ),
                    {{false, <<"Forbidden">>}, Req1, AuthState}
            end;
        Other ->
            Other
    end.

%% ------------------------------------------------------------------
%% GET endpoints
%% ------------------------------------------------------------------

to_json(Req, #{action := wallet_summary} = State) ->
    safe_json(Req, State, wallet_get_summary(?WALLET_READ_TIMEOUT_MS));
to_json(Req, #{action := wallet_damage} = State) ->
    {Status, Balance} = wallet_damage(),
    reply_json(Status, Req, State, Balance#{observed_at => observed_at()});
to_json(Req0, #{action := wallet_activity} = State) ->
    {Limit0, Req} = qs_int(Req0, <<"limit">>, ?DEFAULT_ACTIVITY_LIMIT),
    Limit = clamp(Limit0, 1, ?MAX_ACTIVITY_LIMIT),
    safe_json(Req, State, wallet_activity(Limit)).

wallet_damage() ->
    Unknown = #{ok => false, account => null, balance_base_units => null,
        decimals => ?DAMAGE_DECIMALS},
    try secrets:node_wallet_address() of
        {ok, <<"ak_", _/binary>> = Account} ->
            Snapshot = Unknown#{account := Account},
            try damage_balance_cache:read_token_balance(Account) of
                {ok, Amount} when is_integer(Amount), Amount >= 0 ->
                    {200, Snapshot#{ok := true, balance_base_units := integer_to_binary(Amount)}};
                _ -> {503, Snapshot}
            catch
                _:_ -> {503, Snapshot}
            end;
        _ -> {503, Unknown}
    catch
        _:_ -> {503, Unknown}
    end.

%% GET reads share a deadline. A timeout stops waiting for the RPC, not
%% the underlying CLN pool worker. Keep all spend preflights sequential.
wallet_get_summary(Timeout) ->
    ObservedAt = observed_at(),
    #{manager := Manager, getinfo := Info, listfunds := Funds,
        listpeerchannels := PeerChannels, feerates := Fees} = read_probes(#{
        manager => fun safe_manager_status/0,
        getinfo => fun damage_cln:getinfo/0,
        listfunds => fun damage_cln:list_funds/0,
        listpeerchannels => fun damage_cln:list_peerchannels/0,
        feerates => fun damage_cln:feerates/0
    }, Timeout),
    summary_result(ObservedAt, Manager, Info, Funds, PeerChannels, Fees).

read_probes(Calls, Timeout) ->
    Reads = maps:map(fun
        (manager, Read) -> Read;
        (Name, Read) -> fun() -> probe(Name, Read) end
    end, Calls),
    Results = damage_wallet_reads:run(Reads, Timeout),
    maps:map(fun(Name, _) ->
        maps:get(Name, Results, missing_probe(Name))
    end, Calls).

missing_probe(manager) -> #{manager => timeout, error => <<"CLN status did not complete.">>};
missing_probe(Name) ->
    #{name => Name, ok => false, kind => transport, error => <<"CLN read did not complete.">>}.

wallet_summary() ->
    ObservedAt = observed_at(),
    Manager = safe_manager_status(),
    Info = probe(getinfo, fun damage_cln:getinfo/0),
    Funds = probe(listfunds, fun damage_cln:list_funds/0),
    PeerChannels = probe(listpeerchannels, fun damage_cln:list_peerchannels/0),
    Fees = probe(feerates, fun damage_cln:feerates/0),
    summary_result(ObservedAt, Manager, Info, Funds, PeerChannels, Fees).

summary_result(ObservedAt, Manager, Info, Funds, PeerChannels, Fees) ->
    WalletState = classify_wallet_state(Manager, Info, Funds, PeerChannels, Fees),
    Balances = wallet_balances(Funds, PeerChannels),
    Node = node_snapshot(Info),
    Warnings = node_warnings(Info),
    Sources = #{getinfo => public_probe(Info), listfunds => public_probe(Funds),
        listpeerchannels => public_probe(PeerChannels), feerates => public_probe(Fees)},
    Issues = damage_cln_read_health:issues(Sources),
    Capabilities0 = wallet_capabilities(WalletState, Info, Funds, PeerChannels, Balances),
    Capabilities = case WalletState of
        degraded -> Capabilities0#{reason => damage_cln_read_health:reason(Issues)};
        _ -> Capabilities0
    end,
    #{
        ok => probe_ok(Info),
        observed_at => ObservedAt,
        observed_at_unix => erlang:system_time(second),
        wallet_state => WalletState,
        status_label => state_label(WalletState),
        manager => Manager,
        node => Node,
        warnings => Warnings,
        balances => Balances,
        capabilities => Capabilities,
        fee_estimates => probe_data_or_null(Fees),
        health_issues => Issues,
        sources => Sources
    }.

wallet_activity(Limit) ->
    #{listtransactions := Transactions, listpays := Pays, listinvoices := Invoices} =
        read_probes(#{
            listtransactions => fun damage_cln:list_transactions/0,
            listpays => fun damage_cln:list_pays/0,
            listinvoices => fun() ->
                damage_cln:list_all_invoices(#{page_limit => Limit, order => desc})
            end
        }, ?WALLET_READ_TIMEOUT_MS),
    #{
        ok => probe_ok(Transactions) orelse probe_ok(Pays) orelse probe_ok(Invoices),
        observed_at => observed_at(),
        limit => Limit,
        onchain => limit_rows(extract_rows(Transactions, transactions), Limit),
        outgoing_payments => limit_rows(extract_rows(Pays, pays), Limit),
        incoming_invoices => limit_rows(extract_invoice_rows(Invoices), Limit),
        sources => #{
            listtransactions => public_probe(Transactions),
            listpays => public_probe(Pays),
            listinvoices => public_probe(Invoices)
        }
    }.

%% ------------------------------------------------------------------
%% POST endpoints
%% ------------------------------------------------------------------

from_json(Req0, State = #{action := wallet_channel_preview}) ->
    with_json_body(Req0, State, fun(Data, Req) -> channel_preview(Data, Req, State) end);
from_json(Req0, State = #{action := wallet_channel_open}) ->
    with_json_body(Req0, State, fun(Data, Req) -> channel_open(Data, Req, State) end);
from_json(Req0, State = #{action := wallet_channel_connect}) ->
    with_json_body(Req0, State, fun(Data, Req) -> channel_connect(Data, Req, State) end);
from_json(Req0, State = #{action := wallet_address}) ->
    with_json_body(Req0, State, fun(Data, Req) -> create_address(Data, Req, State) end);
from_json(Req0, State = #{action := wallet_invoice}) ->
    with_json_body(Req0, State, fun(Data, Req) -> create_invoice(Data, Req, State) end);
from_json(Req0, State = #{action := wallet_decode}) ->
    with_json_body(Req0, State, fun(Data, Req) -> decode_invoice(Data, Req, State) end);
from_json(Req0, State = #{action := wallet_pay}) ->
    with_json_body(Req0, State, fun(Data, Req) -> pay_invoice(Data, Req, State) end);
from_json(Req0, State = #{action := wallet_withdraw}) ->
    with_json_body(Req0, State, fun(Data, Req) -> withdraw(Data, Req, State) end).

%% Channel funding is single-shot and explicit. A timeout is NOT a rejection.
channel_preview(Data, Req, State) ->
    case damage_node_wallet_channel:input(Data) of
        {ok, Params} ->
            Plan = damage_node_wallet_channel:plan(Params, wallet_summary()),
            reply_json(200, Req, State, Plan);
        {error, _} ->
            error_reply(400, Req, State, invalid_channel_request,
                <<"Provide a valid peer, whole-sat amount, wallet holdback and fee allowance.">>)
    end.

channel_connect(Data, Req, State) ->
    Peer = maps:get(<<"peer">>, Data, <<>>),
    case damage_node_wallet_channel:peer_id(Peer) of
        {ok, NodeId} ->
            Result = try damage_cln:connect_peer(Peer)
                catch Class:Reason -> {error, {Class, Reason}} end,
            case rpc_outcome(Result) of
                {ok, Map} when is_map(Map) ->
                    reply_json(200, Req, State, #{ok => true, node_id => NodeId,
                        message => <<"Peer connected. No channel funds have been committed.">>});
                {ok, _} ->
                    error_reply(502, Req, State, invalid_connect_response,
                        <<"CLN did not return a valid connection result. No funding was attempted.">>);
                {error, Kind, Why} -> rpc_error_reply(Kind, Why, Req, State)
            end;
        _ -> error_reply(400, Req, State, invalid_peer,
            <<"Enter a compressed node public key, optionally followed by @host:port.">>)
    end.

channel_open(Data, Req, State) ->
    Key = maps:get(<<"idempotency_key">>, Data, undefined),
    KeyOk = is_binary(Key) andalso byte_size(Key) >= 16 andalso
        byte_size(Key) =< 128 andalso valid_operation_key(Key),
    case {maps:get(<<"confirmed">>, Data, false), KeyOk,
            damage_node_wallet_channel:input(Data)} of
        {true, true, {ok, Params}} ->
            %% Serialize channel funding on this node. Do not queue or retry a broadcast.
            Lock = {{?MODULE, channel_funding}, self()},
            case global:trans(Lock, fun() ->
                channel_open_once(Params, Key, Req, State)
            end, [node()], 0) of
                aborted -> error_reply(409, Req, State, channel_funding_busy,
                    <<"Another channel funding request is running. Inspect it before submitting another.">>);
                Reply -> Reply
            end;
        {false, _, _} -> error_reply(400, Req, State, confirmation_required,
            <<"Review the funding plan and explicitly confirm it first.">>);
        _ -> error_reply(400, Req, State, invalid_channel_request,
            <<"A confirmed, valid channel request and stable operation key are required.">>)
    end.

channel_open_once(Params, Key, Req, State) ->
    Fingerprint = operation_fingerprint({channel_funding,
        maps:get(public_key, State, undefined), Params}),
    case claim_operation(Key, channel_funding, Fingerprint) of
        {cached, Receipt} -> replay_receipt(Receipt, Req, State);
        pending -> error_reply(409, Req, State, operation_pending,
            <<"This funding operation is already running. Do not submit with a new key.">>);
        conflict -> error_reply(409, Req, State, idempotency_key_conflict,
            <<"This operation key belongs to different reviewed inputs.">>);
        claimed ->
            Plan = damage_node_wallet_channel:plan(Params, wallet_summary()),
            case maps:get(affordable_estimate, Plan) of
                false ->
                    cancel_operation(Key),
                    reply_json(409, Req, State, Plan#{ok => false,
                        error => channel_funding_blocked,
                        message => maps:get(blocking_reason, Plan)});
                true -> submit_channel(Params, Key, Req, State)
            end
    end.

submit_channel(Params, Key, Req, State) ->
    NodeId = maps:get(node_id, Params),
    Amount = maps:get(amount_sats, Params),
    Opts = maps:with([feerate, announce, minconf], Params),
    Result = try damage_cln:wallet_fundchannel(NodeId, Amount, Opts)
        catch Class:Why -> {error, {Class, Why}} end,
    Base = #{operation => channel_funding, operation_id => operation_id(<<"channel">>),
        idempotency_key => Key, node_id => NodeId, amount_sats => Amount,
        announce => maps:get(announce, Params), observed_at => observed_at()},
    {Status, Receipt} = case rpc_outcome(Result) of
        {ok, Map} when is_map(Map) ->
            Txid = map_value(txid, Map, undefined),
            case valid_channel_txid(Txid) of
                true -> {202, Base#{ok => true, state => pending, txid => Txid,
                    channel_id => map_value(channel_id, Map, null),
                    message => <<"Funding transaction broadcast. The channel is not yet usable; inspect confirmations and CHANNELD_NORMAL.">>}};
                false -> channel_unknown(Base)
            end;
        {error, rpc, Reason} ->
            %% Only explicit pre-submission failures are safe to call rejected.
            %% Generic errors and broadcast failures may need reconciliation too.
            case definitive_channel_rejection(Reason) of
                true -> {422, Base#{ok => false, state => failed, error => cln_rejected,
                    reason => Reason, message => <<"CLN rejected funding. Review the peer minimum, available funds and CLN reserve; no automatic retry was made.">>}};
                false -> channel_unknown(Base#{reason => Reason})
            end;
        _ -> channel_unknown(Base)
    end,
    finish_operation(Key, Receipt),
    audit(State, channel_funding, maps:get(operation_id, Receipt), maps:get(state, Receipt), NodeId),
    reply_json(Status, Req, State, Receipt).

definitive_channel_rejection(Reason) ->
    Response = map_value(response, Reason, #{}),
    lists:member(map_value(code, Response, undefined), [-32602, 300, 301, 302, 304, 313]).

valid_channel_txid(Txid) when is_binary(Txid), byte_size(Txid) =:= 64 ->
    re:run(Txid, <<"^[0-9a-fA-F]{64}$">>, [{capture, none}]) =:= match;
valid_channel_txid(_) -> false.

channel_unknown(Base) ->
    {502, Base#{ok => false, state => unknown, error => funding_outcome_unknown,
        message => <<"Funding outcome is unknown. Do not retry or change the operation key. Inspect listpeerchannels, listfunds and listtransactions first.">>}}.

create_address(Data, Req, State) ->
    Type0 = body_bin(Data, <<"address_type">>, <<"bech32">>),
    Type = lower_bin(Type0),
    case lists:member(Type, [<<"bech32">>, <<"p2tr">>, <<"all">>]) of
        false ->
            error_reply(400, Req, State, invalid_address_type,
                <<"address_type must be bech32, p2tr, or all">>);
        true ->
            case rpc_outcome(damage_cln:newaddr(Type)) of
                {ok, Result} ->
                    OperationId = operation_id(<<"address">>),
                    audit(State, address, OperationId, complete, Type),
                    reply_json(201, Req, State, #{
                        ok => true,
                        operation_id => OperationId,
                        observed_at => observed_at(),
                        address_type => Type,
                        recommended_for_message_signing => Type =:= <<"bech32">>,
                        result => Result
                    });
                {error, Kind, Reason} ->
                    rpc_error_reply(Kind, Reason, Req, State)
            end
    end.

create_invoice(Data, Req, State) ->
    Amount = body_int(Data, <<"amount_sats">>, -1),
    Description = body_bin(Data, <<"description">>, <<"DamageBDD node wallet receive">>),
    Expiry = body_int(Data, <<"expiry_seconds">>, 3600),
    case validate_receive_invoice(Amount, Description, Expiry) of
        ok ->
            OperationId = operation_id(<<"invoice">>),
            Label = <<"node-wallet:", OperationId/binary>>,
            Result0 = damage_cln:create_invoice(Amount * 1000, Description, Expiry, Label),
            case rpc_outcome(Result0) of
                {ok, Result} ->
                    audit(State, invoice, OperationId, complete, map_value(payment_hash, Result, <<>>)),
                    reply_json(201, Req, State, #{
                        ok => true,
                        operation_id => OperationId,
                        observed_at => observed_at(),
                        amount_sats => Amount,
                        expiry_seconds => Expiry,
                        label => Label,
                        result => Result,
                        warnings => invoice_warnings(Result)
                    });
                {error, Kind, Reason} ->
                    rpc_error_reply(Kind, Reason, Req, State)
            end;
        {error, Code, Message} ->
            error_reply(400, Req, State, Code, Message)
    end.

decode_invoice(Data, Req, State) ->
    Invoice = body_bin(Data, <<"invoice">>, <<>>),
    AmountOverride = optional_positive_int(Data, <<"amount_sats">>),
    case decode_for_review(Invoice, AmountOverride) of
        {ok, Review, Decoded} ->
            reply_json(200, Req, State, #{
                ok => true,
                observed_at => observed_at(),
                review => Review,
                decoded => Decoded
            });
        {error, Code, Message, Details} ->
            reply_json(422, Req, State, #{
                ok => false,
                error => Code,
                message => Message,
                details => Details,
                observed_at => observed_at()
            })
    end.

pay_invoice(Data, Req, State) ->
    Invoice = body_bin(Data, <<"invoice">>, <<>>),
    Confirmed = body_bool(Data, <<"confirmed">>, false),
    IdempotencyKey = body_bin(Data, <<"idempotency_key">>, <<>>),
    AmountOverride = optional_positive_int(Data, <<"amount_sats">>),
    MaxFeeSats = body_int(Data, <<"maxfee_sats">>, 10),
    RetryFor = body_int(Data, <<"retry_for_seconds">>, 60),
    MaxDelay = body_int(Data, <<"maxdelay_blocks">>, 144),
    case validate_payment_controls(Confirmed, IdempotencyKey, MaxFeeSats, RetryFor, MaxDelay) of
        ok ->
            pay_invoice_validated(
                Invoice,
                AmountOverride,
                MaxFeeSats,
                RetryFor,
                MaxDelay,
                IdempotencyKey,
                Req,
                State
            );
        {error, Code, Message} ->
            error_reply(400, Req, State, Code, Message)
    end.

pay_invoice_validated(
    Invoice,
    AmountOverride,
    MaxFeeSats,
    RetryFor,
    MaxDelay,
    IdempotencyKey,
    Req,
    State
) ->
    case decode_for_payment(Invoice, AmountOverride) of
        {ok, Review, _Decoded} ->
            PaymentHash = maps:get(payment_hash, Review),
            case payment_preflight(PaymentHash) of
                {complete, Record} ->
                    reply_json(200, Req, State, #{
                        ok => true,
                        state => complete,
                        already_complete => true,
                        message => <<"This payment hash is already complete; no second payment was sent.">>,
                        observed_at => observed_at(),
                        payment_hash => PaymentHash,
                        payment => Record
                    });
                {pending, Record} ->
                    reply_json(409, Req, State, #{
                        ok => false,
                        state => pending,
                        error => payment_already_pending,
                        message => <<"A payment with this hash is already pending. Inspect it before retrying.">>,
                        observed_at => observed_at(),
                        payment_hash => PaymentHash,
                        payment => Record
                    });
                {error, Reason} ->
                    error_reply(503, Req, State, payment_state_unavailable, Reason);
                _ ->
                    execute_payment(
                        Invoice,
                        Review,
                        AmountOverride,
                        MaxFeeSats,
                        RetryFor,
                        MaxDelay,
                        IdempotencyKey,
                        Req,
                        State
                    )
            end;
        {error, Code, Message, Details} ->
            reply_json(422, Req, State, #{
                ok => false,
                error => Code,
                message => Message,
                details => Details,
                observed_at => observed_at()
            })
    end.

execute_payment(
    Invoice,
    Review,
    AmountOverride,
    MaxFeeSats,
    RetryFor,
    MaxDelay,
    IdempotencyKey,
    Req,
    State
) ->
    Fingerprint = operation_fingerprint({lightning_payment, Invoice, AmountOverride,
        MaxFeeSats, RetryFor, MaxDelay}),
    case claim_operation(IdempotencyKey, lightning_payment, Fingerprint) of
        {cached, Receipt} ->
            replay_receipt(Receipt, Req, State);
        pending ->
            error_reply(409, Req, State, operation_pending,
                <<"This operation is already in progress. Refresh activity before retrying.">>);
        conflict ->
            error_reply(409, Req, State, idempotency_key_conflict,
                <<"This idempotency key belongs to a different reviewed operation. Review again to create a new key.">>);
        claimed ->
            case ensure_wallet_capability(send_lightning) of
                {ok, _Summary} ->
                    execute_payment_claimed(
                        Invoice,
                        Review,
                        AmountOverride,
                        MaxFeeSats,
                        RetryFor,
                        MaxDelay,
                        IdempotencyKey,
                        Req,
                        State
                    );
                {error, Summary} ->
                    cancel_operation(IdempotencyKey),
                    capability_error_reply(send_lightning, Summary, Req, State)
            end
    end.

execute_payment_claimed(
    Invoice,
    Review,
    AmountOverride,
    MaxFeeSats,
    RetryFor,
    MaxDelay,
    IdempotencyKey,
    Req,
    State
) ->
    OperationId = operation_id(<<"pay">>),
    PaymentHash = maps:get(payment_hash, Review),
    Opts0 = #{
        maxfee => MaxFeeSats * 1000,
        retry_for => RetryFor,
        maxdelay => MaxDelay
    },
    Opts =
        case maps:get(requires_amount, Review, false) of
            true -> Opts0#{amount_msat => AmountOverride * 1000};
            false -> Opts0
        end,
    PayResult = damage_cln:xpay_invoice(Invoice, Opts),
    Reconciled = reconcile_payment(PaymentHash, PayResult),
    Receipt = payment_receipt(OperationId, IdempotencyKey, Review, MaxFeeSats, Reconciled),
    finish_operation(IdempotencyKey, Receipt),
    ReceiptState = maps:get(state, Receipt),
    audit(State, lightning_payment, OperationId, ReceiptState, PaymentHash),
    case ReceiptState of
        complete -> reply_json(200, Req, State, Receipt);
        pending -> reply_json(202, Req, State, Receipt);
        failed -> reply_json(422, Req, State, Receipt);
        unknown -> reply_json(502, Req, State, Receipt)
    end.

withdraw(Data, Req, State) ->
    Destination = body_bin(Data, <<"destination">>, <<>>),
    AmountValue = body_value(Data, <<"amount_sats">>, undefined),
    Feerate = body_bin(Data, <<"feerate">>, <<"normal">>),
    MinConf = body_int(Data, <<"minconf">>, 1),
    Confirmed = body_bool(Data, <<"confirmed">>, false),
    IdempotencyKey = body_bin(Data, <<"idempotency_key">>, <<>>),
    case validate_withdrawal(Destination, AmountValue, Feerate, MinConf, Confirmed, IdempotencyKey) of
        {ok, Amount} ->
            claim_withdrawal(
                Destination,
                Amount,
                Feerate,
                MinConf,
                IdempotencyKey,
                Req,
                State
            );
        {error, Code, Message} ->
            error_reply(400, Req, State, Code, Message)
    end.

claim_withdrawal(Destination, Amount, Feerate, MinConf, IdempotencyKey, Req, State) ->
    Fingerprint = operation_fingerprint({onchain_withdrawal, Destination, Amount, Feerate, MinConf}),
    case claim_operation(IdempotencyKey, onchain_withdrawal, Fingerprint) of
        {cached, Receipt} ->
            replay_receipt(Receipt, Req, State);
        pending ->
            error_reply(409, Req, State, operation_pending,
                <<"This withdrawal is already in progress. Inspect activity before retrying.">>);
        conflict ->
            error_reply(409, Req, State, idempotency_key_conflict,
                <<"This idempotency key belongs to a different reviewed operation. Review again to create a new key.">>);
        claimed ->
            case ensure_wallet_capability(send_onchain) of
                {ok, _Summary} ->
                    execute_withdrawal(
                        Destination,
                        Amount,
                        Feerate,
                        MinConf,
                        IdempotencyKey,
                        Req,
                        State
                    );
                {error, Summary} ->
                    cancel_operation(IdempotencyKey),
                    capability_error_reply(send_onchain, Summary, Req, State)
            end
    end.

execute_withdrawal(Destination, Amount, Feerate, MinConf, IdempotencyKey, Req, State) ->
    OperationId = operation_id(<<"withdraw">>),
    Result0 = damage_cln:withdraw(Destination, Amount, #{feerate => Feerate, minconf => MinConf}),
    Receipt0 = #{
        ok => false,
        operation_id => OperationId,
        idempotency_key => IdempotencyKey,
        observed_at => observed_at(),
        destination => Destination,
        amount_sats => Amount,
        feerate => Feerate,
        minconf => MinConf
    },
    case rpc_outcome(Result0) of
        {ok, Result} ->
            Txid = map_value(txid, Result, <<>>),
            Verification = verify_withdrawal(Txid),
            Receipt = Receipt0#{
                ok => true,
                state => complete,
                message => <<"Core Lightning accepted and broadcast the withdrawal.">>,
                txid => Txid,
                result => Result,
                verification => Verification
            },
            finish_operation(IdempotencyKey, Receipt),
            audit(State, onchain_withdrawal, OperationId, complete, Txid),
            reply_json(200, Req, State, Receipt);
        {error, rpc, Reason} ->
            Receipt = Receipt0#{
                state => failed,
                error => withdrawal_rejected,
                message => <<"Core Lightning rejected the withdrawal before a transaction was returned.">>,
                reason => Reason
            },
            finish_operation(IdempotencyKey, Receipt),
            audit(State, onchain_withdrawal, OperationId, failed, Reason),
            reply_json(422, Req, State, Receipt);
        {error, transport, Reason} ->
            Receipt = Receipt0#{
                state => unknown,
                error => withdrawal_outcome_unknown,
                message => <<"The CLN response was interrupted. Do not submit again until listtransactions is inspected for the transaction.">>,
                reason => Reason,
                verification => verify_withdrawal(<<>>)
            },
            finish_operation(IdempotencyKey, Receipt),
            audit(State, onchain_withdrawal, OperationId, unknown, Reason),
            reply_json(502, Req, State, Receipt)
    end.

%% ------------------------------------------------------------------
%% Payment validation and reconciliation
%% ------------------------------------------------------------------

decode_for_review(Invoice, _AmountOverride) when not is_binary(Invoice); byte_size(Invoice) =:= 0 ->
    {error, missing_invoice, <<"Paste a Lightning BOLT11 invoice first.">>, #{}};
decode_for_review(Invoice, _AmountOverride) when byte_size(Invoice) > ?MAX_INVOICE_BYTES ->
    {error, invoice_too_large, <<"The invoice is larger than the supported limit.">>, #{}};
decode_for_review(Invoice, AmountOverride) ->
    case rpc_outcome(damage_cln:decode_invoice(Invoice)) of
        {ok, Decoded} ->
            Review0 = invoice_review(Decoded, AmountOverride),
            Errors = maps:get(validation_errors, Review0, []),
            BlockingErrors = [Error || Error <- Errors, Error =/= amount_required],
            Review = maps:remove(validation_errors, Review0),
            case BlockingErrors of
                [] -> {ok, Review, Decoded};
                _ ->
                    {error, invalid_invoice, <<"The invoice cannot be paid safely.">>, #{
                        validation_errors => BlockingErrors,
                        review => Review,
                        decoded => Decoded
                    }}
            end;
        {error, _Kind, Reason} ->
            {error, decode_failed, <<"Core Lightning could not decode this invoice.">>, #{reason => Reason}}
    end.

decode_for_payment(Invoice, _AmountOverride) when not is_binary(Invoice); byte_size(Invoice) =:= 0 ->
    {error, missing_invoice, <<"Paste a Lightning BOLT11 invoice first.">>, #{}};
decode_for_payment(Invoice, _AmountOverride) when byte_size(Invoice) > ?MAX_INVOICE_BYTES ->
    {error, invoice_too_large, <<"The invoice is larger than the supported limit.">>, #{}};
decode_for_payment(Invoice, AmountOverride) ->
    case rpc_outcome(damage_cln:decode_invoice(Invoice)) of
        {ok, Decoded} ->
            Review = invoice_review(Decoded, AmountOverride),
            Errors = maps:get(validation_errors, Review, []),
            case Errors of
                [] -> {ok, maps:remove(validation_errors, Review), Decoded};
                _ ->
                    {error, invalid_invoice, <<"The invoice cannot be paid safely.">>, #{
                        validation_errors => Errors,
                        review => Review,
                        decoded => Decoded
                    }}
            end;
        {error, _Kind, Reason} ->
            {error, decode_failed, <<"Core Lightning could not decode this invoice.">>, #{reason => Reason}}
    end.

invoice_review(Decoded, AmountOverride) ->
    Type = lower_bin(to_binary(map_value(type, Decoded, <<>>))),
    ValidValue = map_value(valid, Decoded, true),
    Valid = ValidValue =/= false,
    AmountMsat0 = amount_msat(map_value(amount_msat, Decoded, undefined)),
    RequiresAmount = AmountMsat0 =:= undefined orelse AmountMsat0 =:= 0,
    OverrideMsat =
        case AmountOverride of
            I when is_integer(I), I > 0 -> I * 1000;
            _ -> undefined
        end,
    PayableAmount =
        case RequiresAmount of
            true -> OverrideMsat;
            false -> AmountMsat0
        end,
    CreatedAt = integer_value(map_value(created_at, Decoded, 0), 0),
    Expiry = integer_value(map_value(expiry, Decoded, 3600), 3600),
    ExpiresAt = integer_value(map_value(expires_at, Decoded, CreatedAt + Expiry), CreatedAt + Expiry),
    Now = erlang:system_time(second),
    Expired = ExpiresAt > 0 andalso Now >= ExpiresAt,
    PaymentHash = to_binary(map_value(payment_hash, Decoded, <<>>)),
    Errors0 = [],
    Errors1 = add_error(not Valid, invoice_marked_invalid, Errors0),
    Errors2 = add_error(not is_bolt11_type(Type), unsupported_invoice_type, Errors1),
    Errors3 = add_error(Expired, invoice_expired, Errors2),
    Errors4 = add_error(byte_size(PaymentHash) =/= 64, missing_payment_hash, Errors3),
    Errors5 = add_error(RequiresAmount andalso OverrideMsat =:= undefined,
        amount_required, Errors4),
    #{
        type => Type,
        valid => Valid,
        payment_hash => PaymentHash,
        destination => map_value(payee, Decoded, map_value(destination, Decoded, null)),
        description => map_value(description, Decoded, null),
        created_at => CreatedAt,
        expiry_seconds => Expiry,
        expires_at => ExpiresAt,
        expired => Expired,
        amount_msat => AmountMsat0,
        amount_sats => msat_to_sats_or_null(AmountMsat0),
        requires_amount => RequiresAmount,
        payable_amount_msat => PayableAmount,
        payable_amount_sats => msat_to_sats_or_null(PayableAmount),
        validation_errors => lists:reverse(Errors5)
    }.

is_bolt11_type(<<>>) -> true;
is_bolt11_type(Type) -> binary:match(Type, <<"bolt11">>) =/= nomatch.

add_error(true, Error, Errors) -> [Error | Errors];
add_error(false, _Error, Errors) -> Errors.

validate_payment_controls(false, _Key, _MaxFee, _Retry, _Delay) ->
    {error, confirmation_required, <<"Review the decoded invoice and confirm the payment before sending.">>};
validate_payment_controls(true, Key, _MaxFee, _Retry, _Delay) when byte_size(Key) < 16 ->
    {error, invalid_idempotency_key, <<"A stable idempotency key of at least 16 characters is required.">>};
validate_payment_controls(true, Key, _MaxFee, _Retry, _Delay) when byte_size(Key) > 128 ->
    {error, invalid_idempotency_key, <<"The idempotency key is too long.">>};
validate_payment_controls(true, Key, _MaxFee, _Retry, _Delay) ->
    case valid_operation_key(Key) of
        false ->
            {error, invalid_idempotency_key,
                <<"The idempotency key may contain letters, numbers, colon, underscore, and hyphen only.">>};
        true ->
            validate_payment_limits(_MaxFee, _Retry, _Delay)
    end.

validate_payment_limits(MaxFee, _Retry, _Delay) when MaxFee < 0; MaxFee > 10000000 ->
    {error, invalid_maxfee, <<"maxfee_sats must be between 0 and 10,000,000 sats.">>};
validate_payment_limits(_MaxFee, Retry, _Delay) when Retry < 1; Retry > 300 ->
    {error, invalid_retry_window, <<"retry_for_seconds must be between 1 and 300 seconds.">>};
validate_payment_limits(_MaxFee, _Retry, Delay) when Delay < 1; Delay > 2016 ->
    {error, invalid_maxdelay, <<"maxdelay_blocks must be between 1 and 2016 blocks.">>};
validate_payment_limits(_MaxFee, _Retry, _Delay) -> ok.

payment_preflight(PaymentHash) ->
    case rpc_outcome(damage_cln:list_pays(#{payment_hash => PaymentHash})) of
        {ok, Result} -> payment_state(Result);
        {error, _Kind, Reason} -> {error, normalize_error(Reason)}
    end.

payment_state(Result) ->
    Pays = map_list(pays, Result),
    Complete = [P || P <- Pays, status_is(P, <<"complete">>)],
    Pending = [P || P <- Pays, status_is(P, <<"pending">>)],
    Failed = [P || P <- Pays, status_is(P, <<"failed">>)],
    case {Complete, Pending, Failed} of
        {[P | _], _, _} -> {complete, P};
        {[], [P | _], _} -> {pending, P};
        {[], [], [P | _]} -> {failed, P};
        _ -> none
    end.

status_is(Map, Expected) ->
    lower_bin(to_binary(map_value(status, Map, <<>>))) =:= Expected.

reconcile_payment(PaymentHash, PayResult) ->
    PayOutcome = rpc_outcome(PayResult),
    case payment_preflight(PaymentHash) of
        {complete, Record} -> #{state => complete, payment => Record, xpay => outcome_value(PayOutcome)};
        {pending, Record} -> #{state => pending, payment => Record, xpay => outcome_value(PayOutcome)};
        {failed, Record} -> #{state => failed, payment => Record, xpay => outcome_value(PayOutcome)};
        none ->
            case PayOutcome of
                {ok, Result} ->
                    case map_value(payment_preimage, Result, undefined) of
                        undefined -> #{state => unknown, xpay => Result};
                        _ -> #{state => complete, xpay => Result}
                    end;
                {error, rpc, Reason} -> #{state => failed, error => Reason};
                {error, transport, Reason} -> #{state => unknown, error => Reason}
            end;
        {error, Reason} ->
            case PayOutcome of
                {ok, Result} ->
                    case map_value(payment_preimage, Result, undefined) of
                        undefined -> #{state => unknown, xpay => Result, reconciliation_error => Reason};
                        _ -> #{state => complete, xpay => Result, reconciliation_error => Reason}
                    end;
                {error, _Kind, PayError} -> #{state => unknown, error => PayError, reconciliation_error => Reason}
            end
    end.

outcome_value({ok, Value}) -> Value;
outcome_value({error, Kind, Reason}) -> #{ok => false, kind => Kind, reason => Reason}.

payment_receipt(OperationId, IdempotencyKey, Review, MaxFeeSats, Reconciled) ->
    State = maps:get(state, Reconciled, unknown),
    Message =
        case State of
            complete -> <<"The Lightning payment completed and was reconciled by payment hash.">>;
            pending -> <<"The payment remains pending. Do not send it again; refresh activity to reconcile it.">>;
            failed -> <<"Core Lightning reports the payment failed. Review the failure before making a new attempt.">>;
            unknown -> <<"The final payment state is unknown. Do not retry until listpays is inspected by payment hash.">>
        end,
    #{
        ok => State =:= complete,
        state => State,
        message => Message,
        operation_id => OperationId,
        idempotency_key => IdempotencyKey,
        observed_at => observed_at(),
        payment_hash => maps:get(payment_hash, Review),
        amount_sats => maps:get(payable_amount_sats, Review, null),
        maxfee_sats => MaxFeeSats,
        reconciliation => Reconciled
    }.

%% ------------------------------------------------------------------
%% Withdrawal validation and verification
%% ------------------------------------------------------------------

validate_withdrawal(_Dest, _Amount, _Fee, _MinConf, false, _Key) ->
    {error, confirmation_required, <<"Review the destination, amount and fee policy before broadcasting.">>};
validate_withdrawal(Dest, _Amount, _Fee, _MinConf, true, _Key) when byte_size(Dest) < 14; byte_size(Dest) > 128 ->
    {error, invalid_destination, <<"Enter a valid Bitcoin address.">>};
validate_withdrawal(_Dest, _Amount, _Fee, _MinConf, true, Key) when byte_size(Key) < 16; byte_size(Key) > 128 ->
    {error, invalid_idempotency_key, <<"A stable idempotency key between 16 and 128 characters is required.">>};
validate_withdrawal(Dest, AmountValue, Fee, MinConf, true, Key) ->
    case {looks_like_bitcoin_address(Dest), parse_withdraw_amount(AmountValue),
        valid_feerate(Fee), MinConf >= 0 andalso MinConf =< 1000, valid_operation_key(Key)} of
        {false, _, _, _, _} ->
            {error, invalid_destination, <<"The destination does not look like a supported Bitcoin address.">>};
        {_, {error, _}, _, _, _} ->
            {error, invalid_amount, <<"amount_sats must be a positive integer or the word all.">>};
        {_, _, false, _, _} ->
            {error, invalid_feerate, <<"Use urgent, normal, slow, minimum, or a numeric perkw/perkb fee rate.">>};
        {_, _, _, false, _} ->
            {error, invalid_minconf, <<"minconf must be between 0 and 1000.">>};
        {_, _, _, _, false} ->
            {error, invalid_idempotency_key,
                <<"The idempotency key may contain letters, numbers, colon, underscore, and hyphen only.">>};
        {true, {ok, Amount}, true, true, true} ->
            {ok, Amount}
    end.

parse_withdraw_amount(<<"all">>) -> {ok, <<"all">>};
parse_withdraw_amount("all") -> {ok, <<"all">>};
parse_withdraw_amount(all) -> {ok, <<"all">>};
parse_withdraw_amount(I) when is_integer(I), I > 0, I =< ?MAX_SATS -> {ok, I};
parse_withdraw_amount(B) when is_binary(B) ->
    case lower_bin(trim_bin(B)) of
        <<"all">> -> {ok, <<"all">>};
        Digits ->
            try binary_to_integer(Digits) of
                I when I > 0, I =< ?MAX_SATS -> {ok, I};
                _ -> {error, invalid}
            catch
                _:_ -> {error, invalid}
            end
    end;
parse_withdraw_amount(_) -> {error, invalid}.

looks_like_bitcoin_address(Address) ->
    A = lower_bin(Address),
    lists:any(fun(Prefix) -> has_prefix(A, Prefix) end,
        [<<"bc1">>, <<"tb1">>, <<"bcrt1">>, <<"1">>, <<"3">>, <<"m">>, <<"n">>, <<"2">>]).

valid_feerate(Fee0) ->
    Fee = lower_bin(trim_bin(Fee0)),
    case lists:member(Fee, [<<"urgent">>, <<"normal">>, <<"slow">>, <<"minimum">>]) of
        true -> true;
        false ->
            case re:run(Fee, <<"^[0-9]+(perkw|perkb)$">>, [{capture, none}]) of
                match -> true;
                nomatch -> false
            end
    end.

verify_withdrawal(<<>>) ->
    #{ok => false, state => unknown, message => <<"No txid was returned; inspect listtransactions before retrying.">>};
verify_withdrawal(Txid) ->
    case rpc_outcome(damage_cln:list_transactions()) of
        {ok, Result} ->
            Rows = map_list(transactions, Result),
            Matches = [R || R <- Rows, to_binary(map_value(hash, R, map_value(txid, R, <<>>))) =:= Txid],
            case Matches of
                [Tx | _] -> #{ok => true, state => observed, transaction => Tx};
                [] -> #{ok => false, state => not_yet_observed,
                    message => <<"CLN returned a txid, but it was not yet present in listtransactions.">>}
            end;
        {error, _Kind, Reason} ->
            #{ok => false, state => unavailable, error => Reason}
    end.

ensure_wallet_capability(Capability) ->
    Summary = wallet_summary(),
    Capabilities = maps:get(capabilities, Summary, #{}),
    case maps:get(Capability, Capabilities, false) of
        true -> {ok, Summary};
        false -> {error, Summary}
    end.

capability_error_reply(Capability, Summary, Req, State) ->
    reply_json(409, Req, State, #{
        ok => false,
        state => maps:get(wallet_state, Summary, unavailable),
        error => capability_unavailable,
        capability => Capability,
        message => capability_message(Capability, Summary),
        observed_at => maps:get(observed_at, Summary, observed_at()),
        sources => maps:get(sources, Summary, #{})
    }).

capability_message(Capability, Summary) ->
    Capabilities = maps:get(capabilities, Summary, #{}),
    case maps:get(reason, Capabilities, null) of
        Reason when is_binary(Reason), byte_size(Reason) > 0 -> Reason;
        _ ->
            Balances = maps:get(balances, Summary, #{}),
            case Capability of
                send_onchain ->
                    Onchain = maps:get(onchain, Balances, #{}),
                    case maps:get(source_available, Onchain, false) of
                        true -> <<"No confirmed, unreserved on-chain funds are currently available to send.">>;
                        false -> <<"The on-chain wallet balance source is unavailable, so sending is disabled.">>
                    end;
                send_lightning ->
                    Lightning = maps:get(lightning, Balances, #{}),
                    case maps:get(source_available, Lightning, false) of
                        true -> <<"No spendable Lightning channel balance is currently reported.">>;
                        false -> <<"Lightning channel capacity is unavailable, so sending is disabled.">>
                    end;
                _ -> <<"The requested wallet capability is not available in the current CLN state.">>
            end
    end.

%% ------------------------------------------------------------------
%% Summary helpers
%% ------------------------------------------------------------------

safe_manager_status() ->
    try damage_cln:status() of
        M when is_map(M) -> M;
        Other -> #{manager => unknown, error => normalize_error(Other)}
    catch
        Class:Reason -> #{manager => down, error => normalize_error({Class, Reason})}
    end.

classify_wallet_state(#{manager := timeout}, _, _, _, _) -> unavailable;
classify_wallet_state(Manager, Info, Funds, PeerChannels, Fees) ->
    Enabled = map_value(enabled, Manager, false),
    Configured = map_value(core_configured, Manager, false),
    Pool = map_value(cln_pool, Manager, false),
    case {Enabled, Configured, Pool, probe_ok(Info)} of
        {false, _, _, _} -> disabled;
        {true, false, _, _} -> unconfigured;
        {true, true, false, _} -> unavailable;
        {true, true, true, false} -> unavailable;
        {true, true, true, true} ->
            case node_warnings(Info) of
                [] ->
                    case probe_ok(Funds) andalso probe_ok(PeerChannels) andalso probe_ok(Fees) of
                        true -> ready;
                        false -> degraded
                    end;
                _ -> syncing
            end
    end.

state_label(ready) -> <<"Ready">>;
state_label(degraded) -> <<"Degraded">>;
state_label(syncing) -> <<"Syncing">>;
state_label(unavailable) -> <<"Unavailable">>;
state_label(unconfigured) -> <<"Not configured">>;
state_label(disabled) -> <<"Disabled">>.

node_snapshot(Info) ->
    case probe_data(Info) of
        {ok, M} when is_map(M) ->
            maps:with(
                [id, alias, color, network, version, blockheight, num_peers,
                    num_pending_channels, num_active_channels, num_inactive_channels],
                M
            );
        _ -> #{}
    end.

node_warnings(Info) ->
    case probe_data(Info) of
        {ok, M} when is_map(M) ->
            lists:filtermap(
                fun(Key) ->
                    case map_value(Key, M, undefined) of
                        undefined -> false;
                        <<>> -> false;
                        false -> false;
                        null -> false;
                        Value -> {true, #{code => Key, message => Value}}
                    end
                end,
                [warning_bitcoind_sync, warning_lightningd_sync]
            );
        _ -> []
    end.

wallet_balances(FundsProbe, PeerProbe) ->
    Funds = probe_map(FundsProbe),
    Peers = probe_map(PeerProbe),
    Outputs = map_list(outputs, Funds),
    FundChannels = map_list(channels, Funds),
    PeerChannels = map_list(channels, Peers),
    Onchain = lists:foldl(fun sum_output/2,
        #{confirmed_spendable_msat => 0, reserved_msat => 0, unconfirmed_msat => 0,
            immature_msat => 0, output_count => 0}, Outputs),
    LocalMsat = sum_known_amounts([map_value(our_amount_msat, C, 0) || C <- FundChannels]),
    CapacityMsat = sum_known_amounts([map_value(amount_msat, C, 0) || C <- FundChannels]),
    Usable = [C || C <- PeerChannels, channel_active(C),
        map_value(peer_connected, C, map_value(connected, C, false)) =:= true],
    SpendableValues = [amount_msat(map_value(spendable_msat, C, undefined)) || C <- Usable],
    ReceivableValues = [amount_msat(map_value(receivable_msat, C, undefined)) || C <- Usable],
    SpendableKnown = [V || V <- SpendableValues, is_integer(V)],
    ReceivableKnown = [V || V <- ReceivableValues, is_integer(V)],
    Active = length([C || C <- PeerChannels, channel_active(C)]),
    Connected = length([C || C <- PeerChannels, map_value(peer_connected, C, map_value(connected, C, false)) =:= true]),
    #{
        onchain => Onchain#{
            confirmed_spendable_sats => maps:get(confirmed_spendable_msat, Onchain) div 1000,
            reserved_sats => maps:get(reserved_msat, Onchain) div 1000,
            unconfirmed_sats => maps:get(unconfirmed_msat, Onchain) div 1000,
            immature_sats => maps:get(immature_msat, Onchain) div 1000,
            source_available => probe_ok(FundsProbe)
        },
        lightning => #{
            local_msat => LocalMsat,
            local_sats => LocalMsat div 1000,
            total_capacity_msat => CapacityMsat,
            total_capacity_sats => CapacityMsat div 1000,
            spendable_msat => observed_sum(SpendableKnown, PeerProbe, Usable),
            spendable_sats => msat_to_sats_or_null(observed_sum(SpendableKnown, PeerProbe, Usable)),
            receivable_msat => observed_sum(ReceivableKnown, PeerProbe, Usable),
            receivable_sats => msat_to_sats_or_null(observed_sum(ReceivableKnown, PeerProbe, Usable)),
            spendable_complete => probe_ok(PeerProbe) andalso length(SpendableKnown) =:= length(Usable),
            receivable_complete => probe_ok(PeerProbe) andalso length(ReceivableKnown) =:= length(Usable),
            channel_count => length(PeerChannels),
            active_channels => Active,
            connected_channels => Connected,
            source_available => probe_ok(PeerProbe)
        }
    }.

sum_output(Output, Acc0) ->
    Amount = amount_msat(map_value(amount_msat, Output, 0)),
    Status = lower_bin(to_binary(map_value(status, Output, <<>>))),
    Reserved = map_value(reserved, Output, false) =:= true,
    Acc = Acc0#{output_count := maps:get(output_count, Acc0) + 1},
    case {Reserved, Status} of
        {_, <<"spent">>} -> Acc;
        {true, _} -> add_amount(reserved_msat, Amount, Acc);
        {false, <<"confirmed">>} -> add_amount(confirmed_spendable_msat, Amount, Acc);
        {false, <<"immature">>} -> add_amount(immature_msat, Amount, Acc);
        _ -> add_amount(unconfirmed_msat, Amount, Acc)
    end.

add_amount(Key, Amount, Acc) when is_integer(Amount) ->
    Acc#{Key := maps:get(Key, Acc, 0) + Amount};
add_amount(_Key, _Amount, Acc) -> Acc.

channel_active(Channel) ->
    State = upper_bin(to_binary(map_value(state, Channel, <<>>))),
    State =:= <<"CHANNELD_NORMAL">>.

wallet_capabilities(WalletState, Info, Funds, PeerChannels, Balances) ->
    RpcReady = probe_ok(Info) andalso not lists:member(WalletState, [disabled, unconfigured, unavailable]),
    SafeToSend = RpcReady andalso WalletState =/= syncing,
    OnchainSats = maps:get(confirmed_spendable_sats, maps:get(onchain, Balances), 0),
    LightningSats = maps:get(spendable_sats, maps:get(lightning, Balances), null),
    #{
        receive_onchain => RpcReady,
        receive_lightning => RpcReady andalso WalletState =/= syncing,
        send_onchain => SafeToSend andalso probe_ok(Funds) andalso OnchainSats > 0,
        send_lightning => SafeToSend andalso probe_ok(PeerChannels) andalso
            is_integer(LightningSats) andalso LightningSats > 0,
        inspect => true,
        reason => capability_reason(WalletState)
    }.

capability_reason(ready) -> null;
capability_reason(degraded) -> <<"Some CLN read sources are unavailable. Review source health before sending.">>;
capability_reason(syncing) -> <<"Sending is disabled while Core Lightning reports a chain or gossip sync warning.">>;
capability_reason(unavailable) -> <<"The Core Lightning RPC is unavailable.">>;
capability_reason(unconfigured) -> <<"Core Lightning is not fully configured for this node.">>;
capability_reason(disabled) -> <<"Core Lightning is disabled in the DamageBDD configuration.">>.

invoice_warnings(Result) ->
    Keys = [warning_capacity, warning_offline, warning_deadends, warning_private_unused,
        warning_mpp],
    lists:filtermap(fun(Key) ->
        case map_value(Key, Result, undefined) of
            undefined -> false;
            false -> false;
            <<>> -> false;
            Value -> {true, #{code => Key, message => Value}}
        end
    end, Keys).

validate_receive_invoice(Amount, _Description, _Expiry) when Amount =< 0; Amount > ?MAX_SATS ->
    {error, invalid_amount, <<"amount_sats must be a positive Bitcoin amount.">>};
validate_receive_invoice(_Amount, Description, _Expiry) when byte_size(Description) > ?MAX_DESCRIPTION_BYTES ->
    {error, description_too_long, <<"The description is too long.">>};
validate_receive_invoice(_Amount, _Description, Expiry) when Expiry < 60; Expiry > 604800 ->
    {error, invalid_expiry, <<"expiry_seconds must be between 60 seconds and 7 days.">>};
validate_receive_invoice(_Amount, _Description, _Expiry) -> ok.

%% ------------------------------------------------------------------
%% RPC, request and JSON helpers
%% ------------------------------------------------------------------

probe(Name, Fun) ->
    try rpc_outcome(Fun()) of
        {ok, Value} -> validated_probe(Name, Value);
        {error, Kind, Reason} -> #{name => Name, ok => false, kind => Kind, error => Reason}
    catch
        Class:Reason:Stack ->
            #{name => Name, ok => false, kind => transport,
                error => normalize_error({Class, Reason}), stack => normalize_error(Stack)}
    end.

validated_probe(listpeerchannels, Value) ->
    collection_probe(listpeerchannels, [channels], Value);
validated_probe(listfunds, Value) ->
    collection_probe(listfunds, [outputs, channels], Value);
validated_probe(Name, Value) -> #{name => Name, ok => true, data => Value}.

collection_probe(Name, Keys, Value) ->
    Valid = is_map(Value) andalso lists:all(fun(Key) ->
        case map_value(Key, Value, undefined) of
            Rows when is_list(Rows) -> lists:all(fun(Row) -> valid_collection_row(Name, Key, Row) end, Rows);
            _ -> false
        end
    end, Keys),
    case Valid of
        true -> #{name => Name, ok => true, data => Value};
        false -> #{name => Name, ok => false, kind => invalid_response,
            error => <<"CLN returned an invalid or missing collection.">>}
    end.

%% Treat malformed money or unknown connection state as unavailable, never zero.
valid_collection_row(listpeerchannels, channels, Row) when is_map(Row) ->
    is_binary(map_value(peer_id, Row, undefined)) andalso
    is_binary(map_value(state, Row, undefined)) andalso
    is_boolean(map_value(peer_connected, Row, map_value(connected, Row, undefined)));
valid_collection_row(listfunds, outputs, Row) when is_map(Row) ->
    valid_nonnegative_msat(map_value(amount_msat, Row, undefined)) andalso
    is_boolean(map_value(reserved, Row, undefined)) andalso
    lists:member(map_value(status, Row, undefined),
        [<<"confirmed">>, <<"unconfirmed">>, <<"spent">>, <<"immature">>]);
valid_collection_row(listfunds, channels, Row) when is_map(Row) ->
    valid_nonnegative_msat(map_value(our_amount_msat, Row, undefined)) andalso
    valid_nonnegative_msat(map_value(amount_msat, Row, undefined)) andalso
    is_binary(map_value(state, Row, undefined));
valid_collection_row(_, _, _) -> false.

valid_nonnegative_msat(Value) when is_integer(Value) -> Value >= 0;
valid_nonnegative_msat(Value) when is_binary(Value) ->
    re:run(Value, <<"^[0-9]+(msat)?$">>, [{capture, none}]) =:= match;
valid_nonnegative_msat(_) -> false.

rpc_outcome({ok, Value}) -> rpc_outcome(Value);
rpc_outcome({error, {cln_unavailable, Reason}}) -> {error, transport, normalize_error(Reason)};
rpc_outcome({error, Reason}) -> {error, transport, normalize_error(Reason)};
rpc_outcome(#{code := _Code, message := Message} = Error) ->
    {error, rpc, #{message => normalize_error(Message), response => Error}};
rpc_outcome(#{<<"code">> := _Code, <<"message">> := Message} = Error) ->
    {error, rpc, #{message => normalize_error(Message), response => Error}};
rpc_outcome(Value) when is_map(Value); is_list(Value) -> {ok, Value};
rpc_outcome(Other) -> {error, transport, normalize_error({unexpected_cln_response, Other})}.

probe_ok(#{ok := true}) -> true;
probe_ok(_) -> false.

probe_data(#{ok := true, data := Data}) -> {ok, Data};
probe_data(Probe) -> {error, maps:get(error, Probe, unavailable)}.

probe_data_or_null(Probe) ->
    case probe_data(Probe) of
        {ok, Data} -> Data;
        _ -> null
    end.

probe_map(Probe) ->
    case probe_data(Probe) of
        {ok, M} when is_map(M) -> M;
        _ -> #{}
    end.

public_probe(Probe) ->
    maps:with([name, ok, kind, error, data], Probe).

extract_rows(Probe, Key) ->
    case probe_data(Probe) of
        {ok, M} when is_map(M) -> map_list(Key, M);
        {ok, L} when is_list(L) -> L;
        _ -> []
    end.

extract_invoice_rows(Probe) ->
    case probe_data(Probe) of
        {ok, L} when is_list(L) -> L;
        {ok, M} when is_map(M) -> map_list(invoices, M);
        _ -> []
    end.

limit_rows(Rows, Limit) when is_list(Rows) -> lists:sublist(Rows, Limit);
limit_rows(_, _Limit) -> [].

map_list(Key, Map) ->
    case map_value(Key, Map, []) of
        L when is_list(L) -> L;
        _ -> []
    end.

map_value(Key, Map, Default) when is_map(Map), is_atom(Key) ->
    case maps:find(Key, Map) of
        {ok, Value} -> Value;
        error -> maps:get(atom_to_binary(Key, utf8), Map, Default)
    end;
map_value(Key, Map, Default) when is_map(Map) -> maps:get(Key, Map, Default);
map_value(_Key, _Map, Default) -> Default.

amount_msat(undefined) -> undefined;
amount_msat(null) -> undefined;
amount_msat(Value) when is_integer(Value) -> Value;
amount_msat(Value) when is_float(Value) -> trunc(Value);
amount_msat(Value) when is_binary(Value) ->
    B = re:replace(Value, <<"msat$">>, <<>>, [{return, binary}, caseless]),
    try binary_to_integer(B) catch _:_ -> undefined end;
amount_msat(Value) when is_map(Value) ->
    amount_msat(map_value(msat, Value,
        map_value(millisatoshis, Value,
            map_value(amount_msat, Value, map_value(amount, Value, undefined)))));
amount_msat(_) -> undefined.

msat_to_sats_or_null(Value) when is_integer(Value) -> Value div 1000;
msat_to_sats_or_null(_) -> null.

observed_sum(Values, #{ok := true}, []) when Values =:= [] -> 0;
observed_sum(Values, #{ok := true}, _Rows) -> sum_or_null(Values);
observed_sum(_, _, _) -> null.

sum_or_null([]) -> null;
sum_or_null(Values) -> lists:sum(Values).

sum_known_amounts(Values) ->
    lists:sum([Amount || Value <- Values, Amount <- [amount_msat(Value)], is_integer(Amount)]).

integer_value(I, _Default) when is_integer(I) -> I;
integer_value(F, _Default) when is_float(F) -> trunc(F);
integer_value(B, Default) when is_binary(B) ->
    try binary_to_integer(B) catch _:_ -> Default end;
integer_value(_, Default) -> Default.

with_json_body(Req0, State, Handler) ->
    case read_json_body(Req0) of
        {ok, Data, Req} when is_map(Data) -> Handler(Data, Req);
        {error, body_too_large, Req} ->
            error_reply(413, Req, State, body_too_large, <<"The JSON request body is too large.">>);
        {error, invalid_json, Req} ->
            error_reply(400, Req, State, invalid_json, <<"The request body must contain valid JSON.">>);
        {error, Reason, Req} ->
            error_reply(400, Req, State, invalid_request, normalize_error(Reason))
    end.

read_json_body(Req) -> read_json_body(Req, <<>>, 0).

read_json_body(Req0, Acc, Size) ->
    case cowboy_req:read_body(Req0, #{length => 16384, period => 5000}) of
        {ok, Chunk, Req} -> decode_body(<<Acc/binary, Chunk/binary>>, Req, Size + byte_size(Chunk));
        {more, Chunk, Req} ->
            NewSize = Size + byte_size(Chunk),
            case NewSize > ?MAX_BODY_BYTES of
                true -> {error, body_too_large, Req};
                false -> read_json_body(Req, <<Acc/binary, Chunk/binary>>, NewSize)
            end;
        {error, Reason} -> {error, Reason, Req0}
    end.

decode_body(_Body, Req, Size) when Size > ?MAX_BODY_BYTES -> {error, body_too_large, Req};
decode_body(<<>>, Req, _Size) -> {ok, #{}, Req};
decode_body(Body, Req, _Size) ->
    try jsx:decode(Body, [return_maps]) of
        Data when is_map(Data) -> {ok, Data, Req};
        _ -> {error, invalid_json, Req}
    catch
        _:_ -> {error, invalid_json, Req}
    end.

body_value(Data, Key, Default) -> maps:get(Key, Data, Default).

body_bin(Data, Key, Default) ->
    case body_value(Data, Key, Default) of
        V when is_binary(V) -> trim_bin(V);
        V when is_list(V) -> trim_bin(unicode:characters_to_binary(V));
        V when is_atom(V) -> atom_to_binary(V, utf8);
        _ -> Default
    end.

body_int(Data, Key, Default) -> integer_value(body_value(Data, Key, Default), Default).

body_bool(Data, Key, Default) ->
    case body_value(Data, Key, Default) of
        true -> true;
        false -> false;
        <<"true">> -> true;
        <<"false">> -> false;
        _ -> Default
    end.

optional_positive_int(Data, Key) ->
    case body_value(Data, Key, undefined) of
        undefined -> undefined;
        null -> undefined;
        <<>> -> undefined;
        Value ->
            case integer_value(Value, -1) of
                I when I > 0, I =< ?MAX_SATS -> I;
                _ -> undefined
            end
    end.

qs_int(Req, Key, Default) ->
    QS = maps:from_list(cowboy_req:parse_qs(Req)),
    {integer_value(maps:get(Key, QS, Default), Default), Req}.

claim_operation(Key, Kind, Fingerprint) ->
    ensure_operations_table(),
    Now = erlang:system_time(second),
    case ets:insert_new(?OPS_TABLE, {Key, pending, Kind, Fingerprint, Now, undefined}) of
        true -> claimed;
        false ->
            case ets:lookup(?OPS_TABLE, Key) of
                [{Key, pending, Kind, Fingerprint, _At, _}] -> pending;
                [{Key, complete, Kind, Fingerprint, _At, Receipt}] -> {cached, Receipt};
                [{Key, _Status, _StoredKind, _StoredFingerprint, _At, _Receipt}] -> conflict;
                %% A table created by an older code version has no fingerprint.
                %% Fail closed instead of replaying a receipt for uncertain input.
                [{Key, _Status, _StoredKind, _At, _Receipt}] -> conflict;
                _ -> pending
            end
    end.

cancel_operation(Key) ->
    ensure_operations_table(),
    ets:delete(?OPS_TABLE, Key),
    ok.

replay_receipt(Receipt, Req, State) ->
    Replayed = Receipt#{replayed => true},
    Status =
        case maps:get(state, Receipt, complete) of
            complete -> 200;
            pending -> 202;
            failed -> 422;
            unknown -> 502;
            _ -> 200
        end,
    reply_json(Status, Req, State, Replayed).

finish_operation(Key, Receipt) ->
    ensure_operations_table(),
    {Kind, Fingerprint} =
        case ets:lookup(?OPS_TABLE, Key) of
            [{Key, _Status, StoredKind, StoredFingerprint, _At, _StoredReceipt}] ->
                {StoredKind, StoredFingerprint};
            _ ->
                {wallet_operation, operation_fingerprint({wallet_operation, Key})}
        end,
    ets:insert(?OPS_TABLE,
        {Key, complete, Kind, Fingerprint, erlang:system_time(second), Receipt}),
    prune_operations(),
    ok.

ensure_operations_table() ->
    case ets:whereis(?OPS_TABLE) of
        undefined ->
            Options = [named_table, set, public,
                {read_concurrency, true}, {write_concurrency, true}] ++ operations_heir(),
            try ets:new(?OPS_TABLE, Options) of
                _ -> ok
            catch
                error:badarg -> ok
            end;
        _ -> ok
    end.

operations_heir() ->
    case whereis(damage_sup) of
        Pid when is_pid(Pid) -> [{heir, Pid, node_wallet_operations}];
        _ -> []
    end.

prune_operations() ->
    Cutoff = erlang:system_time(second) - 86400,
    Match = ets:select(?OPS_TABLE, [
        {{'$1', '$2', '$3', '$4', '$5', '$6'}, [{'<', '$5', Cutoff}], ['$1']},
        {{'$1', '$2', '$3', '$4', '$5'}, [{'<', '$4', Cutoff}], ['$1']}
    ]),
    lists:foreach(fun(Key) -> ets:delete(?OPS_TABLE, Key) end, Match).

operation_fingerprint(Term) ->
    crypto:hash(sha256, term_to_binary(Term)).

valid_operation_key(Key) ->
    case re:run(Key, <<"^[A-Za-z0-9:_-]+$">>, [{capture, none}]) of
        match -> true;
        nomatch -> false
    end.

operation_id(Prefix) ->
    Unique = erlang:unique_integer([positive, monotonic]),
    Timestamp = erlang:system_time(millisecond),
    <<Prefix/binary, "-", (integer_to_binary(Timestamp))/binary, "-", (integer_to_binary(Unique))/binary>>.

observed_at() ->
    list_to_binary(calendar:system_time_to_rfc3339(
        erlang:system_time(second), [{unit, second}, {offset, "Z"}]
    )).

audit(State, Kind, OperationId, Outcome, Reference) ->
    ?LOG_INFO(
        "node wallet operation actor=~p kind=~p operation_id=~p outcome=~p reference=~p",
        [maps:get(public_key, State, undefined), Kind, OperationId, Outcome, truncate_reference(Reference)]
    ).

truncate_reference(Value) ->
    B = normalize_error(Value),
    case byte_size(B) > 96 of
        true -> binary:part(B, 0, 96);
        false -> B
    end.

rpc_error_reply(rpc, Reason, Req, State) ->
    reply_json(422, Req, State, #{
        ok => false,
        error => cln_rejected,
        message => <<"Core Lightning rejected the operation.">>,
        reason => Reason,
        observed_at => observed_at()
    });
rpc_error_reply(transport, Reason, Req, State) ->
    reply_json(503, Req, State, #{
        ok => false,
        error => cln_unavailable,
        message => <<"Core Lightning is unavailable or did not return a trustworthy response.">>,
        reason => Reason,
        observed_at => observed_at()
    }).

error_reply(Status, Req, State, Code, Message) ->
    reply_json(Status, Req, State, #{
        ok => false,
        error => Code,
        message => Message,
        observed_at => observed_at()
    }).

reply_json(Status, Req, State, Body) ->
    SafeBody = json_safe(Body),
    Req1 = cowboy_req:reply(
        Status,
        #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
        jsx:encode(SafeBody),
        Req
    ),
    {stop, Req1, State}.

safe_json(Req0, State, Body) ->
    Req = cowboy_req:set_resp_header(<<"cache-control">>, <<"private, no-store">>, Req0),
    try
        {jsx:encode(json_safe(Body)), Req, State}
    catch
        Class:Reason:Stack ->
            ?LOG_ERROR("node wallet json encode failed class=~p reason=~p stack=~p", [Class, Reason, Stack]),
            {jsx:encode(#{ok => false, error => <<"internal_json_encode_error">>}), Req, State}
    end.

json_safe(undefined) -> null;
json_safe(Value) when is_binary(Value); is_integer(Value); is_float(Value); is_boolean(Value) -> Value;
json_safe(null) -> null;
json_safe(Value) when is_atom(Value) -> atom_to_binary(Value, utf8);
json_safe(Value) when is_map(Value) ->
    maps:from_list([{json_key(K), json_safe(V)} || {K, V} <- maps:to_list(Value)]);
json_safe(Value) when is_tuple(Value) -> normalize_error(Value);
json_safe(Value) when is_pid(Value); is_reference(Value); is_function(Value) -> normalize_error(Value);
json_safe(Value) when is_list(Value) -> [json_safe(V) || V <- Value];
json_safe(Value) -> normalize_error(Value).

json_key(K) when is_atom(K); is_binary(K); is_integer(K) -> K;
json_key(K) -> normalize_error(K).

normalize_error(E) when is_binary(E) -> E;
normalize_error(E) when is_list(E) ->
    try unicode:characters_to_binary(E) catch _:_ -> iolist_to_binary(io_lib:format("~p", [E])) end;
normalize_error(E) when is_atom(E) -> atom_to_binary(E, utf8);
normalize_error(E) -> iolist_to_binary(io_lib:format("~p", [E])).

to_binary(undefined) -> <<>>;
to_binary(null) -> <<>>;
to_binary(V) when is_binary(V) -> V;
to_binary(V) when is_list(V) -> unicode:characters_to_binary(V);
to_binary(V) when is_atom(V) -> atom_to_binary(V, utf8);
to_binary(V) when is_integer(V) -> integer_to_binary(V);
to_binary(V) -> normalize_error(V).

trim_bin(B) when is_binary(B) ->
    unicode:characters_to_binary(string:trim(unicode:characters_to_list(B)));
trim_bin(V) -> to_binary(V).

lower_bin(B) -> unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(to_binary(B)))).
upper_bin(B) -> unicode:characters_to_binary(string:uppercase(unicode:characters_to_list(to_binary(B)))).

has_prefix(Bin, Prefix) when byte_size(Bin) >= byte_size(Prefix) ->
    binary:part(Bin, 0, byte_size(Prefix)) =:= Prefix;
has_prefix(_, _) -> false.

clamp(Value, Min, _Max) when Value < Min -> Min;
clamp(Value, _Min, Max) when Value > Max -> Max;
clamp(Value, _Min, _Max) -> Value.
