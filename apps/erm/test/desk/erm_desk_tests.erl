-module(erm_desk_tests).
-include_lib("eunit/include/eunit.hrl").

defaults_test() ->
    P = erm_desk:prefs(#{}),
    ?assertMatch(#{<<"city">>:=null,<<"image">>:=null,<<"theme">>:= <<"dusk">>,
                   <<"icons">>:=true,<<"hidden">>:=false,<<"single">>:=false},P),
    ?assertEqual(none,erm_desk:location(P)),
    ?assertEqual(P,erm_desk:prefs(#{<<"clock">>=>0,<<"theme">>=><<"bad">>,
                                   <<"bogus">>=>3,<<"image">>=><<"https://example.com">>,
                                   <<"city">>=>#{<<"name">>=><<"out">>,<<"lat">>=>91,<<"lon">>=>1}})).

pins_test() ->
    Keys = [<<(integer_to_binary(I))/binary,".desktop">> || I <- lists:seq(1,64)],
    Bad = [<<"/tmp/run.desktop">>,<<"x">>,null,42,<<0,".desktop">>],
    #{<<"pins">>:=Pins} = erm_desk:prefs(#{<<"pins">>=>Bad ++ [hd(Keys)|Keys]}),
    ?assertEqual(lists:sublist(Keys,48),Pins).

opt_in_test() ->
    City = #{<<"name">>=><<"Sydney">>,<<"lat">>=> -33.86,<<"lon">>=>151.21},
    P = erm_desk:prefs(#{<<"city">>=>City}),
    ?assertEqual({-33.86,151.21},erm_desk:location(P)),
    ?assertEqual(none,erm_desk:location(P#{<<"weather">>=>false})),
    ?assertEqual(none,erm_desk:location(P#{<<"city">>=>null})).

deadline_test() ->
    ?assertEqual(1500,erm_desk:remaining({running,1500000},500)),
    ?assertEqual(1499,erm_desk:remaining({running,1500000},1000)),
    ?assertEqual(0,erm_desk:remaining({running,100},200)),
    ?assertEqual(87,erm_desk:remaining({paused,87},200000)).

keyboard_focus_test() ->
    Reply = fun(Type,Id) ->
        <<1,32,42:16/native,1:32/native,Type:32/native,0:32,1:32/native,0:96,Id:32/native>>
    end,
    ?assert(erm_desk:may_focus_desktop(<<1,0,42:16/native,0:224>>)),
    ?assert(erm_desk:may_focus_desktop(Reply(33,0))),
    ?assertNot(erm_desk:may_focus_desktop(Reply(33,16#600003))),
    ?assertNot(erm_desk:may_focus_desktop(Reply(6,0))),
    ?assertNot(erm_desk:may_focus_desktop(<<1,32,0:240>>)).

persistence_test() ->
    Dir = filename:join(os:getenv("TMPDIR","/tmp"),"erm-desk-test-" ++ os:getpid()),
    ok = file:make_dir(Dir),
    try
        File = filename:join(Dir,"desk.json"),
        P = erm_desk:prefs(#{<<"theme">>=><<"night">>,<<"pins">>=>[<<"demo.desktop">>],
                             <<"image">>=><<"/tmp/π.png"/utf8>>}),
        ok = erm_desk:save(File,P),
        ?assertEqual(P,erm_desk:load(File)),
        ok = file:write_file(File,<<"{">>),
        ?assertEqual(none,erm_desk:location(erm_desk:load(File))),
        ?assertEqual(error,erm_desk:save(Dir,P))
    after file:del_dir_r(Dir) end.
