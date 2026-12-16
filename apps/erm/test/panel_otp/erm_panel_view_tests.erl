-module(erm_panel_view_tests).
-include_lib("eunit/include/eunit.hrl").
-define(V,erm_panel_view).

config_test() ->
    Get = fun(M) -> erm_panel:config(fun(K,D) -> maps:get(K,M,D) end) end,
    ?assertMatch(#{edge:=top,height:=38,primary:=0,zones:=[_,_,_,_]}, Get(#{})),
    ?assertMatch(#{edge:=bottom,height:=80,primary:=3,zones:=[]},
                 Get(#{"ERM_PANEL_EDGE"=>"bottom","ERM_PANEL_HEIGHT"=>"80",
                       "ERM_PANEL_PRIMARY"=>"3","ERM_PANEL_ZONES"=>""})),
    ?assertMatch(#{edge:=top,height:=54,primary:=0,zones:=[<<"America/New_York">>]},
                 Get(#{"PLATFORM"=>"pinephone","ERM_PANEL_HEIGHT"=>"400",
                       "ERM_PANEL_EDGE"=>"left","ERM_PANEL_PRIMARY"=>"-1",
                       "ERM_PANEL_ZONES"=>" America/New_York,America/New_York"})).

geometry_test() ->
    B = #{rect=>{900,20,720,38},monitor=>#{rect=>{900,20,720,900}}},
    ?assertEqual({1126,58,490,566},erm_panel_flyout:geometry(B,{right,490,566},top)),
    Short = B#{rect=>{900,462,320,38},monitor=>#{rect=>{900,20,320,480}}},
    ?assertEqual({904,30,312,432},erm_panel_flyout:geometry(Short,{right,490,566},bottom)),
    ?assertMatch(#{clock_width:=72,pins:=0},?V:layout(320)),
    ?assertMatch(#{pins:=2},?V:layout(1920)).

monitor_focus_test() ->
    Tags = [{$#,<<"1">>},{$-,<<"2">>},{$:,<<"3">>}],
    Other = [{$+,<<"1">>},{$%,<<"2">>},{$:,<<"3">>}],
    %% Invalid dummy refs make any unexpected GTK call fail the test.
    D = #{index=>0,tags=>Tags,title=><<>>,focused=>true},
    B = #{monitor=>D,index=>0,width=>1440,tag_budget=>400,tag_slots=>?V:tag_slots(full,Tags),
          tag_refs=>[a,b,c],tag_box=>box,title=>title},
    Next = D#{tags=>Other,focused=>false},
    ?assertMatch(#{monitor:=Next,tag_refs:=[a,b,c],tag_layout:={_,full}},?V:update(B,Next)),
    ?assertEqual(?V:tag_slots(compact,Tags),?V:tag_slots(compact,Other)).

tag_changes_test() ->
    {Keys,Old} = ?V:tag_slots(full,[{$#,<<"1">>},{$.,<<"2">>},{$!,<<"3">>}]),
    {Keys,New} = ?V:tag_slots(full,[{$:,<<"1">>},{$#,<<"2">>},{$!,<<"3">>}]),
    ?assertEqual(<<"ep_tags ep_selected1 ep_empty2 ep_urgent3">>,?V:tag_classes(Old)),
    ?assertEqual(<<"ep_tags ep_occupied1 ep_selected2 ep_urgent3">>,?V:tag_classes(New)),
    {[A],Styles} = ?V:tag_slots(compact,[{$#,<<"1">>}]),
    {[B],Styles} = ?V:tag_slots(compact,[{$#,<<"2">>}]),
    ?assertEqual([{label,<<"2 ▾"/utf8>>}],?V:tag_patch(0,A,B)),
    ?assertEqual({open,3,tags},proplists:get_value(data,?V:tag_patch(3,hd(Keys),A))).

rename_tag_test() ->
    Name = <<"東京-work"/utf8>>,
    {[A,B],_} = ?V:tag_slots(full,[{$:,<<"1">>},{$:,Name}]),
    Opts = ?V:tag_patch(1,A,B),
    ?assertEqual({use,1,Name},proplists:get_value(data,Opts)),
    ?assertEqual(?V:clip(Name,6),proplists:get_value(label,Opts)),
    ?assertEqual(<<"Workspace ",Name/binary>>,proplists:get_value(tooltip,Opts)),
    ?assertEqual(proplists:get_value(tooltip,Opts),proplists:get_value(accessible_label,Opts)),
    ?assertNot(proplists:is_defined(class,Opts)).

tray_pages_test() ->
    %% Page with both StatusNotifier and XEmbed, then a native-only page,
    %% and wrap back to the first page without losing or duplicating icons.
    ?assertEqual({0,3,0,4,0,0},?V:page(5,5,6,0)),
    ?assertEqual({1,3,4,1,0,3},?V:page(5,5,6,1)),
    ?assertEqual({2,3,8,0,3,3},?V:page(5,5,6,2)),
    ?assertEqual({0,3,0,4,0,0},?V:page(5,5,6,3)),
    ?assertEqual({0,1,0,0,0,0},?V:page(5,0,0,1)).

pointer_test() ->
    Bar = #{rect=>{1440,862,900,38},clock_width=>174,icons=>[#{id=>a},#{id=>b}],icon_x=>2114},
    ?assertEqual(outside,?V:hit(Bar,2130,861)),
    ?assertEqual(bar,?V:hit(Bar,2113,862)),
    ?assertEqual({icon,a},?V:hit(Bar,2139,863)),
    ?assertEqual({icon,b},?V:hit(Bar,2140,899)),
    ?assertEqual(clock,?V:hit(Bar,2166,899)),
    ?assertEqual(outside,?V:hit(Bar,2166,900)).

text_test() ->
    ?assertEqual(<<"a b">>,?V:clip(<<"a\nb">>,5)),
    ?assertEqual(<<"東京…"/utf8>>,?V:clip(<<"東京時間"/utf8>>,3)),
    ?assertEqual(<<"1.5 MiB/s">>,?V:bin(?V:rate(1572864))),
    ?assertEqual(<<"—"/utf8>>,?V:bin(?V:rate(undefined))),
    ?assertEqual([16#b7,16#2581,16#2588],?V:spark([#{cpu=>100},#{cpu=>0},#{cpu=>undefined}])),
    Markup = erm_panel_flyout:zone_text([#{zone=><<"<x&y>">>,day=>false,
        time=><<"04:30">>,weekday=><<"Thu">>,offset=><<"UTC+10:30">>}],zone,490),
    ?assertMatch({_,_},binary:match(Markup,<<"&lt;x&amp;y&gt;">>)).
