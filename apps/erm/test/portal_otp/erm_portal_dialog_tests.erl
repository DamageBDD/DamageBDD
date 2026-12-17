-module(erm_portal_dialog_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_portal_dialog,[step/2]).

dialog_test_() ->
    {setup,fun fixture/0,fun file:del_dir_r/1,
     {with,[fun navigation/1,fun pointer/1,fun marks/1,fun directories/1,
             fun filters/1,fun save/1,fun save_files/1,fun stale/1]}}.

fixture() ->
    Suffix = binary:encode_hex(crypto:strong_rand_bytes(8)),
    D = filename:join(os:getenv("TMPDIR","/tmp"),<<"erm-test-",Suffix/binary>>),
    ok = file:make_dir(D),
    ok = file:make_dir(filename:join(D,<<"Photos">>)),
    [ok = file:write_file(filename:join(D,F),<<"unchanged">>) ||
        F <- [<<"Alpha.txt">>,<<"Bravo.png">>,<<"Charlie #2.txt">>,<<".hidden">>,<<"Photos/X.jpg">>]],
    D.

new(D,Method,Opts) ->
    erm_portal_dialog:new(Method,Opts#{<<"current_folder">>=>{<<"ay">>,<<D/binary,0>>}},2).
run(S,Actions) -> lists:foldl(fun erm_portal_dialog:step/2,S,Actions).
uri(D,F) ->
    P = case F of <<>> -> D; _ -> filename:join(D,F) end,
    <<"file://",(uri_string:quote(P,"/"))/binary>>.
success(D,Names) -> {0,#{<<"uris">>=>{<<"as">>,[uri(D,F) || F <- Names]}}}.

navigation(D) ->
    S = new(D,open,#{}),
    ?assertMatch(#{pos:=1},step(previous,S)),
    ?assertMatch(#{pos:=3},step(page_down,S)),
    ?assertEqual(success(D,[<<"Bravo.png">>]),run(S,[page_down,enter])),
    ?assertEqual(success(D,[<<"Charlie #2.txt">>]),run(S,[page_down,page_down,enter])),
    ?assertEqual(success(D,[<<"Alpha.txt">>]),run(S,[page_down,next,page_up,accept])),
    ?assertEqual(success(D,[<<"Photos/X.jpg">>]),run(S,[enter,enter])),
    ?assertEqual(success(D,[<<"Photos/X.jpg">>]),run(S,[location,{query,<<"Photos/X.jpg">>},enter])),
    ?assertEqual(success(D,[<<".hidden">>]),run(S,[{query,<<"hid">>},hidden,enter])),
    ?assertMatch(#{pos:=0},run(S,[{query,<<"missing">>},accept])),
    ?assertEqual({1,#{}},run(S,[enter,parent,cancel])).

pointer(D) ->
    S = new(D,open,#{}),
    File = filename:join(D,<<"Alpha.txt">>),
    %% A single click selects. A stale row reference cannot select a new item.
    Click = {click,2,File},
    ?assertMatch(#{pos:=2},step(Click,S)),
    ?assertEqual(success(D,[<<"Alpha.txt">>]),run(S,[Click,accept])),
    Filtered = step({query,<<"TXT">>},S),
    ?assertEqual(Filtered,step(Click,Filtered)),
    ?assertEqual(success(D,[<<"Photos/X.jpg">>]),
                 run(S,[{click,1,filename:join(D,<<"Photos">>)},accept])).

marks(D) ->
    S = new(D,open,#{<<"multiple">>=>{<<"b">>,true}}),
    ?assertMatch(#{marked:=[]},step(mark,S)),
    M = run(S,[{query,<<"bravo">>},mark,{query,<<"alpha">>},mark]),
    ?assertEqual(success(D,[<<"Bravo.png">>,<<"Alpha.txt">>]),step(accept,M)),
    ?assertEqual(success(D,[<<"Bravo.png">>]),run(M,[mark,accept])),
    ?assertMatch(#{marked:=[]},step(clear,M)),
    ?assertMatch(#{marked:=[]},run(M,[{query,<<"photos">>},enter])).

directories(D) ->
    S = new(D,open,#{<<"multiple">>=>{<<"b">>,true},<<"directory">>=>{<<"b">>,true}}),
    ?assertEqual(1,tuple_size(maps:get(matches,S))),
    ?assertEqual(success(D,[<<>>]),step(accept,S)),
    ?assertEqual(success(D,[<<"Photos">>]),run(S,[enter,accept])),
    ?assertEqual(success(D,[<<"Photos">>]),run(S,[mark,accept])),
    ?assertEqual(success(D,[<<"Photos">>]),
                 run(S,[{toggle,1,filename:join(D,<<"Photos">>)},accept])),
    ?assertMatch(#{notice:= <<_,_/binary>>},run(S,[{query,<<"./Alpha.txt">>},accept])).

filters(D) ->
    Text = {<<"Text">>,[{0,<<"*.txt">>}]},
    Png = {<<"PNG">>,[{1,<<"image/png">>}]},
    S = new(D,open,#{<<"filters">>=>{<<"a(sa(us))">>,[Text,Png]},
                     <<"current_filter">>=>{<<"(sa(us))">>,Png},
                     <<"choices">>=>{<<"a(ssa(ss)s)">>,[
                         {<<"edit">>,<<"Editable">>,[],<<"false">>},
                         {<<"size">>,<<"Size">>,[{<<"s">>,<<"Small">>},{<<"l">>,<<"Large">>}],<<"l">>}]}}),
    ?assertEqual(2,tuple_size(maps:get(matches,S))),
    {0,R} = run(S,[filter,choice,next_choice,choice,next,enter]),
    ?assertEqual({<<"(sa(us))">>,Text},maps:get(<<"current_filter">>,R)),
    ?assertEqual({<<"as">>,[uri(D,<<"Alpha.txt">>)]},maps:get(<<"uris">>,R)),
    {<<"a(ss)">>,Cs} = maps:get(<<"choices">>,R),
    ?assertEqual(#{<<"edit">>=><<"true">>,<<"size">>=><<"s">>},maps:from_list(Cs)).

save(D) ->
    S = new(D,save,#{<<"current_name">>=>{<<"s">>,<<"Alpha.txt">>}}),
    Prompt = step(accept,S),
    ?assertMatch(#{confirm:=[_]},Prompt),
    ?assertEqual(success(D,[<<"Alpha.txt">>]),step(accept,Prompt)),
    ?assertEqual({ok,<<"unchanged">>},file:read_file(filename:join(D,<<"Alpha.txt">>))),
    ?assertMatch(#{confirm:=none},step({name,<<"Bravo.png">>},Prompt)),
    ?assertEqual(success(D,[<<"new.txt">>]),run(Prompt,[{name,<<"new.txt">>},accept])),
    ?assertNot(filelib:is_file(filename:join(D,<<"new.txt">>))).

save_files(D) ->
    S = new(D,save_files,#{<<"files">>=>{<<"aay">>,[<<"z.txt",0>>,<<"Alpha.txt",0>>]}}),
    ?assertMatch(#{confirm:=[_,_]},step(accept,S)),
    ?assertEqual(success(D,[<<"z.txt">>,<<"Alpha.txt">>]),run(S,[accept,accept])),
    ?assertEqual(success(D,[<<"Photos/z.txt">>,<<"Photos/Alpha.txt">>]),run(S,[enter,accept])).

stale(D) ->
    S = new(D,open,#{}),
    ok = file:delete(filename:join(D,<<"Alpha.txt">>)),
    ?assertMatch(#{notice:= <<_,_/binary>>},run(S,[next,accept])).
