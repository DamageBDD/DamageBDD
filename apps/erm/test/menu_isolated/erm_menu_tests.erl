-module(erm_menu_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_menu_model,[new/3,query/2,move/2,page/1,info/1,choose/2,selection/1]).

ranking_test() ->
    Items = [<<"File Manager">>,<<"Mail client">>,<<"Web Mail">>,<<"Mail">>,
             #{label=><<"Contacts">>,keywords=><<"mail">>,value=>contacts}],
    S = new(Items,8,true),
    ?assertEqual([4,2,3,5],ids(query(S,<<"MAIL">>))),
    ?assertEqual([2,3,4,5],ids(query(new(Items,8,false),<<"mail">>))),
    ?assertEqual([1],ids(query(S,<<"flmgr">>))),
    ?assertEqual([3],ids(query(S,<<"mail web">>))),
    ?assertEqual([1,2,3,4,5],ids(query(S,<<"  ">>))).

ids(S) -> [Id || {Id,_,_} <- page(S)].

unicode_and_data_test() ->
    Rows = [#{value=>make_ref(),label=><<"Cafe",16#301/utf8>>,keywords=><<"account">>},
            #{value=>{id,7},label=><<"Café"/utf8>>,detail=><<"Office">>}],
    S = query(new(Rows,4,true),<<"CAFÉ"/utf8>>),
    ?assertEqual([1,2],ids(S)),
    ?assertEqual({ok,{id,7}},selection(move(S,next))),
    ?assertEqual({ok,{id,7}},selection(query(S,<<"office café"/utf8>>))),
    [{_,_,Preview}|_] = page(S),
    ?assertNot(maps:is_key(value,Preview)),
    ?assertNot(maps:is_key(keywords,Preview)).

navigation_test() ->
    S = new([integer_to_binary(N) || N <- lists:seq(1,20)],8,true),
    ?assertEqual({1,20,20},info(S)),
    ?assertEqual([17,18,19,20],ids(move(S,previous))),
    ?assertEqual(none,choose(S,9)),
    ?assertEqual({ok,<<"1">>},selection(move(move(S,previous),next))),
    P = move(move(S,page_down),page_down),
    ?assertEqual({ok,<<"17">>},selection(P)),
    ?assertEqual({ok,<<"9">>},selection(move(P,page_up))),
    ?assertEqual(none,choose(query(S,<<"11">>),1)),
    ?assertEqual({ok,<<"11">>},selection(query(S,<<"11">>))).

empty_test() ->
    lists:foreach(fun(S) ->
        ?assertEqual(none,selection(move(S,next))),
        ?assertEqual([],page(S)),
        ?assertEqual(none,choose(S,1))
    end,[new([],3,true),query(new([<<"old">>],3,false),<<"new">>)]).

stdin_test() ->
    Text = <<"one\r\n\ntwo\ntwo\n">>,
    Rows = erm_menu:parse("index",Text),
    ?assertEqual([<<"one">>,<<>>,<<"two">>,<<"two">>],[L || #{label:=L} <- Rows]),
    ?assertEqual({ok,<<"3">>},selection(move(query(new(Rows,4,true),<<"two">>),next))),
    ?assertEqual({ok,<<"  α β  "/utf8>>},selection(new(erm_menu:parse("dmenu",<<"  α β  "/utf8>>),4,true))),
    ?assertEqual([],erm_menu:parse("tabs",<<>>)).

browser_metadata_test() ->
    Text = <<"[web] Browser — Docs"/utf8,0,"meta",31,"hidden words",31,"urgent",31,"true\n",
             "[web] Browser — Docs"/utf8,0,"meta",31,"second\n">>,
    S = new(erm_menu:parse("windows",Text),6,false),
    ?assertMatch([{1,_,#{label:= <<"[web] Browser">>,urgent:=true,detail:= <<"Docs">>}}],
                 page(query(S,<<"hidden">>))),
    ?assertEqual({ok,<<"1">>},selection(query(S,<<"second">>))).

title_first_test() ->
    Text = <<"Plan — β — notes"/utf8,0,"meta",31,"term1",31,"detail",31,
             "Editor — main  [work]"/utf8,31,"urgent",31,"true\n",
             "Docs — tips"/utf8,0,"meta",31,"keyword",31,"detail",31,
             "Firefox  [web · tab]  https://example.org"/utf8,31,"kind",31,"tab\n">>,
    S = new(erm_menu:parse("windows",Text),6,false),
    ?assertMatch([{1,_,#{label:= <<"Plan — β — notes"/utf8>>,urgent:=true,
                          detail:= <<"Editor — main  [work]"/utf8>>}},
                  {2,_,#{label:= <<"Docs — tips"/utf8>>,icon:= <<"web-browser-symbolic">>}}],page(S)),
    ?assertEqual({ok,<<"0">>},selection(query(S,<<"editor work term1">>))),
    ?assertEqual({ok,<<"1">>},selection(query(S,<<"firefox web keyword example.org">>))).

current_tag_first_test() ->
    Tag = <<"dev  [東京]"/utf8>>,
    Text = iolist_to_binary([["Report",0,"meta",31,Key,31,"detail",31,"Editor",31,"tag",31,T,"\n"]
                             || {Key,T} <- [{"plan","web"},{"notes",Tag},{"notes","web"},{"plan",Tag}]]),
    Rows = erm_menu:parse("windows",Text),
    Grouped = erm_window_layout:group(Tag,Rows),
    ?assertEqual([<<"1">>,<<"3">>,<<"0">>,<<"2">>],[V || #{value:=V} <- Grouped]),
    Boundary = fun(S) -> erm_window_layout:boundary([I || {_,_,I} <- page(S)]) end,
    S = new(Grouped,6,false),
    ?assertEqual({1,4,4},info(S)),
    ?assertEqual(3,Boundary(S)),
    ?assertEqual({ok,<<"0">>},selection(move(move(S,next),next))),
    Filtered = query(S,<<"plan">>),
    ?assertEqual(2,Boundary(Filtered)),
    ?assertEqual({ok,<<"3">>},selection(Filtered)),
    ?assertEqual({ok,<<"0">>},selection(move(Filtered,next))),
    ?assertEqual(none,Boundary(query(S,<<"missing">>))),
    First = new(Grouped,2,false),
    ?assertEqual(none,Boundary(First)),
    ?assertEqual(none,Boundary(move(First,page_down))).

%% The loop treats any linked process exit as a display disconnect.
accept_before_paint_test_() -> {spawn, fun accept_before_paint/0}.
accept_before_paint() ->
    {V,M} = fixture(),
    self() ! {gtkgs,input,keypress,query,['Return',<<"second">>]},
    ?assertEqual({ok,<<"second">>},run(V,M)).

cancel_and_stale_test_() -> {spawn, fun cancel_and_stale/0}.
cancel_and_stale() ->
    {V,M} = fixture(),
    self() ! {gtkgs,input,keypress,query,['Return',<<"no match">>]},
    self() ! {gtkgs,button,click,{choose,1},[]},
    self() ! {gtkgs,window,keypress,[],[escape,<<>>]},
    ?assertEqual(cancel,run(V,M)),
    self() ! {gtkgs,window,destroy,[],[]},
    ?assertEqual(cancel,run(V,M)).

fixture() -> {#{window=>window,entry=>input},new([<<"first">>,<<"second">>],4,true)}.
run(V,M) -> erm_menu:loop(V,M,#{socket=>socket},{make_ref(),make_ref()},true).

%% Exercise the real GTKGS request format without opening an X display.
%% The keyboard window never receives focus, even when navigating by touch.
picker_focus_test() ->
    with_renderer(fun(Ref,Calls) ->
        Win = Ref(window), Entry = Ref(input),
        [begin
             View = #{window=>Win,entry=>Entry,layout=>#{style=>Style},slots=>Slots},
             ok = erm_menu_view:show(View),
             ?assertEqual([{window,[{show,true}]},{input,[{setfocus,true}]}],Calls())
         end || Style <- ["em_phone","em_touch","em_desktop"],
                Slots <- [[],[#{children=>#{target=>Ref(first)}}]]]
    end).

picker_page_enter_test_() -> {spawn,fun() ->
    with_renderer(fun(Ref,Calls) ->
        Entry = Ref(input),
        Model = new([<<"app 1">>,<<"app 2">>,<<"app 3">>,<<"app 4">>],2,false),
        self() ! {gtkgs,Entry,change,query,[#{text=><<"app">>}]},
        self() ! {gtkgs,Ref(next),click,page_down,[]},
        %% Native and virtual Return use the same GTK entry activation event.
        self() ! {gtkgs,Entry,keypress,query,['Return',<<"app">>]},
        ?assertEqual({ok,<<"app 3">>},run(#{window=>Ref(window),entry=>Entry},Model)),
        ?assertEqual([{input,[{setfocus,true}]}],Calls())
    end)
end}.

picker_scroll_test() ->
    with_renderer(fun(Ref,Calls) ->
        Rows = [<<"one">>,<<"two">>,<<"three">>],
        Model = new(Rows,3,false),
        [begin
             V = #{count=>Ref(count),empty=>Ref(empty),accept=>Ref(accept),
                   results=>Ref(results),layout=>#{rows=>3},info=>info(Model),
                   slots=>[#{last=>R} || R <- page(M)]},
             erm_menu_view:render(V,M),
             ?assertEqual({results,[{scroll_y,Y}]},lists:last(Calls()))
         end || {M,Y} <- [{move(Model,next),90.0},{move(Model,previous),180.0},{Model,0}]]
    end).

with_renderer(Test) ->
    Server = spawn_link(fun() -> renderer([]) end),
    try Test(fun(Id) -> {gtkgs_ref,Server,Id} end,
             fun() -> gen_server:call(Server,calls) end)
    after Server ! stop end.

renderer(Calls) ->
    receive
        {'$gen_call',From,{config,_,{gtkgs_ref,_,Id},Options}} ->
            gen_server:reply(From,ok), renderer([{Id,Options}|Calls]);
        {'$gen_call',From,{read,_,_,text}} ->
            gen_server:reply(From,<<"app">>), renderer(Calls);
        {'$gen_call',From,{read,_,_,scroll_max}} ->
            gen_server:reply(From,180.0), renderer(Calls);
        {'$gen_call',From,calls} ->
            gen_server:reply(From,lists:reverse(Calls)), renderer([]);
        stop -> ok
    end.

focus_test() ->
    ?assertEqual(ignore,erm_menu_x11:event(#{},<<10,3,0:48,1,0:184>>)),
    ?assertEqual(ignore,erm_menu_x11:event(#{},<<10,2,0:48,0,0:184>>)),
    ?assertEqual(cancel,erm_menu_x11:event(#{},<<10,3,0:48,0,0:184>>)),
    ?assertEqual(cancel,erm_menu_x11:event(#{},<<29,0:248>>)).

layout_test() ->
    {Width,Rows,_} = erm_menu_view:layout(360,600,true),
    ?assert(Width<360 andalso Rows>=1),
    ?assertMatch({_,7,"em_touch"},erm_menu_view:layout(1920,1080,true)).

phone_layout_test() ->
    ?assertEqual(phone,erm_menu:touch("pinephone","0")),
    ?assertEqual(phone,erm_menu:touch("pinephone",false)),
    ?assertEqual(true,erm_menu:touch(false,"1")),
    ?assertEqual(false,erm_menu:touch(false,false)),
    Rows = [#{label=>binary:copy(<<"Long title ">>,100),value=>N} || N <- lists:seq(1,40)],
    lists:foreach(fun({W,H}) ->
        #{width:=Width,height:=Height,per:=Per,columns:=1,style:="em_phone"} =
            Plan = erm_menu_view:plan(W,H,#{touch=>phone,layout=>windows},Rows),
        ?assert(Width < W andalso Height < H andalso Per > 0),
        ?assert(Height >= 276 + 96*Per),
        ?assertEqual(Plan,erm_menu_view:plan(W,H,#{touch=>phone},Rows)),
        ?assertEqual({ok,1+Per},selection(move(new(Rows,Per,false),page_down))),
        #{height:=PanelHeight,per:=PanelPer,columns:=1} =
            erm_window_layout:plan(phone_panel,{W,H},Rows),
        ?assert(PanelHeight =< H andalso PanelHeight >= 220 + 96*PanelPer)
    end,[{360,620},{720,640},{720,1344},{1440,624}]),
    %% No empty block is reserved for a keyboard inside the picker.
    ?assertMatch(#{per:=1,height:=372},
        erm_menu_view:plan(720,1344,#{touch=>phone},[hd(Rows)])),
    ?assertMatch(#{per:=1,height:=H} when H < 360,
        erm_menu_view:plan(720,360,#{touch=>phone},[])).

phone_row_test() ->
    Row = #{label=><<"Budget">>,detail=><<"Editor [work]">>,icon=><<"accessories-text-editor">>,
            keywords=><<"secret">>,value=>make_ref()},
    [Visible] = page(new([Row],1,false)),
    [{target,_,Props}] = erm_menu_view:fields(Visible,44,#{style=>"em_phone"}),
    ?assertEqual({choose,1},proplists:get_value(data,Props)),
    ?assertEqual(<<"Budget\nEditor [work]">>,proplists:get_value(label,Props)),
    ?assertEqual(start,proplists:get_value(icon_position,Props)),
    ?assertEqual(maps:get(icon,Row),proplists:get_value(icon_name,Props)),
    Rows = erm_menu:parse("windows",<<"Chat",0,"detail",31,"erm_chat  [work]",31,"tag",31,"work">>),
    [Window] = page(new(Rows,1,false)),
    [{target,_,Opts}] = erm_menu_view:fields(Window,44,#{style=>"em_phone"}),
    ?assertEqual(erm_launcher_catalog:window_icon(<<"erm_chat">>),proplists:get_value(icon_name,Opts)).

large_window_page_test() ->
    Rows = [#{label=><<"Report">>,value=>I,detail=>integer_to_binary(I)}
            || I <- lists:seq(1,40)],
    #{per:=Per,columns:=2} = erm_window_layout:plan(compact,{1888,1056},Rows),
    S = new(Rows,Per,false),
    ?assertEqual(40,length(page(S))),
    ?assertEqual({ok,40},selection(move(S,page_down))),
    ?assertEqual({ok,40},selection(query(S,<<"40">>))),
    ?assertEqual(none,choose(query(S,<<"40">>),1)).

window_detail_test() ->
    Title = binary:copy(<<"Working tree ">>,6),
    URL = binary:copy(<<"https://example.org/">>,40),
    Row = #{label=>Title,detail=>URL},
    Plan = erm_window_layout:plan(desktop,{1888,1056},[Row]),
    {Title,Detail} = erm_window_layout:fields(Row,Plan),
    ?assert(byte_size(Detail) < byte_size(URL)),
    ?assert(maps:get(width,Plan) < 1888),
    ?assertMatch(#{columns:=1,per:=8},erm_window_layout:plan(touch,{720,720},lists:duplicate(15,Row))).

output_limits_test() ->
    ?assertEqual({ok,<<"\n  hi  \n">>},erm_menu_exec:run("printf",["\n  hi  \n"],1000,40)),
    ?assertEqual({error,too_large},erm_menu_exec:run("printf",["abc"],1000,2)),
    ?assertEqual({error,not_found},erm_menu_exec:run("/nonexistent/erm-test",[],1000,10)),
    ?assertEqual({error,timeout},erm_menu_exec:run("sleep",["2"],10,4)).

hook_routing_test() ->
    Read = fun(Line) -> erm_menu_session:request(Line,<<"314">>) end,
    ?assertEqual(stop,Read(<<"reload">>)),
    ?assertEqual(stop,Read(<<"erm_menu\tstop">>)),
    [ begin
          Arg = list_to_binary(Mode),
          ?assertEqual(Mode,Read(<<"erm_menu\t314\t",Arg/binary>>))
      end || Mode <- ["windows","tabs","apps","passmenu","clipmenu"] ],
    [?assertEqual(ignore,Read(Line)) || Line <- [
        <<"erm_menu\t315\tapps">>, <<"erm_menu\t314\tpasscopy">>,
        <<"erm_menu\t314\tpassmenu\tentry">>, <<"erm_menu\t314\tsession">>,
        <<"focus_changed\t0x400\term_menu\t314\tapps">>, <<"reload\ttoo_long">>]].
