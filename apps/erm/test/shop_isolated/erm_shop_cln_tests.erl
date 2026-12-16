-module(erm_shop_cln_tests).

-include_lib("eunit/include/eunit.hrl").

-export([list_invoices_by_label/1, create_invoice/4, getinfo/0, decode_invoice/1]).

-define(ID, <<"0123456789abcdef0123456789abcdef">>).
-define(LABEL, <<"erm-shop-0123456789abcdef0123456789abcdef">>).
-define(MEMO, <<"Studio order 01234567">>).
-define(MSAT, 2100000).

config() -> #{merchant => <<"Studio">>, network => regtest}.
order() -> #{id => ?ID, label => ?LABEL, total_msat => ?MSAT, invoice => undefined}.
node_id() -> <<"02", (binary:copy(<<"f">>, 64))/binary>>.
info() -> #{network => <<"regtest">>, id => node_id()}.
hash() -> binary:copy(<<"ab">>, 32).
%% The stub stands in for CLN signature validation. No payable test strings.
bolt() -> <<"lnbcrt21u1", (binary:copy(<<"q">>, 160))/binary>>.

row() ->
    #{label => ?LABEL, bolt11 => bolt(), payment_hash => hash(), amount_msat => ?MSAT,
      expires_at => 1700000900, status => <<"unpaid">>}.

decode() ->
    #{type => <<"bolt11 invoice">>, valid => true, currency => <<"bcrt">>,
      payment_hash => string:uppercase(hash()), amount_msat => <<"2100000msat">>,
      created_at => 1700000000, expiry => 900, payee => node_id(), description => ?MEMO,
      payment_secret => <<"never returned">>}.

invoice() -> (row())#{status => unpaid}.

%% Record calls even if the production boundary catches a simulated exit.
list_invoices_by_label(Label) -> reply({lookup, Label}).
getinfo() -> reply(getinfo).
decode_invoice(Bolt) -> reply({decode, Bolt}).
create_invoice(Amount, Memo, Expiry, Label) -> reply({create, Amount, Memo, Expiry, Label}).

reply(Call) ->
    put(calls, [Call | get(calls)]),
    [Next | Rest] = get(replies),
    put(replies, Rest),
    case Next of
        disconnect -> exit({timeout, <<"sensitive transport details">>});
        _ -> Next
    end.

run(Order, Config, Replies) ->
    with_replies(Replies, fun() -> erm_shop_cln:sync(Order, Config, ?MODULE) end).

with_replies(Replies, Fun) ->
    put(calls, []),
    put(replies, Replies),
    Result = Fun(),
    ?assertEqual([], erase(replies)),
    {Result, lists:reverse(erase(calls))}.

bind(Row, Decoded) ->
    {Result, _} = run(order(), config(), [#{invoices => [Row]}, info(), Decoded]),
    Result.

poll(Rows) ->
    run((order())#{invoice => invoice()}, config(), [#{invoices => Rows}]).

preflight_test() ->
    Live = (config())#{mode => live},
    Check = fun() -> erm_shop_cln:preflight(Live, ?MODULE) end,
    ?assertEqual({{ok, node_id()}, [getinfo]}, with_replies([info()], Check)),
    ?assertEqual({{error, wrong_node}, [{lookup,?LABEL},getinfo]},
        run((order())#{node_id => <<"different">>}, Live,[#{invoices => []},info()])),
    ?assertEqual({{error, wrong_network}, [getinfo]},
                 with_replies([(info())#{network => <<"bitcoin">>}], Check)),
    lists:foreach(fun(Bad) ->
        ?assertEqual({{error, cln_unavailable}, [getinfo]}, with_replies([Bad], Check))
    end, [disconnect, {error, unauthorized}, (info())#{id => <<"invalid">>}]),
    ?assertEqual({error, invalid_config}, erm_shop_cln:preflight(config())),
    ?assertEqual({error, invalid_config}, erm_shop_cln:preflight(Live#{mode => preview})),
    ?assertEqual({error, invalid_config}, erm_shop_cln:preflight(Live#{transport => other})),
    ?assertEqual({error, invalid_config}, erm_shop_cln:preflight(Live#{network => unknown})).

recover_ambiguous_create_test() ->
    lists:foreach(fun(CreateResult) ->
        Replies = [#{invoices => []}, info(), CreateResult, #{invoices => [row()]}, decode()],
        ?assertEqual({{ok, invoice()}, [
            {lookup, ?LABEL}, getinfo, {create, ?MSAT, ?MEMO, 900, ?LABEL},
            {lookup, ?LABEL}, {decode, bolt()}
        ]}, run(order(), config(), Replies))
    end, [disconnect, {error, duplicate_label}, #{bolt11 => bolt(), payment_secret => <<"hidden">>}]).

recovery_uses_label_and_signed_deadline_test() ->
    Row = (row())#{expires_at => 1700000901},
    BinaryKeys = fun(Map) ->
        maps:from_list([{atom_to_binary(K, utf8), V} || {K, V} <- maps:to_list(Map)])
    end,
    Replies = [{ok, #{<<"invoices">> => [BinaryKeys(Row)]}}, BinaryKeys(info()), BinaryKeys(decode())],
    ?assertEqual({{ok, invoice()}, [{lookup, ?LABEL}, getinfo, {decode, bolt()}]},
                 run(order(), config(), Replies)),
    ?assertEqual({{ok, invoice()}, [{lookup, ?LABEL}]}, poll([Row])).

failed_create_never_uses_unconfirmed_payload_test() ->
    Replies = [#{invoices => []}, info(), #{bolt11 => bolt()}, #{invoices => []}],
    ?assertEqual({{error, cln_unavailable}, [
        {lookup, ?LABEL}, getinfo, {create, ?MSAT, ?MEMO, 420, ?LABEL}, {lookup, ?LABEL}
    ]}, run(order(), (config())#{expiry_seconds => 420}, Replies)).

untrusted_lookup_never_creates_test() ->
    lists:foreach(fun(Bad) ->
        {{error, Reason}, Calls} = run(order(), config(), [Bad]),
        ?assert(is_atom(Reason)),
        ?assertEqual([{lookup, ?LABEL}], Calls)
    end, [disconnect, {error, #{payment_preimage => <<"secret">>}}, #{},
          #{invoices => null}, #{invoices => [row(), row()]}]),
    ?assertEqual({{error, invoice_missing}, [{lookup, ?LABEL}]}, poll([])),
    ?assertEqual({{error, wrong_network}, [{lookup, ?LABEL}, getinfo]},
        run(order(), config(), [#{invoices => []}, (info())#{network => <<"bitcoin">>}])).

reject_bad_order_before_rpc_test() ->
    ?assertEqual({{error, preview}, []}, run(order(), (config())#{mode => preview}, [])),
    ?assertEqual({error, invalid_config}, erm_shop_cln:sync(order(), (config())#{transport => other})),
    lists:foreach(fun(Changes) ->
        ?assertEqual({{error, invalid_order}, []}, run(maps:merge(order(), Changes), config(), []))
    end, [#{label => <<"foreign-label">>}, #{total_msat => 0}, #{total_msat => 100.0},
          #{id => <<"1234">>}, #{invoice => false}]).

reject_bad_bolt11_test() ->
    lists:foreach(fun(Changes) ->
        ?assertEqual({error, invalid_invoice}, bind(row(), maps:merge(decode(), Changes)))
    end, [#{valid => false}, #{type => <<"bolt12 offer">>}, #{currency => <<"bc">>},
          #{payment_hash => binary:copy(<<"cd">>, 32)}, #{payee => <<"another node">>},
          #{amount_msat => 1}, #{amount_msat => <<"2100000msat1">>}, #{expiry => 901},
          #{description => <<"another order">>}]).

network_binding_test() ->
    lists:foreach(fun({Network, HRP}) ->
        Config = (config())#{network => Network, expiry_seconds => 420},
        Order = (order())#{expiry_seconds => 900},
        Bolt = binary:replace(bolt(), <<"bcrt">>, HRP),
        Row = (row())#{bolt11 => Bolt},
        Info = (info())#{network => atom_to_binary(Network, utf8)},
        Decoded = (decode())#{currency => HRP},
        Replies = [#{invoices => [Row]}, Info, Decoded],
        ?assertEqual({{ok, (invoice())#{bolt11 => Bolt}}, [{lookup, ?LABEL}, getinfo, {decode, Bolt}]},
                     run(Order, Config, Replies))
    end, [{bitcoin, <<"bc">>}, {testnet, <<"tb">>}, {signet, <<"tbs">>}, {regtest, <<"bcrt">>}]).

reject_changed_or_incomplete_invoice_test() ->
    lists:foreach(fun(Changes) ->
        ?assertEqual({{error, invalid_invoice}, [{lookup, ?LABEL}]},
                     poll([maps:merge(row(), Changes)]))
    end, [#{label => <<"not-this-order">>}, #{amount_msat => ?MSAT + 1},
          #{payment_hash => binary:copy(<<"cd">>, 32)}, #{payment_hash => <<"bad">>},
          #{bolt11 => <<(bolt())/binary, "q">>}, #{bolt11 => <<"lnbc21u1">>},
          #{status => <<"paid">>}, #{status => <<"pending">>},
          #{status => <<"paid">>, amount_received_msat => ?MSAT},
          #{status => <<"paid">>, paid_at => 1700000100, amount_received_msat => -1}]).

paid_receipts_keep_exact_msat_without_secrets_test() ->
    lists:foreach(fun(Amount) ->
        Paid = (row())#{status => <<"paid">>, paid_at => 1700000100,
                       payment_preimage => <<"never returned">>, payment_secret => <<"secret">>,
                       amount_received_msat => <<(integer_to_binary(Amount))/binary, "msat">>},
        Expected = (invoice())#{status => paid, received_msat => Amount, paid_at => 1700000100},
        ?assertEqual({{ok, Expected}, [{lookup, ?LABEL}]}, poll([Paid]))
    end, [?MSAT - 1, ?MSAT, ?MSAT + 1]),
    ?assertEqual({{ok, (invoice())#{status => expired}}, [{lookup, ?LABEL}]},
                 poll([(row())#{status => <<"expired">>}])).
