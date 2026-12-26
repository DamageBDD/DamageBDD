-module(erm_panel_view_tests).
-include_lib("eunit/include/eunit.hrl").
-define(V,erm_panel_view).

themed_tags_test() ->
    %% Theme changes must not affect positional selectors or dock geometry.
    Template = ?V:stylesheet(16),
    ?assertMatch({_,_},binary:match(Template,<<".ep button.ep_title.ep_active { background: {{tint}}">>)),
    ?assertMatch({_,_},binary:match(Template,<<".ep button.ep_count { color: {{info}}">>)),
    Themes = erm_theme:names(),
    Css = [erm_theme:render(Template,(erm_theme:defaults())#{theme := T}) || T <- Themes],
    ?assertEqual(length(Themes),length(lists:usort(Css))),
    [begin
        ?assertEqual(nomatch,binary:match(Style,<<"{{">>)),
        ?assertMatch({_,_},binary:match(Style,<<".ep_selected16 > button:nth-child(16)">>)),
        ?assertMatch({_,_},binary:match(Style,<<"font: bold 12px 'DejaVu Sans'">>))
    end || Style <- Css].

config_test() ->
    Get = fun(M) -> erm_panel:config(fun(K,D) -> maps:get(K,M,D) end) end,
    ?assertMatch(#{edge:=top,height:=38,phone:=false,primary:=0,zones:=[_,_,_,_]}, Get(#{})),
    ?assertMatch(#{phone:=true,height:=96},Get(#{"ERM_LAYOUT_PROFILE"=>"pinephone"})),
    ?assertMatch(#{phone:=true,height:=112},Get(#{"PLATFORM"=>"pinephone","ERM_PANEL_HEIGHT"=>"112"})),
    ?assertMatch(#{phone:=false,height:=38},Get(#{"ERM_PANEL_HEIGHT"=>"112"})),
    ?assertMatch(#{edge:=bottom,height:=80,primary:=3,zones:=[]},
                 Get(#{"ERM_PANEL_EDGE"=>"bottom","ERM_PANEL_HEIGHT"=>"80",
                       "ERM_PANEL_PRIMARY"=>"3","ERM_PANEL_ZONES"=>""})),
    ?assertMatch(#{edge:=top,height:=96,phone:=true,primary:=0,zones:=[<<"America/New_York">>]},
                 Get(#{"PLATFORM"=>"pinephone","ERM_PANEL_HEIGHT"=>"400",
                       "ERM_PANEL_EDGE"=>"left","ERM_PANEL_PRIMARY"=>"-1",
                       "ERM_PANEL_ZONES"=>" America/New_York,America/New_York"})).

pinephone_layout_test() ->
    [begin
        Layout = ?V:layout(W,true),
        #{meter_width:=Meter,tag_budget:=Budget,clock_width:=Clock,device_width:=Device,
          net_width:=Net,ram_width:=Ram,wifi_width:=Wifi} = Layout,
        ?assert(Meter>=84),
        ?assert(Wifi>=44),
        ?assert(Budget>=0),
        Bar = Layout#{rect=>{0,0,W,96},icons=>[]},
        Start = W-Clock-Wifi-maps:get(keyboard_width,Layout)-Device-Net-Ram-Meter,
        ?assertEqual(windows,?V:hit(Bar,Start-1,20)),
        ?assertEqual(activity,?V:hit(Bar,Start,20)),
        ?assertEqual(activity,?V:hit(Bar,Start+Meter-1,20)),
        ?assertEqual(clock,?V:hit(Bar,W-1,20))
    end || W <- [360,640,720,1280,1440]],
    ?assertEqual([["/opt/erm-user/erm-phone","open","home"],
                  ["/opt/erm-user/erm-phone","open","dashboard"],
                  ["/opt/erm-user/erm-phone","open","chat"],
                  ["/opt/erm-user/bin/erm-desktop","menu","apps"]],
                 [Cmd || {_,{spawn,Cmd},true} <- erm_panel_flyout:phone_apps("/opt/erm-user")]).

phone_tray_targets_test() ->
    %% Keep the tray and window buttons aligned when native XEmbed and
    %% StatusNotifier icons share the reduced portrait width.
    [begin
        #{slot_width:=Slot,capacity:=Cap,clock_width:=Clock,meter_width:=Meter,
          count_width:=Count,brand_width:=Menu,wifi_width:=Wifi} = L = ?V:layout(W,true),
        ?assert(Menu>=48 andalso Count>=48),
        ?assert(Slot>=40 andalso Cap>=2),
        Left = W-Clock-2*Slot,
        ?assert(Left>=Menu+Count+Meter+Wifi),
        B = L#{rect=>{0,0,W,96},icons=>[#{id=>mail}],icon_x=>Left,primary=>true,tray_total=>2},
        ?assertEqual(wifi,?V:hit(B,Left-Wifi,20)),
        ?assertEqual(wifi,?V:hit(B,Left-1,20)),
        ?assertEqual({icon,mail},?V:hit(B,Left,20)),
        ?assertEqual({icon,mail},?V:hit(B,Left+Slot-1,20)),
        ?assertEqual(bar,?V:hit(B,Left+Slot,20)),
        ?assertEqual(clock,?V:hit(B,Left+2*Slot,20)),
        ?assertEqual(windows,?V:hit(B,?V:count_anchor(B),20)),
        More = B#{tray_total=>3,icon_x=>Left+Slot},
        ?assertEqual(bar,?V:hit(More,Left,20)),
        ?assertEqual(wifi,?V:hit(More,Left-1,20)),
        ?assertEqual(?V:count_anchor(B),?V:count_anchor(More))
    end || W <- [360,480,640,720]].

wifi_layout_test() ->
    %% Full trays include space for a page arrow even at capacity one.
    [begin
        L = ?V:layout(W,Phone),
        Tray = max(2,maps:get(capacity,L))*maps:get(slot_width,L,26),
        Fixed = lists:sum([maps:get(K,L) || K <- [clock_width,wifi_width,keyboard_width,brand_width,
            count_width,device_width,meter_width,net_width,ram_width]]),
        ?assert(Fixed+Tray+148*maps:get(pins,L)+maps:get(tag_budget,L)=<W),
        Bar = L#{rect=>{104,40,W,38},icons=>[],primary=>false},
        Right = 104+W-maps:get(clock_width,L),
        ?assertEqual(wifi,?V:hit(Bar,Right-maps:get(wifi_width,L),41)),
        ?assertEqual(wifi,?V:hit(Bar,Right-1,41)),
        ?assertEqual(clock,?V:hit(Bar,Right,41))
    end || W <- [320,360,400,435,440,480,500,640,660,720,760,800,850,960,1110,1200,1440,1920],
           Phone <- [true,false]].

keyboard_controls_test() ->
    [begin
        [Key,Auto] = [maps:from_list(B) || B <- ?V:keyboard_buttons(W,H)],
        ?assertMatch(#{data:={keyboard,toggle},icon_name:= <<"input-keyboard-symbolic">>},Key),
        ?assertMatch(#{data:={keyboard,automatic},label:= <<"Auto">>},Auto),
        ?assertEqual(W,maps:get(width,Key)+maps:get(width,Auto)),
        ?assert(maps:get(icon_size,Key)<min(H,maps:get(width,Key)))
    end || {W,H} <- [{56,34},{64,38},{84,48},{88,48},{112,96}]],
    [begin
        Opts = maps:from_list(?V:keyboard_options(Value)),
        #{tooltip:=Hint,accessible_label:=Hint,classes:=Classes} = Opts,
        ?assertMatch({_,_},binary:match(Hint,Text)),
        ?assert(lists:member(Style,string:lexemes(Classes," "))),
        ?assertNot(maps:is_key(data,Opts))
    end || {Value,Text,Style} <- [{idle,<<"next ERM input">>,"ep_keys"},
        {hidden,<<"Show keyboard">>,"ep_keys"},{visible,<<"Hide keyboard">>,"ep_on"},
        {armed,<<"Cancel">>,"ep_armed"},{true,<<"disable">>,"ep_on"},
        {false,<<"enable">>,"ep_auto"}]].

keyboard_width_test() ->
    %% Include boundaries between the usual profile breakpoints. At any
    %% tray occupancy there must be room for the controls and workspace.
    [begin
        L = ?V:layout(W,Phone),
        #{keyboard_width:=Keys,meter_width:=Meter,tag_budget:=Tags} = L,
        Tray = max(2,maps:get(capacity,L))*maps:get(slot_width,L,26),
        Other = lists:sum([maps:get(K,L) || K <- [clock_width,wifi_width,brand_width,
            count_width,device_width,net_width,ram_width]]),
        MinTag = case Phone of true -> 0; false -> 36 end,
        ?assert(Keys+Meter+Other+Tray+148*maps:get(pins,L)+max(Tags,MinTag)=<W),
        case Keys of
            0 -> ?assert(Phone andalso Meter>=84);
            _ -> ?assert(Keys>=56)
        end
    end || W <- lists:seq(320,2100), Phone <- [true,false]].

keyboard_preserves_flyout_test() ->
    [begin
        L = ?V:layout(W,Phone),
        #{keyboard_width:=Keys,clock_width:=Clock,wifi_width:=Wifi} = L,
        Bar = L#{index=>0,xid=>11,rect=>{200,600,W,H},icons=>[],primary=>false},
        Right = W+200-Clock-Wifi,
        Left = case Keys of 0 -> ?V:count_anchor(Bar)+maps:get(count_width,L) div 2;
                            _ -> Right-Keys end,
        KeyWidth = case Keys of 0 -> maps:get(meter_width,L); _ -> Keys end,
        case Keys of
            0 -> ?assertEqual(activity,?V:hit(Bar,Left,601));
            _ -> ?assertEqual(keyboard,?V:hit(Bar,Left,601))
        end,
        Popup = #{kind=>Kind,xid=>12,pinned=>true,index=>0},
        S = #{bars=>[Bar],mask=>0,xi=>Xi,popup=>Popup,hover=>none},
        [begin
            ?assertEqual(keyboard,?V:hit(Bar,X,600+H-2)),
            Press = erm_panel:pointer(X,600+H-2,256,11,S),
            ?assertEqual(S#{mask=>256},Press),
            ?assertEqual(S,erm_panel:pointer(X,600+H-2,0,11,Press))
        end || X <- [Left,Left+KeyWidth-1]]
    end || {W,H,Phone} <- [{320,96,true},{360,96,true},{720,96,true},
                              {1440,96,true},{320,38,false},{1366,48,false}],
           Kind <- [clock,wifi], Xi <- [true,false]].

keyboard_repaint_test() ->
    Ref = {gtkgs_ref,self(),11}, Auto = {gtkgs_ref,self(),12},
    Bar = #{keyboard_button=>Ref,automatic_button=>Auto},
    State = #{auto=>true,status=>hidden},
    Owner = self(),
    Worker = spawn_link(fun() ->
        A = ?V:keyboard(Bar,State),
        A = ?V:keyboard(A,State),
        B = ?V:keyboard(A,State#{status=>visible}),
        C = ?V:keyboard(B,State#{status=>visible,auto=>false}),
        Owner ! {painted,C}
    end),
    [receive
        {'$gen_call',From,{config,Worker,Widget,Options}} ->
            gen_server:reply(From,ok),
            ?assertEqual(?V:keyboard_options(Value),Options)
    after 1000 -> error(missing_keyboard_update)
    end || {Widget,Value} <- [{Ref,hidden},{Auto,true},{Ref,visible},{Auto,false}]],
    receive
        {painted,Final} -> ?assertMatch(#{keyboard_auto:=false,keyboard_status:=visible},Final)
    after 1000 -> error(no_keyboard_result)
    end.

wifi_button_test() ->
    Initial = maps:from_list(?V:wifi_button(7,56,96)),
    ?assertMatch(#{data:={open,7,wifi},width:=56,icon_size:=36},Initial),
    Options = fun(View) -> maps:from_list(?V:wifi_options({44,38},View)) end,
    [begin
        #{icon_name:=Icon,tooltip:=Hint,accessible_label:=Hint} = Options(#{state=>State}),
        ?assertEqual(<<"network-wireless-",Suffix/binary,"-symbolic">>,Icon),
        ?assertMatch({_,_},binary:match(Hint,<<"Choose a network">>))
    end || {State,Suffix} <- [{loading,<<"acquiring">>},{connecting,<<"acquiring">>},
        {disconnected,<<"offline">>},{unavailable,<<"disabled">>},{off,<<"disabled">>},
        {no_adapter,<<"hardware-disabled">>},{connected,<<"connected">>}]],
    Connected = #{state=>connected,ssid=><<"Guest\n",16#202E/utf8,"Cafe">>,strength=>83},
    #{tooltip:=Tip,icon_name:=Good} = Options(Connected),
    ?assertMatch({_,_},binary:match(Tip,<<"Guest  Cafe">>)),
    ?assertMatch({_,_},binary:match(Tip,<<"83%">>)),
    ?assertEqual(<<"network-wireless-signal-excellent-symbolic">>,Good),
    ?assertMatch(#{icon_name:= <<"network-wireless-signal-weak-symbolic">>},
                 Options(Connected#{ssid=><<255>>,strength=>15})),
    ?assertMatch(#{icon_name:= <<"network-wireless-hardware-disabled-symbolic">>},
                 Options(#{state=>off,hardware_enabled=>false})).

wifi_repaint_test() ->
    %% Capture the real GTKGS config call. Repeating an identical update must
    %% not issue a second call or replace the button's click target.
    Ref = {gtkgs_ref,self(),41},
    Bar = #{wifi_button=>Ref,wifi_width=>44,rect=>{0,0,1024,38}},
    View = #{state=>connected,ssid=><<"Cafe">>,strength=>63},
    Owner = self(),
    Worker = spawn_link(fun() -> Owner ! {painted,?V:wifi(Bar,View)} end),
    receive
        {'$gen_call',From,{config,Worker,Ref,Options}} ->
            gen_server:reply(From,ok),
            ?assertEqual(?V:wifi_options({44,38},View),Options),
            ?assertNot(proplists:is_defined(data,Options))
    after 1000 -> error(no_wifi_update)
    end,
    receive
        {painted,Updated} -> ?assertEqual(Updated,?V:wifi(Updated,View))
    after 1000 -> error(no_wifi_result)
    end.

phone_windows_test() ->
    R = #{id=><<"0x1">>,title=><<"ECAI Chat">>,app=><<"erm_chat">>,
          tag=><<"1">>,focused=>true},
    Opts = maps:from_list(erm_panel_flyout:phone_window(R)),
    ?assertMatch(#{icon_position:=start,icon_size:=44,classes:="ep_win ep_current",
        label:= <<"ECAI Chat\nWorkspace 1">>,icon_name:= <<"chat-message-new-symbolic">>},Opts),
    Dirty = maps:from_list(erm_panel_flyout:phone_window(R#{title=><<"A\nB">>,
        app=><<"../icon.png">>,focused=>false})),
    ?assertMatch(#{icon_name:= <<"application-x-executable-symbolic">>,classes:="ep_win"},Dirty),
    ?assertEqual(2,length(binary:split(maps:get(label,Dirty),<<"\n">>,[global]))),
    [begin
        Monitor = #{rect=>{0,0,W,H},tags=>[{$#,<<"1">>}],windows=>lists:duplicate(50,R)},
        B = (?V:layout(W,true))#{rect=>{0,0,W,96},index=>0,monitor=>Monitor},
        {"Windows",{left,Width,Height},{_,_,#{per:=N,columns:=1,phone:=true}}} =
            erm_panel_flyout:spec(windows,B),
        ?assert(Width=<W-8 andalso Height=<H-106 andalso N>0),
        ?assert(Height>=220+N*96),
        {"ECAI",_,[{"ECAI Launcher",_,true}|Entries]} = erm_panel_flyout:spec(menu,B),
        ?assertEqual(maps:get(tag_budget,B)<72,lists:keymember("Workspaces",1,Entries))
    end || {W,H} <- [{360,720},{720,1440},{1440,720}]].

robotics_menu_test() ->
    %% A packaged CLI enables the menu action. Never execute it during a test.
    Dir = filename:join(os:getenv("TMPDIR","/tmp"),
        "erm-panel-menu-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Previous = os:getenv("PATH"),
    ok = file:make_dir(Dir),
    try
        Stub = filename:join(Dir,"erm"),
        ok = file:make_symlink("/bin/true",Stub),
        true = os:putenv("PATH",Dir),
        {"ECAI",_,Items} = erm_panel_flyout:spec(menu,(?V:layout(1280))#{index=>0}),
        ?assertEqual([{spawn,[Stub,"robotics"]}],
                     [A || {"ECAI Robotics Lab",A,true} <- Items])
    after
        case Previous of false -> os:unsetenv("PATH"); _ -> os:putenv("PATH",Previous) end,
        file:del_dir_r(Dir)
    end.

geometry_test() ->
    B = #{rect=>{900,20,720,38},monitor=>#{rect=>{900,20,720,900}}},
    ?assertEqual({1126,58,490,566},erm_panel_flyout:geometry(B,{right,490,566},top)),
    Short = B#{rect=>{900,462,320,38},monitor=>#{rect=>{900,20,320,480}}},
    ?assertEqual({904,30,312,432},erm_panel_flyout:geometry(Short,{right,490,566},bottom)),
    ?assertMatch(#{clock_width:=56,pins:=0},?V:layout(320)),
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
    ?assertMatch({_,_},binary:match(Markup,<<"&lt;x&amp;y&gt;">>)),
    ?assertEqual(nomatch,binary:match(Markup,<<"foreground=">>)).

hover_regions_test() ->
    %% One status notifier, two native slots and the tray page arrow.
    Wide = (?V:layout(1920))#{rect=>{400,850,1920,38},away_width=>296,strip_width=>424,
        primary=>true,tray_total=>11,icons=>[#{id=>mail}],icon_x=>2068},
    Hit = fun(X) -> ?V:hit(Wide,X,858) end,
    ?assertEqual(menu,Hit(400)),
    ?assertEqual(bar,Hit(476)),
    ?assertEqual(bar,Hit(531)),
    ?assertEqual(windows,Hit(532)),
    ?assertEqual(windows,Hit(955)),
    ?assertEqual(windows,Hit(956)),
    ?assertEqual(988,?V:count_anchor(Wide)),
    ?assertEqual(windows,Hit(1019)),
    ?assertEqual(activity,Hit(1020)),
    ?assertEqual(activity,Hit(1513)),
    ?assertEqual(clock,Hit(1514)),
    ?assertEqual(clock,Hit(1809)),
    ?assertEqual(kdeconnect,Hit(1810)),
    ?assertEqual(kdeconnect,Hit(1909)),
    ?assertEqual(keyboard,Hit(1910)),
    ?assertEqual(keyboard,Hit(1997)),
    ?assertEqual(wifi,Hit(1998)),
    ?assertEqual(wifi,Hit(2041)),
    ?assertEqual(bar,Hit(2042)),
    ?assertEqual({icon,mail},Hit(2068)),
    ?assertEqual(bar,Hit(2094)),
    ?assertEqual(clock,Hit(2146)),
    Small = (?V:layout(360))#{rect=>{0,0,360,40},icons=>[]},
    ?assertEqual(menu,?V:hit(Small,35,12)),
    ?assertEqual(bar,?V:hit(Small,37,12)),
    ?assertEqual(bar,?V:hit(Small,139,12)),
    ?assertEqual(windows,?V:hit(Small,140,12)),
    ?assertEqual(windows,?V:hit(Small,187,12)),
    ?assertEqual(keyboard,?V:hit(Small,188,12)),
    ?assertEqual(keyboard,?V:hit(Small,251,12)),
    ?assertEqual(wifi,?V:hit(Small,252,12)),
    ?assertEqual(wifi,?V:hit(Small,287,12)),
    ?assertEqual(clock,?V:hit(Small,288,12)).

recent_titles_test() ->
    Long = binary:copy(<<"東京 Café "/utf8>>,30),
    Windows = [#{id=>I,title=>Long,focused=>I=:=1} || I <- lists:seq(1,15)],
    Strip = fun(W) -> erm_window_layout:strip(W,Windows) end,
    ?assertEqual([],Strip(79)),
    ?assertMatch([{1,true,Long,_,80}],Strip(80)),
    ?assertEqual(1,length(Strip(363))),
    ?assertMatch([{1,true,Long,_,208},{2,false,Long,_,152}],Strip(364)),
    ?assertEqual(3,length(Strip(520))),
    Short = [Row#{title=><<"Docs">>} || Row <- Windows],
    ?assertEqual(6,length(erm_window_layout:strip(520,Short))),
    [begin
        Visible = Strip(W),
        ?assertEqual(lists:seq(1,length(Visible)),[I || {I,_,_,_,_} <- Visible]),
        ?assert(lists:sum([N+4 || {_,_,_,_,N} <- Visible]) - 4 =< W),
        [?assertEqual(<<"…"/utf8>>,string:slice(T,string:length(T)-1))
            || {_,_,_,T,_} <- Visible]
    end || W <- [96,220,365,517,1440,2560]].

comfortable_list_test() ->
    Row = #{title=><<"Report">>,app=><<"Editor">>,tag=><<"2">>},
    Plan = fun(W,H,N) -> erm_window_layout:plan(panel,{W,H},lists:duplicate(N,Row)) end,
    ?assertMatch(#{width:=1080,roomy:=true},Plan(1912,1032,6)),
    ?assertMatch(#{width:=760,roomy:=true},Plan(1016,720,6)),
    ?assertMatch(#{width:=352},Plan(352,720,6)),
    Dense = Plan(1912,1032,50),
    ?assertEqual(50,maps:get(per,Dense)),
    ?assertNot(maps:get(roomy,Dense,false)).

hover_transition_test() ->
    Step = fun erm_panel:hover_action/4,
    Key = {0,windows},
    Popup = #{index=>0,kind=>windows,pinned=>false},
    Wait = Step(Key,none,none,0),
    ?assertEqual(Wait,Step(Key,none,Wait,80)),
    ?assertEqual(preview,Step(Key,none,Wait,165)),
    ?assertEqual(none,Step(none,none,Wait,99)),
    ?assertEqual({over,Key},Step(Key,Popup,none,175)),
    [?assertEqual(preview,Step(Other,Popup,Step(Other,Popup,none,20),200))
      || Other <- [{0,kdeconnect},{0,activity},{0,clock},{0,menu},{1,windows}]],
    ?assertEqual(none,Step({0,activity},Popup#{pinned=>true},Wait,250)),
    Leave = Step(none,Popup,none,10),
    ?assertEqual(Leave,Step(none,Popup,Leave,80)),
    ?assertEqual(dismiss,Step(none,Popup,Leave,225)),
    ?assertEqual({blocked,Key},Step(Key,none,{blocked,Key},400)),
    ?assertMatch({wait,{0,menu},_},Step({0,menu},none,{blocked,Key},401)).

window_pages_test() ->
    Page = fun erm_panel_flyout:window_page/3,
    ?assertEqual({1,1,[]},Page([],6,1)),
    Rows = lists:seq(1,24),
    ?assertEqual({1,3,lists:seq(1,10)},Page(Rows,10,0)),
    ?assertEqual({3,3,[21,22,23,24]},Page(Rows,10,3)),
    ?assertEqual({1,1,[1,2]},Page([1,2],10,3)).

window_groups_test() ->
    Here = <<"dev  [2]">>,
    ?assertEqual(Here,?V:current_tag([{$%,<<"web">>},{$+,Here}])),
    ?assertEqual(Here,?V:current_tag([{$#,Here},{$-,<<"web">>}])),
    A = #{title=><<"Report">>,app=><<"Editor">>,tag=><<"web">>},
    B = A#{tag=>Here},
    ?assertEqual([A,B],erm_window_layout:group(undefined,[A,B])),
    ?assertEqual([A],erm_window_layout:group(Here,[A])),
    ?assertEqual([B],erm_window_layout:group(Here,[B])),
    Mixed = erm_window_layout:group(Here,[A,B]),
    ?assertEqual([B#{on_tag=>true},A],Mixed),
    #{height:=H} = erm_window_layout:plan(panel,{840,720},[A,B]),
    #{height:=WithLine} = erm_window_layout:plan(panel,{840,720},Mixed),
    ?assertEqual(H+11,WithLine).

window_layout_test() ->
    Title = binary:copy(<<"Quarterly reports ">>,5),
    Row = #{title=>Title,app=><<"Editor">>,tag=><<"dev">>},
    Plan = erm_window_layout:plan(panel,{1912,1032},lists:duplicate(22,Row)),
    #{columns:=1,per:=22,width:=W,height:=H} = Plan,
    ?assert(W > 640 andalso W =< 1912 andalso H =< 1032),
    ?assertEqual({Title,<<"Editor  [dev]">>},erm_window_layout:fields(Row,Plan)),
    Short = Row#{title=><<"Report">>},
    #{columns:=2,per:=50,rows:=25} =
        erm_window_layout:plan(panel,{1912,1032},lists:duplicate(50,Short)),
    Mixed = [Row#{title=>binary:copy(Title,2)}|lists:duplicate(29,Short)],
    #{columns:=2,per:=30,lines:=Lines} = erm_window_layout:plan(panel,{1912,1032},Mixed),
    ?assert(Lines>1),
    #{columns:=1,per:=15} =
        erm_window_layout:plan(panel,{792,672},lists:duplicate(30,Short)),
    ?assertMatch(#{rows:=1,columns:=1},erm_window_layout:plan(panel,{792,672},[])).

window_wrapping_test() ->
    Title = binary:copy(<<"Δοκιμή Café 東京 "/utf8,$e,16#301/utf8," ">>,4),
    Row = #{title=>Title,app=><<"Browser">>,tag=><<"web">>},
    Plan = erm_window_layout:plan(panel,{360,702},[Row]),
    {Wrapped,_} = erm_window_layout:fields(Row,Plan),
    ?assertMatch({_,_},binary:match(Wrapped,<<"\n">>)),
    ?assertEqual(Title,binary:replace(Wrapped,<<"\n">>,<<>>,[global])),
    Small = erm_window_layout:plan(panel,{360,246},lists:duplicate(9,Row)),
    {Clipped,_} = erm_window_layout:fields(Row,Small),
    ?assertEqual(<<"…"/utf8>>,string:slice(Clipped,string:length(Clipped)-1)).

hover_placement_test() ->
    B = #{rect=>{100,50,1440,38},monitor=>#{rect=>{100,50,1440,900}}},
    ?assertEqual({104,88,528,200},erm_panel_flyout:geometry(B#{anchor=>200},{left,528,200},top)),
    ?assertEqual({1046,88,490,566},erm_panel_flyout:geometry(B#{anchor=>1500},{right,490,566},top)),
    ?assertEqual({604,88,472,466},erm_panel_flyout:geometry(B#{anchor=>840},{activity,472,466},top)).
