-module(erm_panel_icons_tests).
-include_lib("eunit/include/eunit.hrl").

png_test() ->
    Rgba = <<255,0,0,64, 0,255,0,0>>,
    Image = erm_panel_icons:png(2, 1, Rgba),
    ?assertEqual({2, 1, <<0,Rgba/binary>>}, unpack(Image)),
    ?assertError(function_clause, erm_panel_icons:png(2, 2, Rgba)).

pixmap_precedes_theme_test() ->
    Argb = <<255,1,2,3, 128,4,5,6, 0,7,8,9, 127,10,11,12>>,
    Item = #{pixmap => {2, 2, Argb}, icon => <<"should-not-appear">>},
    ?assertEqual(<<>>, erm_panel_icons:label(Item)),
    Css = erm_panel_icons:css([Item]),
    ?assertEqual(nomatch, binary:match(Css, <<"should-not-appear">>)),
    ?assertEqual({2, 2, <<0, 1,2,3,255, 4,5,6,128, 0, 7,8,9,0, 10,11,12,127>>},
                 unpack(embedded_png(Css))).

bound_large_images_test() ->
    Pixels = binary:copy(<<255,7,8,9>>, 512*512),
    Css = erm_panel_icons:css([#{pixmap => {512,512,Pixels}}]),
    Row = binary:copy(<<7,8,9,255>>, 36),
    ?assertEqual({36, 36, binary:copy(<<0,Row/binary>>, 36)}, unpack(embedded_png(Css))).

theme_and_initials_test() ->
    Missing = #{title => <<"  école-des arts"/utf8>>, pixmap => {1,1,<<2>>}},
    Named = Missing#{icon => <<"org.example.Mail-symbolic">>, icon_path => <<"/tmp/app">>},
    ?assertEqual(<<"ÉD"/utf8>>, erm_panel_icons:label(Missing)),
    ?assertEqual(<<"?">>, erm_panel_icons:label(#{title => <<255>>})),
    ?assertEqual(<<>>, erm_panel_icons:label(Named)),
    Css = erm_panel_icons:css([Missing, Named]),
    ?assertNotEqual(nomatch,binary:match(Css,<<"background-size: 18px 18px">>)),
    Phone = erm_panel_icons:css([Missing,Named],36),
    ?assertNotEqual(nomatch,binary:match(Phone,<<"background-size: 36px 36px">>)),
    ?assertMatch(<<".ep button.ep_icon2 ", _/binary>>, Css),
    ?assertNotEqual(nomatch, binary:match(Css, <<"-gtk-icontheme(\"org.example.Mail-symbolic\")">>)),
    ?assertEqual(nomatch, binary:match(Css, <<"/tmp/app">>)).

unsafe_names_test() ->
    lists:foreach(fun(Name) ->
        Item = #{icon => Name, title => <<"Example App">>},
        ?assertEqual(<<"EA">>, erm_panel_icons:label(Item)),
        ?assertEqual(<<>>, erm_panel_icons:css([Item]))
    end, [<<>>, <<"../relative">>, <<"/tmp/app.png">>, <<"https://example.org/app">>,
          <<"foo\"); } * { color: red">>, <<"name\n">>, binary:copy(<<"a">>, 256)]).

embedded_png(Css) ->
    [_, Tail] = binary:split(Css, <<"url(\"data:image/png;base64,">>),
    [Data, _] = binary:split(Tail, <<"\")">>),
    base64:decode(Data).

unpack(<<137,80,78,71,13,10,26,10,Chunks/binary>>) ->
    {<<W:32,H:32,8,6,0,0,0>>, Rest} = read_chunk(<<"IHDR">>, Chunks),
    {Compressed, End} = read_chunk(<<"IDAT">>, Rest),
    {<<>>, <<>>} = read_chunk(<<"IEND">>, End),
    {W, H, zlib:uncompress(Compressed)}.

read_chunk(Tag, <<Len:32,Kind:4/binary,Data:Len/binary,CRC:32,Rest/binary>>) ->
    ?assertEqual(Tag, Kind),
    ?assertEqual(erlang:crc32(<<Tag/binary,Data/binary>>), CRC),
    {Data, Rest}.
