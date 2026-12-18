-module(damage_invoicing).

-vsn("0.1.0").

-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-export([init/2]).
-export([content_types_provided/2]).
-export([to_json/2]).
-export([from_json/2, allowed_methods/2, is_authorized/2]).
-export([content_types_accepted/2]).
-export([trails/0]).
-export([delete_resource/2]).
-export([lookup_invoice/2]).
-export([check_invoices/0]).
-export([create_invoice/2]).
-export([with_credit_units/2]).
-export([filter_valid_invoices/2]).

-ifdef(TEST).
-export([with_credit_units/3, invoice_response/1, custom_invoice/2, check_invoice_foldn/2]).
-endif.

-include_lib("kernel/include/logger.hrl").
-include_lib("damage.hrl").

-define(INVOICES_SINCE, 30).

-define(TRAILS_TAG, ["Damage Invoices"]).

trails() ->
    [
        trails:trail(
            "/price/",
            damage_invoicing,
            #{action => price},
            #{
                get =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "get invoice status.",
                        produces => ["application/json"],
                        parameters => []
                    }
            }
        ),
        trails:trail(
            "/invoices/:payment_request",
            damage_invoicing,
            #{action => get_invoice},
            #{
                get =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "get invoice status.",
                        produces => ["application/json"],
                        parameters => []
                    }
            }
        ),
        trails:trail(
            "/invoices",
            damage_invoicing,
            #{},
            #{
                get =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "List invoices.",
                        produces => ["application/json"],
                        parameters => []
                    },
                put =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "Create new invoice.",
                        produces => ["application/json"],
                        parameters =>
                            [
                                #{
                                    name => <<"amount_sats">>,
                                    description => <<"amount in sats for invoice.">>,
                                    in => <<"body">>,
                                    required => true,
                                    type => <<"string">>
                                }
                            ]
                    },
                delete =>
                    #{
                        tags => ?TRAILS_TAG,
                        description => "Delete invoice.",
                        produces => ["application/json"],
                        parameters =>
                            [
                                #{
                                    name => <<"payment_hash">>,
                                    description => <<"payment hash for invoice to cancel.">>,
                                    in => <<"body">>,
                                    required => true,
                                    type => <<"string">>
                                }
                            ]
                    }
            }
        )
    ].

init(Req, Opts) -> {cowboy_rest, Req, Opts}.

is_authorized(Req, #{action := get_invoice} = State) ->
    {true, Req, State};
is_authorized(Req, State) ->
    damage_http:is_authorized(Req, State).

content_types_provided(Req, State) ->
    {[{{<<"application">>, <<"json">>, []}, to_json}], Req, State}.

content_types_accepted(Req, State) ->
    {[{{<<"application">>, <<"json">>, '*'}, from_json}], Req, State}.

allowed_methods(Req, State) ->
    {[<<"GET">>, <<"POST">>, <<"DELETE">>], Req, State}.

to_json(Req, #{action := price} = State) ->
    case damage_otp_compat:catch_value(fun() -> price_feed:get_price() end) of
        Price when is_float(Price) ->
            {jsx:encode(#{btc => #{aud => Price}, ok => true}), Req, State};
        _ ->
            {jsx:encode(#{btc => #{aud => null}, ok => false}), Req, State}
    end;
to_json(Req, #{action := get_invoice} = State) ->
    case cowboy_req:binding(payment_request, Req) of
        undefined ->
            {jsx:encode(#{}), Req, State};
        InvoiceString ->
            #{invoices := [Invoice | _]} = damage_cln:list_invoices_by_invoicestring(InvoiceString),
            {jsx:encode(Invoice), Req, State}
    end;
to_json(Req, #{public_key := _AeAccount} = State) ->
    {jsx:encode(#{}), Req, State}.

from_json(Req, #{public_key := AeAccount} = State) ->
    {ok, Data, Req2} = cowboy_req:read_body(Req),
    case
        damage_otp_compat:catch_value(fun() -> jsx:decode(Data, [{labels, atom}, return_maps]) end)
    of
        {'EXIT', {badarg, Trace}} ->
            ?LOG_ERROR("json decoding failed ~p err: ~p.", [Data, Trace]),
            {
                stop,
                cowboy_req:reply(
                    400,
                    #{<<"content-type">> => <<"application/json">>},
                    jsx:encode(#{
                        status => <<"failed">>,
                        message => <<"Json decoding failed.">>
                    }),
                    Req2
                ),
                State
            };
        #{
            amount_sats := AmountSats,
            label := Label
        } when
            is_integer(AmountSats),
            AmountSats > 0,
            ((is_binary(Label) andalso Label =/= <<>>) orelse
                (is_list(Label) andalso Label =/= []))
        ->
            reply_invoice(custom_invoice(AmountSats, Label), Req2, State);
        #{
            amount_sats := AmountSats
        } when
            is_integer(AmountSats),
            AmountSats > 0
        ->
            reply_invoice(create_invoice(AmountSats, AeAccount), Req2, State);
        _Other ->
            {
                stop,
                cowboy_req:reply(
                    400,
                    #{<<"content-type">> => <<"application/json">>},
                    jsx:encode(#{
                        status => <<"failed">>,
                        message => <<"amount_sats must be a positive integer">>
                    }),
                    Req2
                ),
                State
            }
    end.

%% damage_ae settles damage:<account>:<units>:<timestamp> labels verbatim.
%% Only the server-side conversion below may issue a label in this namespace.
custom_invoice(AmountSats, Label) ->
    try unicode:characters_to_binary(Label) of
        <<"damage:", _/binary>> -> {error, reserved_label};
        Bin when is_binary(Bin), Bin =/= <<>> ->
            create_invoice(AmountSats, <<"DamageBDD credit topup">>, Bin);
        _ -> {error, invalid_label}
    catch
        error:badarg -> {error, invalid_label}
    end.

reply_invoice(Result, Req, State) ->
    {Status, Body} = invoice_response(Result),
    Headers = #{<<"content-type">> => <<"application/json">>},
    {stop, cowboy_req:reply(Status, Headers, jsx:encode(Body), Req), State}.

invoice_response(#{payment_request := _} = Invoice) ->
    {201, #{status => <<"ok">>, invoice => Invoice}};
invoice_response({error, price_unavailable}) ->
    {503, #{status => <<"failed">>, message =>
        <<"DAMAGE pricing unavailable. No invoice was created. Please try again later.">>}};
invoice_response({error, reserved_label}) ->
    {400, #{status => <<"failed">>, message =>
        <<"The damage: label is reserved. Omit label for a DAMAGE credit invoice.">>}};
invoice_response({error, _}) ->
    {400, #{status => <<"failed">>, message => <<"Invalid invoice request.">>}}.

delete_resource(Req, #{public_key := _AeAccount} = State) ->
    Deleted =
        lists:foldl(
            fun(PaymentHash, Acc) ->
                ?LOG_DEBUG("deleted ~p ~p", [maps:get(path_info, Req), PaymentHash]),
                case damage_cln:hold_invoice_cancel(PaymentHash) of
                    ok ->
                        Acc + 1;
                    {error, {cln_unavailable, Reason}} ->
                        ?LOG_WARNING(
                            "CLN unavailable while cancelling invoice ~p: ~p",
                            [PaymentHash, Reason]
                        ),
                        Acc;
                    Other ->
                        ?LOG_WARNING("Unable to cancel invoice ~p: ~p", [PaymentHash, Other]),
                        Acc
                end
            end,
            0,
            maps:get(path_info, Req)
        ),
    ?LOG_INFO("deleted ~p invoice", [Deleted]),
    {true, Req, State}.

lookup_invoice(Req, State) ->
    ?LOG_INFO("look up invoice ~p ~p", [Req, State]),
    [].

check_invoices() ->
    {Date, _} = calendar:now_to_datetime(os:timestamp()),
    CreationDate =
        integer_to_list(
            date_util:date_to_epoch(date_util:subtract(Date, {days, ?INVOICES_SINCE}))
        ),
    lists:foldl(
        fun check_invoice_foldn/2,
        [],
        damage_cln:list_invoices([{"creation_date_start", CreationDate}])
    ).
create_invoice(AmountSats, <<"ak_", _/binary>> = AeAccount)
    when is_integer(AmountSats), AmountSats > 0 ->
    with_credit_units(AmountSats, fun(DmgAmount) ->
        create_credit_invoice(AmountSats, AeAccount, DmgAmount)
    end);
create_invoice(_, _) ->
    {error, invalid_invoice}.

%% Keep side effects outside the conversion try block. An invoice or transfer
%% error is never a reason to repeat a potentially successful operation.
with_credit_units(AmountSats, Use) ->
    with_credit_units(AmountSats, Use, fun price_feed:sats_to_damage/1).

with_credit_units(Sats, Use, Convert) when is_binary(Sats) ->
    try binary_to_integer(Sats) of
        N -> with_credit_units(N, Use, Convert)
    catch
        error:badarg -> {error, invalid_amount}
    end;
with_credit_units(Sats, Use, Convert) when is_integer(Sats), Sats > 0 ->
    try Convert(Sats) of
        Units when is_integer(Units), Units > 0 -> Use(Units);
        _ -> {error, price_unavailable}
    catch
        _:_ -> {error, price_unavailable}
    end;
with_credit_units(_, _, _) ->
    {error, invalid_amount}.

create_credit_invoice(AmountSats, AeAccount, DmgAmount) ->
    ?LOG_INFO(
        "Generating damage token purchase invoice amount_sats=~p ae_account=~p damage ~p.",
        [AmountSats, AeAccount, DmgAmount]
    ),
    Memo = list_to_binary(
        lists:flatten(
            io_lib:format(
                "Invoice for ~p damage tokens for AE Account ~s",
                [DmgAmount, AeAccount]
            )
        )
    ),
    {ok, Timestamp} = datestring:format("YmdHMS", erlang:localtime()),
    Label = list_to_binary(
        "damage:" ++ binary_to_list(AeAccount) ++ ":" ++ integer_to_list(DmgAmount) ++ ":" ++
            Timestamp
    ),
    create_invoice(AmountSats, Memo, Label).
create_invoice(AmountSats, Memo, Label) ->
    #{
        payment_hash := PaymentHash,
        expires_at := Expiry,
        bolt11 := PaymentRequest,
        payment_secret := _PaymentSecret,
        created_index := _CreatedIndex
    } = damage_cln:create_invoice(AmountSats * 1000, Memo, 3600, Label),
    #{payment_request => PaymentRequest, payment_hash => PaymentHash, expiry => Expiry}.

filter_valid_invoices(Invoices, AeAccount) ->
    lists:filter(
        fun(Invoice) ->
            case Invoice of
                #{<<"state">> := <<"OPEN">>, <<"memo">> := Memo} ->
                    MemoRe = lists:flatten(io_lib:format(".*~s$", [AeAccount])),
                    case re:run(Memo, MemoRe) of
                        {match, _Matched} ->
                            true;
                        NotMatched ->
                            ?LOG_DEBUG("Re Not matched invoice ~p", [NotMatched]),
                            false
                    end;
                NotMatched ->
                    ?LOG_DEBUG("Not matched invoice ~p", [NotMatched]),
                    false
            end
        end,
        Invoices
    ).

%% The CLN listener in damage_ae owns locked labels. Only an old LND
%% settlement with an encrypted memo belongs to this compatibility path.
check_invoice_foldn(#{label := <<"damage:", _/binary>>}, Acc) -> Acc;
check_invoice_foldn(#{<<"label">> := <<"damage:", _/binary>>}, Acc) -> Acc;
check_invoice_foldn(#{<<"state">> := <<"SETTLED">>} = Invoice, Acc) ->
    AmountPaid = maps:get(<<"amt_paid_sat">>, Invoice, undefined),
    Memo = maps:get(<<"memo">>, Invoice, undefined),
    case with_credit_units(AmountPaid, fun(Units) -> credit_encrypted(Memo, Units) end) of
        ok -> Acc ++ [Invoice];
        {error, Reason} ->
            ?LOG_ERROR("Settled legacy invoice needs credit review settle_index=~p reason=~p",
                [maps:get(<<"settle_index">>, Invoice, undefined), Reason]),
            Acc
    end;
check_invoice_foldn(_, Acc) ->
    Acc.

credit_encrypted(Memo, Units) when is_binary(Memo) ->
    try
        <<"ak_", _/binary>> = AeAccount = damage_utils:decrypt(Memo),
        case damage_ae:transfer_damage_tokens(AeAccount, Units) of
            #{"return_type" := "ok"} -> ok;
            _ -> {error, transfer_unconfirmed}
        end
    catch
        _:_ -> {error, credit_unconfirmed}
    end;
credit_encrypted(_, _) ->
    {error, invalid_memo}.
