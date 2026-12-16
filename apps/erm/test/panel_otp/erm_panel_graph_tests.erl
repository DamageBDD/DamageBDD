-module(erm_panel_graph_tests).
-include_lib("eunit/include/eunit.hrl").

%% Check the pixels that GTK receives. The shared encoder emits one IDAT
%% block with unfiltered 8-bit RGBA rows.
image(Css, Chart) ->
    Marker = iolist_to_binary([".ep .ep_", Chart, " { background-image: url(\"data:image/png;base64,"]),
    [_,Rest] = binary:split(Css, Marker),
    [Base64,_] = binary:split(Rest, <<"\")">>),
    <<137,"PNG",13,10,26,10,13:32,"IHDR",160:32,38:32,8,6,0,0,0,_:32,
      N:32,"IDAT",Compressed:N/binary,_/binary>> = base64:decode(Base64),
    Data = zlib:uncompress(Compressed),
    Pixels = << <<Row/binary>> || <<0,Row:640/binary>> <= Data >>,
    ?assertEqual(160*38*4, byte_size(Pixels)),
    Pixels.

pixel(Pixels,X,Y) -> binary:part(Pixels, (Y*160+X)*4, 4).

empty_test() ->
    Css = erm_panel_graph:css([]),
    [Blank,Blank,Blank,Blank] = [image(Css, K) || K <- ["cpu","memory","network","disk"]],
    ?assertMatch(<<_:24,0>>, pixel(Blank, 60, 20)),
    ?assertMatch(<<_:24,A>> when A > 0 andalso A < 50, pixel(Blank, 60, 24)).

latest_at_right_test() ->
    Css = erm_panel_graph:css([#{cpu => 100, memory => 0}, #{cpu => undefined}]),
    Cpu = image(Css, "cpu"),
    ?assertEqual(<<96,229,196,255>>, pixel(Cpu, 157, 2)),
    ?assertEqual(<<124,186,255,255>>, pixel(image(Css, "memory"), 157, 35)),
    ?assertMatch(<<_:24,0>>, pixel(Cpu, 140, 7)).

rate_scales_test() ->
    Css = erm_panel_graph:css([#{rx => 300, tx => 100, read => 0, write => 90000}]),
    Network = image(Css, "network"),
    Disk = image(Css, "disk"),
    ?assertEqual(<<96,229,196,255>>, pixel(Network, 157, 2)),
    ?assertEqual(<<124,186,255,255>>, pixel(Network, 157, 24)),
    ?assertEqual(<<96,229,196,255>>, pixel(Disk, 157, 35)),
    ?assertEqual(<<124,186,255,255>>, pixel(Disk, 157, 2)).

window_and_gap_test() ->
    Run = lists:duplicate(24, #{cpu => 100}),
    History = Run ++ lists:duplicate(12, #{cpu => undefined}) ++ Run,
    Css = erm_panel_graph:css(History),
    ?assert(Css =:= erm_panel_graph:css(History ++ [#{cpu => 0, tx => 99}])),
    Cpu = image(Css, "cpu"),
    ?assertMatch(<<96,229,196,_>>, pixel(Cpu, 2, 2)),
    ?assertMatch(<<_:24,0>>, pixel(Cpu, 80, 7)),
    <<_:24,Upper>> = pixel(Cpu, 120, 7),
    <<_:24,Lower>> = pixel(Cpu, 120, 32),
    ?assert(Upper > Lower andalso Lower > 0).
