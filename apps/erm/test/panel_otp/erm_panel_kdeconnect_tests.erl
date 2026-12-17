-module(erm_panel_kdeconnect_tests).
-include_lib("eunit/include/eunit.hrl").
-define(K,erm_panel_kdeconnect).
-define(UI,erm_panel_devices).

device_counts_test() ->
    Names = #{<<"one">>=><<"Same">>,<<"two">>=><<"Same">>,<<"dev_3">>=><<"Desktop">>},
    View = ?K:snapshot(Names,[<<"old">>,<<"one">>,<<"one">>]),
    ?assertMatch(#{state:=ready,connected:=1,available:=2,
                   devices:=[#{id:=<<"one">>},#{id:=<<"dev_3">>},#{id:=<<"two">>}]},View),
    [First,_,Last] = maps:get(devices,View),
    ?assertNotEqual(?K:display_name(First,20),?K:display_name(Last,20)),
    ?assert(?K:eligible(<<"one">>,connected,View)),
    ?assertNot(?K:eligible(<<"two">>,connected,View)),
    ?assertNot(?K:eligible(<<"old">>,available,View)),
    ?assertNot(?K:eligible(<<"one">>,connected,?K:empty())).

untrusted_input_test() ->
    Names = #{<<>>=><<"Invalid">>,<<"x/y">>=><<"Injected">>,<<"p\n">>=><<"Newline">>,
              <<"x">>=><<" Phone\n",16#202E/utf8,"<b> ">>,<<"q">>=><<255>>,<<"z">>=><<>>},
    #{connected:=0,available:=3,devices:=Rows} = ?K:snapshot(Names,[<<"x/y">>]),
    ?assertEqual(#{<<"x">>=><<"Phone  <b>">>,<<"q">>=><<"q">>,<<"z">>=><<"z">>},
                 maps:from_list([{I,N} || #{id:=I,name:=N} <- Rows])).

badge_test() ->
    Ready = ?K:snapshot(#{},[]),
    ?assertEqual({<<"KDE  0 · 0"/utf8>>,<<"KDE Connect, 0 connected, 0 available to pair">>},
                 ?UI:caption(100,Ready)),
    ?assertMatch({<<"KDE  —"/utf8>>,_},?UI:caption(100,?K:empty())),
    ?assertMatch({<<"⇄ 2·1"/utf8>>,_},?UI:caption(60,Ready#{connected=>2,available=>1})),
    ?assertEqual(0,?UI:width(320)),
    ?assert(?UI:width(360)>0).

pagination_test() ->
    ?assertEqual({1,1,[]},?UI:page([],2,2)),
    ?assertEqual({1,3,[a,b]},?UI:page([a,b,c,d,e],2,0)),
    ?assertEqual({3,3,[e]},?UI:page([a,b,c,d,e],2,4)),
    ?assertEqual({1,1,[a]},?UI:page([a],2,3)).
