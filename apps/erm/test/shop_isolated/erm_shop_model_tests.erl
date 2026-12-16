-module(erm_shop_model_tests).
-include_lib("eunit/include/eunit.hrl").

%% A tiny catalogue makes order-level rounding and stock changes easy to check.
items() ->
    [#{id => <<"b">>, name => <<"Blue cup">>, category => <<"Desk">>,
       sats => 5, limit => 2, description => <<"Small ceramic mug">>},
     #{id => <<"a">>, name => <<"Café pad"/utf8>>, category => <<"Desk">>, sats => 3},
     #{id => <<"c">>, name => <<"Blue tote">>, category => <<"Carry">>, sats => 1, limit => 0}].

options() ->
    #{mode => live, network => regtest, merchant => <<"Test counter">>,
      pickup => <<"Collect in person">>, products => items(), included_tax_bps => 240}.

config() ->
    {ok, C} = erm_shop_model:config(options()),
    C.

edit(M, Action) ->
    {ok, E} = erm_shop_model:edit(M, Action, config()),
    erm_shop_model:apply_event(M, E).

basket() ->
    lists:foldl(fun(Action, M) -> edit(M, Action) end, erm_shop_model:new(),
        [{save, <<"b">>}, {change, <<"b">>, 1}, {change, <<"a">>, 1}]).

open(M) ->
    {ok, E} = erm_shop_model:checkout(M, config()),
    erm_shop_model:apply_event(M, E).

%% No invoice in these model fixtures is payable. The CLN boundary validates
%% BOLT11 before returning the normalized map tested here.
invoice(#{active := #{label := Label, total_msat := Total, created_at := Start}}) ->
    #{label => Label, amount_msat => Total, payment_hash => binary:copy(<<"ab">>, 32),
      bolt11 => <<"fixture">>, expires_at => Start + 900, status => unpaid}.

paid(#{expires_at := Expiry} = I, Received) ->
    I#{status := paid, received_msat => Received, paid_at => Expiry - 600}.

amount_test() ->
    lists:foreach(fun({Msat, Display}) ->
        ?assertEqual(Display, erm_shop_model:amount(Msat))
    end, [{0, <<"0 sats">>}, {1, <<"0.001 sats">>}, {25000, <<"25 sats">>},
          {999999, <<"999.999 sats">>}, {1000000, <<"1,000 sats">>},
          {1234567890040, <<"1,234,567,890.040 sats">>}]).

preview_and_empty_cart_cannot_open_an_invoice_test() ->
    {ok, #{mode := preview, products := [_|_]} = Preview} = erm_shop_model:config(#{}),
    ?assertEqual({error, preview}, erm_shop_model:checkout(basket(), Preview)),
    ?assertEqual({error, empty_cart}, erm_shop_model:checkout(erm_shop_model:new(), config())).

invalid_catalogue_test() ->
    [P|_] = items(),
    Invalid = [#{id => <<"x\n">>}, #{id => <<"../sku">>}, #{name => <<" ">>},
               #{name => <<255>>}, #{sats => 0}, #{sats => 1.0}, #{sats => 100000001},
               #{limit => -1}, #{limit => 100}, #{image => <<"relative.jpg">>}],
    BadSettings = [#{products => []}, #{products => [P,P]}, #{mode => test},
                   #{network => unknown}, #{transport => unknown}, #{merchant => <<>>},
                   #{pickup => <<"a\nb">>}, #{expiry_seconds => 59}, #{expiry_seconds => 86401},
                   #{included_tax_bps => -1}, #{included_tax_bps => 10001},
                   #{included_tax_bps => 0.5}],
    ?assertEqual({error, invalid_shop_config}, erm_shop_model:config(#{mode => live})),
    lists:foreach(fun(Override) ->
        ?assertEqual({error, invalid_shop_config}, erm_shop_model:config(maps:merge(options(), Override)))
    end, BadSettings ++ [#{products => [maps:merge(P, Patch)]} || Patch <- Invalid]).

search_and_sort_test() ->
    #{products := Products} = config(),
    Find = fun(Query, Category, Sort) ->
        [Id || #{id := Id} <- erm_shop_model:filter(Products, Query, Category, Sort)]
    end,
    ?assertEqual([<<"b">>,<<"a">>], Find(<<>>, <<"Desk">>, featured)),
    ?assertEqual([<<"a">>,<<"b">>], Find(<<"desk">>, all, asc)),
    ?assertEqual([<<"b">>,<<"c">>], Find(<<"BLUE">>, all, desc)),
    ?assertEqual([<<"a">>], Find(<<"CAFÉ"/utf8>>, all, featured)),
    ?assertEqual([<<"b">>], Find(<<"  MuG\tblue DESK  ">>, all, featured)),
    ?assertEqual([], Find(<<"mug">>, <<"Carry">>, featured)).

edit_limits_and_saved_items_test() ->
    M = basket(),
    Full = edit(M, {change, <<"b">>, 1}),
    ?assertEqual(3, erm_shop_model:count(Full)),
    ?assertEqual({error, quantity_limit}, erm_shop_model:edit(Full, {change, <<"b">>, 1}, config())),
    ?assertEqual({error, quantity_limit}, erm_shop_model:edit(M, {change, <<"c">>, 1}, config())),
    ?assertEqual({error, unknown_item}, erm_shop_model:edit(M, {save, <<"d">>}, config())),
    ?assertEqual({error, unknown_item}, erm_shop_model:edit(M, {change, <<"b">>, 2}, config())),
    Empty = edit(edit(Full, {remove, <<"b">>}), {change, <<"a">>, -1}),
    ?assertMatch(#{cart := C, saved := [<<"b">>]} when map_size(C) =:= 0, Empty),
    ?assertMatch(#{saved := []}, edit(Empty, {save, <<"b">>})).

saved_items_survive_catalogue_rollover_test() ->
    Saved = [<<"old-", (integer_to_binary(N))/binary>> || N <- lists:seq(1,99)] ++ [<<"a">>],
    M = erm_shop_model:apply_event(erm_shop_model:new(), {basket, #{}, Saved}),
    %% An accepted edit must still be replayable after a full catalogue change.
    ?assertMatch(#{saved := [<<"b">>, <<"a">>]}, edit(M, {save, <<"b">>})),
    ?assertException(error, _, erm_shop_model:apply_event(M, {basket, #{}, [<<"a">>, <<"a">>]})).

full_basket_after_catalogue_rollover_test() ->
    Old = maps:from_list([{integer_to_binary(N), 1} || N <- lists:seq(1,99)]),
    M = erm_shop_model:apply_event(erm_shop_model:new(), {basket, Old#{<<"b">> => 2}, []}),
    ?assertEqual({error, quantity_limit}, erm_shop_model:edit(M, {change, <<"a">>, 1}, config())),
    Less = edit(M, {change, <<"b">>, -1}),
    ?assertEqual(100, erm_shop_model:count(Less)),
    ?assertEqual(M, edit(Less, {change, <<"b">>, 1})),
    Free = edit(Less, {remove, <<"1">>}),
    ?assertMatch(#{cart := #{<<"a">> := 1}}, edit(Free, {change, <<"a">>, 1})).

catalogue_changes_never_drop_lines_from_a_quote_test() ->
    [B,A|_] = items(),
    lists:foreach(fun(Products) ->
        {ok, Changed} = erm_shop_model:config((options())#{products := Products}),
        ?assertEqual({error, unavailable_items}, erm_shop_model:quote(basket(), Changed)),
        ?assertEqual({error, unavailable_items}, erm_shop_model:checkout(basket(), Changed))
    end, [[A], [A, B#{limit := 0}]]).

included_tax_rounds_once_per_order_test() ->
    %% 8000 * 240 / 10240 = 187.5, rounded up to 188 msat.
    %% Rounding the 3000 and 5000 msat lines separately would yield 187.
    {ok, Quote} = erm_shop_model:quote(basket(), config()),
    ?assertMatch(#{total_msat := 8000, included_tax_bps := 240, tax_msat := 188,
                   lines := [#{id := <<"a">>, qty := 1, unit_msat := 3000},
                             #{id := <<"b">>, qty := 1, unit_msat := 5000}]}, Quote),
    Twice = edit(basket(), {change, <<"b">>, 1}),
    {ok, Q} = erm_shop_model:quote(Twice, (config())#{included_tax_bps := 1000}),
    ?assertMatch(#{total_msat := 13000, tax_msat := 1182}, Q).

maximum_catalogue_totals_are_exact_test() ->
    Ps = [#{id => integer_to_binary(N), name => <<"Item">>, sats => 100000000}
          || N <- lists:seq(1,100)],
    Cart = maps:from_list([{Id,99} || #{id := Id} <- Ps]),
    M = erm_shop_model:apply_event(erm_shop_model:new(), {basket, Cart, []}),
    {ok, C} = erm_shop_model:config((options())#{products := Ps, included_tax_bps := 10000}),
    ?assertEqual(9900, erm_shop_model:count(M)),
    ?assertMatch({ok, #{total_msat := 990000000000000, tax_msat := 495000000000000}},
                 erm_shop_model:quote(M, C)).

open_order_locks_reviewed_basket_test() ->
    M = open(basket()),
    #{active := #{id := Id, label := Label, invoice := undefined, total_msat := 8000,
                  merchant := <<"Test counter">>, network := regtest, tax_msat := 188}} = M,
    ?assertEqual(32, byte_size(Id)),
    ?assertEqual(<<"erm-shop-", Id/binary>>, Label),
    ?assertEqual({error, checkout_active}, erm_shop_model:checkout(M, config())),
    ?assertEqual({error, checkout_active}, erm_shop_model:edit(M, {remove, <<"a">>}, config())),
    I = invoice(M),
    {ok, Waiting} = erm_shop_model:reconcile(M, I),
    ?assertEqual({ok, Waiting}, erm_shop_model:reconcile(Waiting, I)),
    ?assertMatch(#{active := #{invoice := I}, orders := []}, Waiting).

reject_substituted_and_malformed_invoices_test() ->
    M = open(basket()),
    I = invoice(M),
    {ok, Bound} = erm_shop_model:reconcile(M, I),
    Good = paid(I, 8000),
    lists:foreach(fun(Patch) ->
        ?assertEqual({error, invalid_invoice},
                     erm_shop_model:reconcile(Bound, maps:merge(Good, Patch)))
    end, [#{label => <<"other">>}, #{amount_msat => 8001}, #{bolt11 => <<"other">>},
          #{payment_hash => binary:copy(<<"cd">>, 32)}, #{expires_at => maps:get(expires_at, I) + 1},
          #{status => unknown}, #{received_msat => 0}, #{received_msat => 8000.0},
          #{paid_at => 0}, #{payment_preimage => <<"secret">>}]),
    lists:foreach(fun(Bad) ->
        ?assertEqual({error, invalid_invoice}, erm_shop_model:reconcile(M, Bad))
    end, [I#{status := paid}, I#{bolt11 := <<>>}, I#{payment_hash := binary:copy(<<"x">>, 64)},
          I#{payment_hash := <<"ab">>}, maps:remove(paid_at, Good)]).

payment_replays_as_a_single_balanced_deposit_test() ->
    M = open(basket()),
    I = invoice(M),
    Payment = paid(I, 8000),
    {ok, Settled} = erm_shop_model:reconcile(M, Payment),
    %% A restart may recover directly to paid, without a prior unpaid poll.
    Replay = erm_shop_model:apply_event(erm_shop_model:apply_event(M, {invoice, I}), {invoice, Payment}),
    ?assertEqual(Settled, Replay),
    #{active := undefined, saved := [<<"b">>], orders := [Receipt]} = Settled,
    ?assertEqual(0, erm_shop_model:count(Settled)),
    ?assertMatch(#{outcome := paid, total_msat := 8000, tax_msat := 188}, Receipt),
    ?assertNot(maps:is_key(bolt11, maps:get(invoice, Receipt))),
    ?assertEqual([{lightning,8000,0},{customer_deposits,0,8000}], erm_shop_model:journal(Receipt)),
    ?assertEqual({error, invalid_invoice}, erm_shop_model:reconcile(Settled, Payment)),
    Next = open(erm_shop_model:apply_event(Settled, {basket, maps:get(cart, M), []})),
    ReusedHash = (invoice(Next))#{bolt11 := <<"new-bolt">>},
    ?assertEqual({error, invalid_invoice}, erm_shop_model:reconcile(Next, paid(ReusedHash, 8000))).

under_and_overpayments_are_held_in_full_test() ->
    M = open(basket()),
    lists:foreach(fun(Got) ->
        {ok, #{active := undefined, orders := [Receipt]}} =
            erm_shop_model:reconcile(M, paid(invoice(M), Got)),
        ?assertMatch(#{outcome := review, total_msat := 8000, invoice := #{received_msat := Got}}, Receipt),
        ?assertEqual([{lightning,Got,0},{suspense,0,Got}], erm_shop_model:journal(Receipt))
    end, [7999,8001]).

expiry_keeps_cart_and_rejects_reused_identities_test() ->
    #{active := First} = M = open(basket()),
    Expired = (invoice(M))#{status := expired},
    {ok, #{active := undefined, orders := [Receipt]} = Closed} = erm_shop_model:reconcile(M, Expired),
    ?assertEqual(maps:get(cart, M), maps:get(cart, Closed)),
    ?assertMatch(#{outcome := expired}, Receipt),
    ?assertEqual([], erm_shop_model:journal(Receipt)),
    ?assertException(error, _, erm_shop_model:apply_event(Closed, {opened, First})),
    Retry = open(Closed),
    %% The fixture repeats the old hash even with the new generated label.
    ?assertNotEqual(maps:get(label, First), maps:get(label, maps:get(active, Retry))),
    ?assertEqual({error, invalid_invoice}, erm_shop_model:reconcile(Retry, invoice(Retry))),
    New = (invoice(Retry))#{payment_hash := binary:copy(<<"cd">>,32), bolt11 := <<"second">>},
    ?assertMatch({ok, #{orders := [#{outcome := paid}, Receipt]}},
                 erm_shop_model:reconcile(Retry, paid(New, 8000))).

replay_rejects_invalid_quantities_and_altered_totals_test() ->
    M = basket(),
    #{active := #{lines := [Line,Other]} = Order} = open(M),
    lists:foreach(fun(Qty) ->
        Cart = #{<<"b">> => Qty},
        ?assertEqual({error, unavailable_items}, erm_shop_model:quote(M#{cart := Cart}, config())),
        ?assertException(error, _, erm_shop_model:apply_event(M, {basket, Cart, []}))
    end, [0,-1,1.0,100]),
    lists:foreach(fun(Patch) ->
        ?assertException(error, _, erm_shop_model:apply_event(M, {opened, maps:merge(Order, Patch)}))
    end, [#{total_msat => 8001}, #{tax_msat => 0}, #{lines => [Line]},
          #{lines => [Line#{qty := 2},Other]}, #{lines => [Line,Line]}]).

replay_requires_complete_order_identity_test() ->
    M = basket(),
    #{active := Order} = open(M),
    BadId = binary:copy(<<"z">>, 32),
    lists:foreach(fun(Key) ->
        ?assertException(error, _, erm_shop_model:apply_event(M, {opened, maps:remove(Key, Order)}))
    end, [merchant, network, pickup, transport, created_at, expiry_seconds, label]),
    lists:foreach(fun(Patch) ->
        ?assertException(error, _, erm_shop_model:apply_event(M, {opened, maps:merge(Order, Patch)}))
    end, [#{id => BadId, label => <<"erm-shop-", BadId/binary>>}, #{label => <<"other">>},
          #{merchant => <<>>}, #{network => unknown}, #{transport => unknown},
          #{created_at => 0}, #{expiry_seconds => 0}]).
