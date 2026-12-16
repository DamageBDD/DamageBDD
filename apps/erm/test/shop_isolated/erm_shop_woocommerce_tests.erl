-module(erm_shop_woocommerce_tests).
-include_lib("eunit/include/eunit.hrl").
-define(ROOT,<<"https://store.example/Site">>).

configuration_test() ->
    {ok,#{name := <<"store.example">>,key := K,url := ?ROOT}} =
        erm_shop_woocommerce:configure("HTTPS://STORE.Example:443/Site/"),
    ?assertEqual(20,byte_size(K)),
    ?assertEqual({ok,#{name => <<"My Shop">>,key => K,url => ?ROOT}},
                 erm_shop_woocommerce:configure(#{url => ?ROOT,name => " My Shop "})),
    {ok,#{key := Other}} = erm_shop_woocommerce:configure(<<"https://store.example/site">>),
    ?assertNotEqual(Other,K),
    ?assertEqual({ok,"store.example",<<"/Site/wp-json/wc/store/v1/products?per_page=100&page=2"
                                      "&orderby=id&order=asc&type=simple">>},
                 erm_shop_woocommerce:endpoint(?ROOT,2)),
    ?assertMatch({ok,_,<<"/wp-json/",_/binary>>},erm_shop_woocommerce:endpoint("https://store.example/",1)).

invalid_site_test() ->
    Bad = [undefined,<<"http://store.example">>,<<"https://127.0.0.1">>,<<"https://[::1]">>,
           <<"https://127.1">>,<<"https://0x7f000001">>,<<"https://localhost">>,
           <<"https://web.localhost">>,<<"https://shop.local">>,<<"https://foo..com">>,
           <<"https://user:pw@store.example">>,<<"https://store.example:8443">>,
           <<"https://shop.example/?key=bad">>,<<"https://shop.example#bad">>,
           <<"https://shop.example/../a">>,<<"https://shop.example/%2e%2e/a">>,
           <<"https://shop.example//other.example">>,<<"https://shop.example/./x">>,
           <<"https://shop.example\r\nHost: evil.example">>,<<"https://shop.example/a\\b">>],
    [begin
        ?assertEqual({error,invalid_woocommerce_url},erm_shop_woocommerce:configure(URL)),
        ?assertEqual({error,invalid_woocommerce_url},erm_shop_woocommerce:endpoint(URL,1))
     end || URL <- Bad],
    [?assertEqual({error,invalid_woocommerce_url},erm_shop_woocommerce:endpoint(?ROOT,N))
     || N <- [0,4,1.5,<<"1">>]].

row(Id) ->
    #{id => Id,name => <<"Apples">>,type => <<"simple">>,
      prices => #{currency_code => <<"AUD">>,currency_minor_unit => 2,price => <<"398">>},
      is_in_stock => true,is_purchasable => true}.

response(Rows,Headers) -> {ok,iolist_to_binary(json:encode(Rows)),Headers}.
single(Rows) ->
    erm_shop_woocommerce:fetch(#{url => ?ROOT},fun(?ROOT,1) -> response(Rows,#{}) end).

mapping_test() ->
    R = #{prices := Prices} = row(12),
    Row = R#{name := <<"  <b>Café</b> &#8211; tea &#038; cake &#x202e; &amp; more"/utf8>>,
             categories => [#{name => <<"Snacks &amp; sweets">>}],
             sku => <<" R-12 ">>,on_sale => true,prices := Prices#{regular_price => <<"510">>},
             sats => 5,images => [#{src => <<"https://images.example/image.png">>}],
             add_to_cart => #{url => <<"/?add-to-cart=12">>,maximum => 9999},
             description => <<"<p>ignore</p>">>},
    {ok,#{total := 2,products := [P]}} = single([Row,Row]),
    ?assertEqual(#{code => <<"12">>,name => <<"Café – tea & cake & more"/utf8>>,
                   sku => <<"R-12">>,category => <<"Snacks & sweets">>,aud_cents => 398,
                   on_sale => true,limit => 99},P),
    Long = binary:copy(<<"🍏"/utf8>>,500),
    {ok,#{products := [Q]}} = single([R#{name := Long,sku => Long,categories => [#{name => Long}]}]),
    ?assertEqual([160,64,36],[string:length(maps:get(K,Q)) || K <- [name,sku,category]]).

public_and_currency_test() ->
    R = #{prices := Prices} = row(1),
    USD = R#{prices := Prices#{currency_code := <<"USD">>}},
    ?assertEqual({error,unsupported_currency},single([USD])),
    ?assertEqual({error,unsupported_currency},single([R#{prices := Prices#{currency_minor_unit := 0}}])),
    Bad = [R#{type := <<"variable">>},R#{has_options => true},R#{is_password_protected => true},
           R#{status => <<"private">>},R#{catalog_visibility => <<"hidden">>},
           R#{prices := Prices#{price_range => #{min => <<"1">>,max => <<"2">>}}}] ++
          [R#{prices := Prices#{price := C}} ||
            C <- [null,<<"0">>,<<"">>,<<"-10">>,<<"+1">>,<<"3.98">>,3.98,<<"1000001">>]],
    ?assertEqual({error,empty_catalogue},single(Bad)),
    ?assertEqual({error,empty_catalogue},single([])),
    ?assertMatch({ok,#{products := [#{code := <<"2">>}] }},single([USD,row(2)|Bad])).

quantity_test() ->
    R = row(1),
    Values = [{R,99},{R#{is_in_stock := false},0},{R#{is_purchasable := false},0},
              {maps:remove(is_in_stock,R),0},{maps:remove(is_purchasable,R),0},
              {R#{is_on_backorder => true},0},{R#{stock_status => <<"onbackorder">>},0},
              {R#{sold_individually => true},1},{R#{low_stock_remaining => 3},3},
              {R#{low_stock_remaining => 8,add_to_cart => #{maximum => 5}},5},
              {R#{add_to_cart => #{minimum => 0.1,multiple_of => 0.1}},0}],
    [?assertMatch({ok,#{products := [#{limit := Expected}]}},single([Row])) || {Row,Expected} <- Values].

headers(N,Pages) ->
    #{<<"x-wp-total">> => integer_to_binary(N),<<"x-wp-totalpages">> => integer_to_binary(Pages)}.

pagination_test() ->
    Get = fun(?ROOT,Page) ->
        response([row(I) || I <- lists:seq(Page*100-99,Page*100)],headers(1000,10))
    end,
    {ok,#{total := 1000,products := Rows}} = erm_shop_woocommerce:fetch(?ROOT,Get),
    ?assertEqual(300,length(Rows)),
    ?assertMatch(#{code := <<"300">>},lists:last(Rows)),
    NoHeaders = fun
        (_,1) -> response([row(I) || I <- lists:seq(1,100)],#{});
        (_,2) -> response([row(101)],#{})
    end,
    ?assertMatch({ok,#{total := 101}},erm_shop_woocommerce:fetch(?ROOT,NoHeaders)).

partial_page_test() ->
    H = headers(101,2),
    First = response([row(I) || I <- lists:seq(1,100)],H),
    Fetch = fun(Last) -> erm_shop_woocommerce:fetch(?ROOT,fun(_,1) -> First; (_,2) -> Last end) end,
    ?assertMatch({ok,#{total := 101}},Fetch(response([row(101)],H))),
    ?assertEqual({error,{retry_after,120}},Fetch({error,{retry_after,120}})),
    Bad = [First,response([row(100)],H),response([row(101)],headers(102,2)),response([],H),
           response([row(101)],headers(101,3)),response([null],H),response([#{}],H),
           response([row(101)],#{}),{ok,<<"not JSON">>,H}],
    [?assertEqual({error,invalid_response},Fetch(X)) || X <- Bad].

cache_validation_test() ->
    {ok,#{products := [P]}} = single([row(7)]),
    Row = json:decode(iolist_to_binary(json:encode(P))),
    ?assertEqual(P,erm_shop_woocommerce:restore(Row)),
    Bad = [Row#{<<"limit">> := 100},Row#{<<"aud_cents">> := 4.0},Row#{<<"aud_cents">> := -1},
           Row#{<<"code">> := <<"../1">>},Row#{<<"sku">> := <<255>>},Row#{<<"name">> := <<>>},
           Row#{<<"name">> := <<"X\nY">>},Row#{<<"on_sale">> := 1},Row#{<<"sats">> => 10}],
    [?assertException(error,_,erm_shop_woocommerce:restore(Invalid)) || Invalid <- Bad].
