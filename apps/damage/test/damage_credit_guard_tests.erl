-module(damage_credit_guard_tests).
-include_lib("eunit/include/eunit.hrl").

%% No exchange, Lightning or chain operations. A callback represents the
%% invoice/credit side effect and must only run for a usable conversion.
bad_quote_blocks_action_test() ->
    Use = fun(_) -> error(unexpected_credit) end,
    lists:foreach(fun(Quote) ->
        Result = damage_invoicing:with_credit_units(100, Use, fun(100) -> Quote end),
        ?assertEqual({error, price_unavailable}, Result),
        ?assertMatch({503, #{status := <<"failed">>}}, damage_invoicing:invoice_response(Result))
    end, [{error, stale}, {error, unavailable}, 0, -1, 1.5, <<"42">>, undefined]),
    ?assertEqual({error, price_unavailable},
        damage_invoicing:with_credit_units(100, Use, fun(_) -> exit(timeout) end)).

bad_settlement_test() ->
    Never = fun(_) -> error(unexpected_callback) end,
    lists:foreach(fun(Amount) ->
        ?assertEqual({error, invalid_amount},
            damage_invoicing:with_credit_units(Amount, Never, Never))
    end, [0, -1, 1.5, <<"0">>, <<"-1">>, <<"NaN">>, undefined]),
    ?assertEqual(ok, lndconnect:handle_event(#{result =>
        #{state => <<"SETTLED">>, memo => <<"test ak_sample">>, amt_paid_sat => <<"bad">>}})),
    ?assertEqual([], damage_invoicing:check_invoice_foldn(
        #{<<"state">> => <<"SETTLED">>, <<"memo">> => <<"encrypted">>}, [])).

valid_units_test() ->
    Convert = fun(100) -> 42 end,
    Use = fun(42) -> #{payment_request => <<"test">>} end,
    Invoice = damage_invoicing:with_credit_units(<<"100">>, Use, Convert),
    ?assertEqual({201, #{status => <<"ok">>, invoice => Invoice}},
        damage_invoicing:invoice_response(Invoice)),
    %% An action failure must not be caught as a pricing outage.
    ?assertError(action_failed, damage_invoicing:with_credit_units(
        <<"100">>, fun(42) -> error(action_failed) end, Convert)).

server_only_credit_label_test() ->
    Label = <<"damage:ak_sample:42:20261218120000">>,
    lists:foreach(fun(Input) ->
        Error = damage_invoicing:custom_invoice(100, Input),
        ?assertEqual({error, reserved_label}, Error),
        ?assertMatch({400, _}, damage_invoicing:invoice_response(Error))
    end, [Label, binary_to_list(Label)]),
    ?assertEqual([existing], damage_invoicing:check_invoice_foldn(
        #{label => Label, amount_msat => 100000}, [existing])).
