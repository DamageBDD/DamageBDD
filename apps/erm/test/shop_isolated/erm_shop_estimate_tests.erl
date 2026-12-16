-module(erm_shop_estimate_tests).
-include_lib("eunit/include/eunit.hrl").

row() ->
    #{code => <<"00012345">>, name => <<"Chocolate milk">>, brand => <<"Example">>,
      category => <<"Flavoured milks">>, quantity => <<"1 L">>}.

product(Row) ->
    [Item] = erm_shop_estimate:products([Row], #{}),
    Item.

category_and_metadata_test() ->
    P = product((row())#{sats => 555, image => <<"/tmp/foo">>, aud_cents => 2, limit => 0}),
    ?assertMatch(#{id := <<"off-00012345">>, category := <<"Drinks">>,
                   aud_cents := 300, limit := 99, art := none, image := undefined}, P),
    ?assertNot(maps:is_key(sats, P)),
    [?assertNotEqual(nomatch, binary:match(maps:get(description, P), B))
     || B <- [<<"Example">>, <<"1 L">>, <<"Flavoured milks">>, <<"00012345">>, <<"Demo estimate">>]],
    ?assertMatch(#{category := <<"Dairy">>},
                 product((row())#{category => <<>>, name => <<"Greek yoghurt">>})),
    ?assertMatch(#{category := <<"Pantry">>, aud_cents := 450},
                 product((row())#{category => <<>>, name => <<"Breadfruit">>, quantity => <<>>})).

legumes_test() ->
    ?assertMatch(#{category := <<"Pantry">>},
                 product((row())#{category => <<"Butter beans">>,name => <<"Butter beans">>})).

pack_tiers_test() ->
    [?assertEqual(Cents, maps:get(aud_cents, product((row())#{quantity => Label})))
     || {Label, Cents} <- [{<<"1L">>,300}, {<<"1000ml">>,300}, {<<"500 mL">>,225},
                           {<<"1.50 L">>,450}, {<<"1,5 l">>,450}, {<<"6 x 250 ml">>,450},
                           {<<"6 × 500mL"/utf8>>,750}, {<<"3 L">>,750}, {<<"0 L">>,300},
                           {<<"12 pack">>,300}, {<<"1L to 2L">>,300}, {<<"1000000 ml">>,300}]],
    ?assertEqual(263, maps:get(aud_cents, product((row())#{category => <<"Biscuits">>,
                                                            quantity => <<"0.075 kg">>}))).

override_test() ->
    ?assert(erm_shop_estimate:valid_overrides(#{<<"1">> => 1, <<"2">> => 1000000})),
    [P,Q] = erm_shop_estimate:products([row(),(row())#{code => <<"12345">>}],
                                       #{<<"00012345">> => 355}),
    ?assertEqual(355, maps:get(aud_cents,P)),
    ?assertEqual(300, maps:get(aud_cents,Q)),
    ?assertNotEqual(nomatch, binary:match(maps:get(description,P), <<"set locally">>)),
    [?assertNot(erm_shop_estimate:valid_overrides(Bad))
     || Bad <- [[], #{<<>> => 1}, #{<<"1\n">> => 1}, #{<<"ab">> => 9}, #{1 => 1},
                #{binary:copy(<<"9">>,25) => 1}, #{<<"1">> => 0}, #{<<"1">> => -1},
                #{<<"1">> => 1.0}, #{<<"1">> => 1000001}]],
    ?assertError({badmatch,false}, erm_shop_estimate:products([row()], #{<<"1">> => 0})).
