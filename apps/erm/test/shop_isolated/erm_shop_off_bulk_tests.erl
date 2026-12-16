-module(erm_shop_off_bulk_tests).
-include_lib("eunit/include/eunit.hrl").

read(Data,Store) ->
    Path = filename:join("/tmp","erm-off-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:write_file(Path,Data,[exclusive]),
    try erm_shop_off_bulk:read(Path,Store)
    after file:delete(Path) end.

tsv() ->
    <<"code\tproduct_name\tcountries_tags\tstores\tcategories_en\tbrands\tquantity\r\n"
      "002\tMalformed\ten:australia\tWoolworths\r\n"
      "001\tMilk\ten:australia,en:france\tColes, Woolworths\tDrinks,Milk\tFarm\t1 L\r\n"
      "001\tDuplicate\ten:australia\tColes\t\t\t\r\n"
      "003\tForeign\ten:uk\tWoolworths\ten:australia\t\t\r\n"
      "004\tToast\ten:australia\tALDI,IGA\tBread\t\t\r\n"
      "005\tOther\ten:australia\tWoolworths-NZ\t\t\t">>.

starter_test() ->
    Path = case code:priv_dir(erm) of
        {error,_} -> "priv/shop/off-au.jsonl";
        Dir -> filename:join([Dir,"shop","off-au.jsonl"])
    end,
    {ok,#{products := All}} = erm_shop_off_bulk:read(Path,australia),
    ?assert(lists:all(fun erm_shop_off:valid_product/1,All)),
    [begin
        {ok,#{products := Products}} = erm_shop_off_bulk:read(Path,Store),
        ?assert(length(Products) > 0),
        ?assertEqual([],Products -- All)
    end || Store <- [woolworths,coles,aldi,iga]].

csv_test() ->
    Input = tsv(),
    [begin
        ?assertMatch({ok,#{total := 1,products := [#{code := <<"001">>,category := <<"Milk">>,
            name := <<"Milk">>,brand := <<"Farm">>,quantity := <<"1 L">>}]}},read(B,woolworths)),
        ?assertMatch({ok,#{total := 1,products := [#{code := <<"001">>}]}},read(B,coles)),
        ?assertMatch({ok,#{total := 1,products := [#{code := <<"004">>}]}},read(B,aldi)),
        ?assertMatch({ok,#{total := 1,products := [#{code := <<"004">>}]}},read(B,iga)),
        ?assertMatch({ok,#{total := 3}},read(B,australia))
    end || B <- [Input,zlib:gzip(Input)]].

json_line(N) ->
    [json:encode(#{code => integer_to_binary(N),product_name => <<"Bread">>,
                   countries_tags => [<<"en:australia">>],stores_tags => [<<"coles">>]}),10].

jsonl_test() ->
    Long = [json:encode(#{code => <<"087">>,product_name => <<"Pear">>,
             notes => binary:copy(<<"x">>,131072),countries_tags => [<<"en:australia">>]}),10],
    Input = [Long,json_line(1),json_line(1),json_line(2)],
    [begin
        ?assertMatch({ok,#{total := 3}},read(B,australia)),
        ?assertMatch({ok,#{total := 2,products := [#{code := <<"1">>},#{code := <<"2">>}]}},read(B,coles)),
        ?assertEqual({error,empty_catalogue},read(B,woolworths))
    end || B <- [Input,zlib:gzip(Input),[zlib:gzip(Long),zlib:gzip(Input)]]].

bounded_test() ->
    Input = zlib:gzip([json_line(N) || N <- lists:seq(1,500)]),
    {ok,#{total := 300,products := Ps}} = read(Input,coles),
    ?assertEqual(300,length(Ps)),
    ?assertEqual(<<"300">>,maps:get(code,lists:last(Ps))).

invalid_test() ->
    Gz = zlib:gzip(tsv()),
    ?assertEqual({error,invalid_bulk},read(binary:part(Gz,0,byte_size(Gz)-1),coles)),
    ?assertEqual({error,invalid_bulk},read(<<"<html>access denied</html>">>,coles)),
    ?assertEqual({error,empty_catalogue},read(<<>>,australia)),
    ?assertEqual({error,bulk_unavailable},erm_shop_off_bulk:read("/dev/null",iga)).

changes_test() ->
    Row = #{code => <<"093">>,product_name => <<"Toast">>,
            countries_tags => [<<"en:australia">>],stores_tags => [<<"coles">>,<<"iga">>],
            categories_tags => [<<"en:sliced-bread">>],image => <<"/etc/passwd">>,sats => 2},
    Latest = Row#{product_name := <<"Fresh toast">>,stores_tags := [<<"Woolworths">>,<<"aldi">>]},
    Input = [json:encode(Row),10,json_line(2),json:encode(Row#{code := <<"2">>,countries_tags := [<<"en:france">>]}),
             10,json:encode(Latest)],
    {ok,Map} = erm_shop_off_bulk:changes(zlib:gzip(Input)),
    ?assertEqual([<<"093">>],maps:keys(Map)),
    Stores = maps:get(<<"093">>,Map),
    ?assertEqual([aldi,australia,woolworths],lists:sort(maps:keys(Stores))),
    [?assertEqual(#{name => <<"Fresh toast">>,code => <<"093">>,category => <<"sliced bread">>,
                   brand => <<>>,quantity => <<>>},P) || P <- maps:values(Stores)],
    ?assertEqual({ok,#{}},erm_shop_off_bulk:changes(zlib:gzip(json:encode(Row#{countries_tags := []})))).

changes_gzip_test() ->
    Both = iolist_to_binary([zlib:gzip(json_line(1)),zlib:gzip(json_line(2))]),
    ?assertMatch({ok,#{<<"1">> := _,<<"2">> := _}},erm_shop_off_bulk:changes(Both)),
    Cases = [<<"no gzip">>,binary:part(Both,0,byte_size(Both)-1),
             zlib:gzip([json_line(1),<<"broken">>]),zlib:gzip(binary:copy(<<" ">>,4194304))],
    [?assertEqual({error,invalid_bulk},erm_shop_off_bulk:changes(B)) || B <- Cases].

changes_limit_test_() ->
    {timeout,20,fun() ->
        Input = zlib:gzip([json_line(N) || N <- lists:seq(1,20001)]),
        ?assertEqual({error,invalid_bulk},erm_shop_off_bulk:changes(Input))
    end}.
