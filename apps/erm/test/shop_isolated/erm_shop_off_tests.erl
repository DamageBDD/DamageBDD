-module(erm_shop_off_tests).
-include_lib("eunit/include/eunit.hrl").

-ifdef(ERM_SHOP_TEST_NODE).
row(Code) ->
    #{<<"code">> => Code, <<"product_name">> => <<"Greek yoghurt">>,
      <<"countries_tags">> => [<<"en:new-zealand">>, <<"en:australia">>],
      <<"stores_tags">> => [<<"woolworths">>, <<"other">>]}.

page(Page, Size, Count, Rows) ->
    #{<<"page">> => integer_to_binary(Page), <<"page_size">> => Size,
      <<"count">> => integer_to_binary(Count), <<"skip">> => (Page - 1) * Size,
      <<"page_count">> => length(Rows), <<"products">> => Rows}.

response(Map) -> {ok, iolist_to_binary(json:encode(Map))}.

single(Rows) ->
    erm_shop_off:fetch(fun(_) -> response(page(1, 100, length(Rows), Rows)) end,
                       fun(_) -> error(unexpected_pause) end).

scope_and_schema_test() ->
    Item = (row(<<"00012345">>))#{
        <<"product_name_en">> => <<"  Café\t"/utf8, 16#202E/utf8, " cream  ">>,
        <<"brands">> => <<" Brand ">>, <<"quantity">> => <<"1 L">>,
        <<"categories_tags_en">> => [<<"Dairy">>, <<"Cream">>],
        <<"sats">> => 5000, <<"image">> => <<"/etc/passwd">>, <<"stock">> => 99},
    Rows = [Item, row(<<"00012345">>),
            (row(<<"2">>))#{<<"stores_tags">> => [<<"woolworths-nz">>]},
            (row(<<"3">>))#{<<"countries_tags">> => [<<"en:new-zealand">>]},
            (row(<<"4">>))#{<<"stores_tags">> => <<"woolworths">>},
            row(<<"12\n">>), row(<<"xyz">>), row(<<>>), null, row(<<"5">>)],
    {ok, #{total := 10, products := [A, B]}} = single(Rows),
    ?assertEqual(#{code => <<"00012345">>, name => <<"Café cream"/utf8>>,
                   brand => <<"Brand">>, quantity => <<"1 L">>, category => <<"Cream">>}, A),
    ?assertEqual(#{code => <<"5">>, name => <<"Greek yoghurt">>, brand => <<>>,
                   quantity => <<>>, category => <<>>}, B),
    ?assert(erm_shop_off:valid_product(A)),
    ?assert(erm_shop_off:valid_product(B)),
    ?assertNot(erm_shop_off:valid_product(A#{sats => 1})),
    ?assertNot(erm_shop_off:valid_product(A#{brand => <<255>>})),
    ?assertNot(erm_shop_off:valid_product(A#{code => <<"+7">>})),
    ?assertNot(erm_shop_off:valid_product(A#{name => <<>>})).

store_scope_test() ->
    Item = (row(<<"001">>))#{<<"stores_tags">> := [<<" Woolworths ">>,<<"Coles">>,<<"IGA-NZ">>]},
    ?assertMatch({ok,#{products := [#{code := <<"001">>}]}},single([Item])),
    ?assertEqual(skip,erm_shop_off:product(Item,iga)),
    Branch = Item#{<<"stores_tags">> := [<<"Piedemonte's IGA">>]},
    ?assertMatch(#{code := <<"001">>},erm_shop_off:product(Branch,iga)),
    ?assertEqual(skip,erm_shop_off:product(Item#{<<"countries_tags">> := [<<"en:austria">>]},australia)),
    [begin
        Get = fun(Url) ->
            #{query := Q} = uri_string:parse(Url),
            Params = maps:from_list(uri_string:dissect_query(Q)),
            Expected = maps:get(<<"stores_tags">>,Params,undefined),
            response(page(1,1,1,[Item]))
        end,
        ?assertMatch({ok,#{products := [#{code := <<"001">>}]}},erm_shop_off:fetch(Store,Get,fun timer:sleep/1))
    end || {Store,Expected} <- [{coles,<<"coles">>},{australia,undefined}]].

bounded_text_test() ->
    Long = binary:copy(<<"🍇"/utf8>>, 200),
    Item = (row(<<"9876">>))#{<<"product_name">> => Long, <<"brands">> => null,
                              <<"quantity">> => binary:copy(<<"X">>, 4097)},
    {ok, #{products := [A]}} = single([Item]),
    ?assertEqual(binary:copy(<<"🍇"/utf8>>, 160), maps:get(name, A)),
    ?assertEqual(<<>>, maps:get(quantity, A)),
    ?assert(erm_shop_off:valid_product(A)).

pagination_test() ->
    Ref = make_ref(),
    Get = fun(Url) ->
        #{host := <<"world.openfoodfacts.org">>, scheme := <<"https">>,
          path := <<"/api/v2/search">>, query := Query} = uri_string:parse(Url),
        #{<<"countries_tags_en">> := <<"australia">>, <<"stores_tags">> := <<"woolworths">>,
          <<"page_size">> := <<"100">>, <<"page">> := B} =
            maps:from_list(uri_string:dissect_query(Query)),
        N = binary_to_integer(B),
        self() ! {Ref, N},
        Rows = [row(integer_to_binary(I)) || I <- lists:seq(100*N-99, 100*N)],
        response(page(N, 100, 402, Rows))
    end,
    Pause = fun(Ms) -> self() ! {Ref, {pause, Ms}}, ok end,
    {ok, #{total := 402, products := Products}} = erm_shop_off:fetch(Get, Pause),
    ?assertEqual(300, length(Products)),
    ?assertEqual(<<"1">>, maps:get(code, hd(Products))),
    ?assertEqual(<<"300">>, maps:get(code, lists:last(Products))),
    ?assertEqual([1, {pause, 7000}, 2, {pause, 7000}, 3],
                 [receive {Ref, V} -> V after 0 -> missing end || _ <- lists:seq(1,5)]).

finish_or_fail_whole_snapshot_test() ->
    First = page(1, 2, 3, [row(<<"1">>), row(<<"2">>)]),
    Second = page(2, 2, 3, [row(<<"3">>)]),
    Fetch = fun(Reply) ->
        Get = fun(Url) ->
            case binary:last(Url) of
                $1 -> response(First);
                $2 -> Reply
            end
        end,
        erm_shop_off:fetch(Get, fun(_) -> ok end)
    end,
    ?assertMatch({ok, #{products := [_, _, _]}}, Fetch(response(Second))),
    ?assertEqual({error, {retry_after, 180}}, Fetch({error, {retry_after, 180}})),
    Bad = [{ok, <<"broken">>}, response(First), response(page(2, 2, 3, [])),
           response(page(2, 2, 3, [null])),
           response(Second#{<<"skip">> => 9}), response(Second#{<<"page_count">> => 2})],
    [?assertEqual({error, invalid_response}, Fetch(Reply)) || Reply <- Bad],
    ?assertEqual({error, empty_catalogue}, single([])),
    ?assertEqual({error, invalid_response}, single([null])).
-endif.
