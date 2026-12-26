-module(erm_panel_x11_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_panel_x11_wire, [send/4,ask/4,intern/2]).

-define(X,erm_panel_x11).

display_test() ->
    ?assertEqual({unix,0,0},erm_panel_x11_wire:display(":0")),
    ?assertEqual({unix,5,2},erm_panel_x11_wire:display("unix:5.2")),
    ?assertEqual({loopback,22,0},erm_panel_x11_wire:display("127.0.0.1:22")),
    ?assertError(invalid_local_display,erm_panel_x11_wire:display("remote-host:0")).

native_setup_test() ->
    %% Check the actual bytes independently of the protocol decoder.
    Header = case erlang:system_info(endian) of
        little -> <<$l,0,11,0,0,0,18,0,16,0,0,0>>;
        big -> <<$B,0,0,11,0,0,0,18,0,16,0,0>>
    end,
    Name = <<"MIT-MAGIC-COOKIE-1">>,
    Data = list_to_binary(lists:seq(0,15)),
    ?assertEqual(<<Header/binary,Name/binary,0,0,Data/binary>>,
                 iolist_to_binary(erm_panel_x11_wire:setup_request(Name,Data))).

cookie_test() ->
    Name = <<"MIT-MAGIC-COOKIE-1">>,
    Entry = fun(Host,No,Value) ->
        <<256:16,4:16,Host/binary,1:16,No,(byte_size(Name)):16,Name/binary,16:16,Value:128>>
    end,
    Auth = iolist_to_binary([Entry(<<"peer">>,$0,1),Entry(<<"here">>,$1,2),Entry(<<"here">>,$0,3)]),
    ?assertEqual({Name,<<3:128>>},erm_panel_x11_wire:cookie(Auth,<<"here">>,<<"0">>)),
    ?assertEqual({<<>>,<<>>},erm_panel_x11_wire:cookie(Auth,<<"here">>,<<"3">>)),
    ?assertError(invalid_xauthority,erm_panel_x11_wire:cookie(<<0>>,<<>>,<<"0">>)).

strut_test() ->
    ?assertEqual([0,0,48,0,0,0,0,0,1280,2559,0,0],
                 ?X:strut({1280,10,1280,38},top,1080)),
    ?assertEqual([0,0,0,318,0,0,0,0,0,0,0,1279],
                 ?X:strut({0,762,1280,38},bottom,1080)).

keyboard_pointer_test() ->
    %% Real QueryPointer and GetProperty reply layouts, including negative
    %% root coordinates on a monitor to the left of the main display.
    Sample = fun(Child,Mask,Previous,Lookup) ->
        Packet = <<1,1,0:48,42:32/native,Child:32/native,(-76):16/signed-native,
                   580:16/native,0:32,Mask:16/native,0:48>>,
        ?X:pointer_sample(Packet,Previous,Lookup)
    end,
    Prop = fun(Type,More,Owner) ->
        fun(8) -> <<1,32,0:16,1:32/native,Type:32/native,More:32/native,1:32/native,
                    0:96,Owner:32/native>> end
    end,
    ?assertEqual({-76,580,256,{keyboard,7}},Sample(8,256,0,Prop(33,0,7))),
    [?assertEqual({-76,580,256,8},Sample(8,256,0,Lookup)) ||
        Lookup <- [Prop(6,0,7),Prop(33,4,7),Prop(33,0,0),Prop(33,0,8),
                   fun(8) -> {error,bad_window} end]],
    NoQuery = fun(_) -> error(unexpected_lookup) end,
    ?assertEqual({-76,580,0,8},Sample(8,0,0,NoQuery)),
    ?assertEqual({-76,580,256,8},Sample(8,256,256,NoQuery)),
    ?assertEqual({-76,580,256,8},Sample(8,256,none,NoQuery)),
    ?assertEqual({-76,580,256,0},Sample(0,256,0,NoQuery)).

keyboard_popup_test() ->
    Popup = #{kind=>clock,xid=>7,rect=>{20,550,490,566},pinned=>true},
    S = #{bars=>[],xi=>true,mask=>0,hover=>none,popup=>Popup},
    %% The XID follows a moved popup even outside its original rectangle.
    ?assertEqual(S#{mask=>256},erm_panel:pointer(40,45,256,7,S)),
    ?assertEqual(S#{mask=>256},erm_panel:pointer(40,1200,256,{keyboard,7},S)),
    %% A keyboard over the tray must not activate a tray icon on fallback
    %% displays without XI2.
    Bar = #{index=>0,xid=>9,rect=>{0,1170,900,38},clock_width=>174,icons=>[#{id=>mail}],icon_x=>580},
    Bottom = S#{bars=>[Bar],xi=>false},
    ?assertEqual(Bottom#{mask=>1024},erm_panel:pointer(589,1180,1024,{keyboard,7},Bottom)),
    Idle = Bottom#{popup=>none},
    ?assertEqual(Idle,erm_panel:pointer(880,1180,0,8,Idle)),
    ?assertMatch(#{hover:={wait,{0,clock},_}},erm_panel:pointer(880,1180,0,9,Idle)).

keyboard_status_test() ->
    Value = fun(Type,More,N) ->
        <<1,32,0:16,1:32/native,Type:32/native,More:32/native,1:32/native,0:96,N:32/native>>
    end,
    ?assertEqual(none,?X:keyboard_value(<<1,0:248>>)),
    ?assertEqual(1,?X:keyboard_value(Value(6,0,1))),
    ?assertEqual(2,?X:keyboard_value(Value(6,0,2))),
    ?assertEqual({error,no_window},?X:keyboard_value({error,3})),
    [?assertEqual({error,bad_keyboard_status},?X:keyboard_value(Bad)) ||
        Bad <- [Value(33,0,1),Value(6,4,2),Value(6,0,0),Value(6,0,3),<<>>]].

%% These fixtures claim X selections. Opt in only with a private X server.
desktop_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"),os:getenv("DISPLAY")} of
        {"1",D} when is_list(D), D =/= [] ->
            [{Name,{timeout,10,fun() -> fixture(F) end}} ||
             {Name,F} <- [{"dock hints, single instance and focus",fun windows/2},
                          {"keyboard policy and focused GTKGS requests",fun keyboard/2},
                          {"XEmbed visibility, paging and teardown",fun xembed/2},
                          {"respect another tray manager",fun other_manager/2},
                          {"release clients after selection loss",fun replacement/2},
                          {"reload during shutdown",fun reload/2},
                          {"correct external dock geometry",fun reposition/2}]];
        _ -> []
    end.

fixture(F) ->
    C = erm_panel_x11_wire:open(),
    Screen = integer_to_binary(maps:get(screen,C)),
    Selection = intern(C,<<"_NET_SYSTEM_TRAY_S",Screen/binary>>),
    try F(C,Selection)
    after
        case whereis(?X) of
            undefined -> ok;
            Pid -> gen_server:stop(Pid)
        end,
        erm_panel_x11_wire:close(C)
    end.

window(#{root:=Root,base:=Base}=C,N) ->
    Id = Base bor N,
    send(C,1,0,<<Id:32/native,Root:32/native,0:32,50:16/native,20:16/native,0:16,1:16/native,0:32,0:32>>),
    Id.

owner(C,Sel) ->
    <<_:64,Id:32/native,_/binary>> = ask(C,23,0,<<Sel:32/native>>),
    Id.

parent(C,Id) ->
    <<_:96,Parent:32/native,_/binary>> = ask(C,15,0,<<Id:32/native>>),
    Parent.

geometry(C,Id) ->
    <<_:96,X:16/signed-native,Y:16/signed-native,W:16/native,H:16/native,_/binary>> = ask(C,14,0,<<Id:32/native>>),
    {X,Y,W,H}.

property(C,Id,Name) ->
    Key = intern(C,Name),
    <<1,32,_:240,Data/binary>> = ask(C,20,0,<<Id:32/native,Key:32/native,0:32,0:32,128:32/native>>),
    [N || <<N:32/native>> <= Data].

focus(C) ->
    <<_:64,Id:32/native,_/binary>> = ask(C,43,0,<<>>),
    Id.

keyboard(#{root:=Root}=C,_) ->
    {ok,_} = ?X:start_link(),
    Policy = <<"_ERM_KEYBOARD_POLICY">>,
    Next = <<"_ERM_KEYBOARD_NEXT">>,
    Request = <<"_ERM_KEYBOARD_REQUEST">>,
    Status = intern(C,<<"_ERM_KEYBOARD_STATUS">>),
    Missing = fun(Id,Name) ->
        Key = intern(C,Name),
        ?assertMatch(<<1,0,_:240>>,ask(C,get_property,0,<<Id:32/native,Key:32/native,0:64,3:32/native>>))
    end,
    App = window(C,1),
    Proxy = window(C,2),
    send(C,reparent_window,0,<<Proxy:32/native,App:32/native,0:32>>),
    send(C,map_window,0,<<App:32/native>>),
    send(C,map_window,0,<<Proxy:32/native>>),
    Select = fun(Id) ->
        send(C,set_input_focus,1,<<Id:32/native,0:32>>),
        ?assertEqual(Id,focus(C))
    end,
    Publish = fun(N) ->
        send(C,change_property,0,<<App:32/native,Status:32/native,6:32/native,
                                    32,0:24,1:32/native,N:32/native>>),
        focus(C)
    end,
    Select(1),
    ?assertEqual(idle,?X:keyboard({auto,false,bottom,96})),
    ?assertEqual({error,bad_request},?X:keyboard({auto,true,top,129})),
    ?assertEqual([0,0,96],property(C,Root,Policy)),
    ?assertEqual(armed,?X:keyboard(toggle)),
    ?assertEqual([1],property(C,Root,Next)),
    ?assertEqual(armed,?X:keyboard(poll)),
    ?assertEqual(idle,?X:keyboard(toggle)),
    Missing(Root,Next),
    Select(App),
    ?assertEqual(armed,?X:keyboard(toggle)),
    Missing(App,Request),
    ?assertEqual(idle,?X:keyboard({auto,true,top,38})),
    ?assertEqual([1,38,0],property(C,Root,Policy)),
    Missing(Root,Next),
    ?assertEqual(armed,?X:keyboard(toggle)),
    Publish(1),
    ?assertEqual(hidden,?X:keyboard(poll)),
    ?assertEqual(visible,?X:keyboard(toggle)),
    ?assertEqual([1],property(C,App,Request)),
    Missing(Root,Next),
    %% Press again before the renderer consumes the command.
    ?assertEqual(hidden,?X:keyboard(poll)),
    ?assertEqual(hidden,?X:keyboard(toggle)),
    ?assertEqual([2],property(C,App,Request)),
    ?assertEqual(visible,?X:keyboard(toggle)),
    Publish(2),
    Select(Proxy),
    ?assertEqual(visible,?X:keyboard(poll)),
    ?assertEqual(hidden,?X:keyboard(toggle)),
    ?assertEqual([2],property(C,App,Request)),
    Missing(Proxy,Request),
    ?assertEqual(Proxy,focus(C)),
    Publish(99),
    ?assertEqual({error,bad_keyboard_status},?X:keyboard(toggle)),
    Missing(Root,Next),
    Select(0),
    ?assertEqual(armed,?X:keyboard(toggle)),
    gen_server:stop(?X),
    Missing(Root,Next),
    Missing(Root,Policy),
    Select(1).

windows(C,_) ->
    Bar = window(C,1),
    Pop = window(C,2),
    App = window(C,3),
    send(C,18,0,<<Bar:32/native,67:32/native,31:32/native,8,0:24,12:32/native,"erm",0,"display",0>>),
    focus(C),
    {ok,_} = ?X:start_link(),
    ?assertEqual({error,already_running},gen_server:start(?X,[],[])),
    ?assertMatch({ok,Bar}, ?X:find_window(<<"erm">>)),
    ?assertEqual({error,not_found}, ?X:find_window(<<"display">>)),
    ?assert(is_boolean(?X:buttons())),
    ?assertMatch({_,_,_},?X:pointer()),
    {W,H} = ?X:screen(),
    Rect = {0,H-32,W,32},
    ok = ?X:dock(Bar,Rect,bottom),
    ?assertEqual(Rect,geometry(C,Bar)),
    ?assertEqual([0,0,0,32,0,0,0,0,0,0,0,W-1],property(C,Bar,<<"_NET_WM_STRUT_PARTIAL">>)),
    ?assertEqual([intern(C,<<"_NET_WM_WINDOW_TYPE_DOCK">>)],property(C,Bar,<<"_NET_WM_WINDOW_TYPE">>)),
    ?assertEqual([16#ffffffff],property(C,Bar,<<"_NET_WM_DESKTOP">>)),
    ?assertEqual({error,not_overlay},?X:focus(Bar)),
    ok = ?X:overlay(Pop,{100,100,44,44}),
    send(C,8,0,<<Pop:32/native>>),
    send(C,8,0,<<App:32/native>>),
    send(C,42,1,<<App:32/native,0:32>>),
    ?assertEqual(App,focus(C)),
    ok = ?X:focus(Pop),
    ok = ?X:focus(Pop),
    ?assertEqual(Pop,focus(C)),
    ok = ?X:unfocus(Pop),
    ?assertEqual(App,focus(C)),
    ok = ?X:focus(Pop),
    send(C,42,1,<<1:32/native,0:32>>),
    ?assertEqual(1,focus(C)),
    ok = ?X:unfocus(Pop),
    ?assertEqual(1,focus(C)).

count(Expected) ->
    receive {panel_xembed,Count} -> ?assertEqual(Expected,Count)
    after 1500 -> error({missing_count,Expected})
    end.

info(C,Icon,Visible) ->
    Prop = intern(C,<<"_XEMBED_INFO">>),
    send(C,18,0,<<Icon:32/native,Prop:32/native,Prop:32/native,32,0:24,2:32/native,0:32,Visible:32/native>>).

request(C,Owner,Icon) ->
    Op = intern(C,<<"_NET_SYSTEM_TRAY_OPCODE">>),
    send(C,25,0,<<Owner:32/native,0:32,33,32,0:16,Owner:32/native,Op:32/native,0:32,0:32,Icon:32/native,0:64>>).

xembed(C,Sel) ->
    {ok,_} = ?X:start_link(),
    ok = ?X:subscribe(),
    count(0),
    Owner = owner(C,Sel),
    ?assertNotEqual(0,Owner),
    ?assertEqual([0],property(C,Owner,<<"_NET_SYSTEM_TRAY_ORIENTATION">>)),
    Bar = window(C,1),
    Icon = window(C,2),
    %% An ordinary window has no _XEMBED_INFO. Ignore bogus requests.
    request(C,Owner,Bar),
    info(C,Icon,1),
    request(C,Owner,Icon),
    count(1),
    ok = ?X:tray(Bar,{12,0,22,32},22),
    Frame = parent(C,Icon),
    ?assertEqual(Bar,parent(C,Frame)),
    ?assertEqual(maps:get(root,C),parent(C,Bar)),
    ?assertEqual({12,5,22,22},geometry(C,Frame)),
    ?assertEqual({0,0,22,22},geometry(C,Icon)),
    request(C,Owner,Icon),
    info(C,Icon,0),
    count(0),
    info(C,Icon,1),
    count(1),
    Other = window(C,3),
    info(C,Other,1),
    request(C,Owner,Other),
    count(2),
    ok = ?X:tray(Bar,{12,0,22,32},22,1),
    ?assertEqual({12,5,22,22},geometry(C,parent(C,Other))),
    %% Page two hides the original frame (map_state = IsUnmapped).
    ?assertMatch(<<_:208,0,_/binary>>,ask(C,3,0,<<Frame:32/native>>)),
    send(C,4,0,<<Other:32/native>>),
    count(1),
    ok = ?X:detach(),
    ?assertEqual(Owner,parent(C,Frame)),
    gen_server:stop(?X),
    ?assertEqual(0,owner(C,Sel)),
    ?assertEqual(maps:get(root,C),parent(C,Icon)).

other_manager(C,Sel) ->
    Other = window(C,1),
    send(C,22,0,<<Other:32/native,Sel:32/native,0:32>>),
    ?assertEqual(Other,owner(C,Sel)),
    {ok,_} = ?X:start_link(),
    ?assertEqual(Other,owner(C,Sel)).

replacement(C,Sel) ->
    {ok,_} = ?X:start_link(),
    ok = ?X:subscribe(),
    count(0),
    Icon = window(C,1),
    info(C,Icon,1),
    request(C,owner(C,Sel),Icon),
    count(1),
    Other = window(C,2),
    send(C,22,0,<<Other:32/native,Sel:32/native,0:32>>),
    count(0),
    ok = ?X:detach(),
    ?assertEqual(Other,owner(C,Sel)),
    ?assertEqual(maps:get(root,C),parent(C,Icon)).

reload(_C,_) ->
    {ok,Old} = gen_server:start(?X,[],[]),
    {ok,_} = timer:apply_after(150,gen_server,stop,[Old]),
    {ok,_} = ?X:start_link(),
    ?assertNot(is_process_alive(Old)).

reposition(C,_) ->
    Bar = window(C,1),
    Pop = window(C,2),
    focus(C),
    {ok,_} = ?X:start_link(),
    Rect = {10,0,300,32},
    ok = ?X:dock(Bar,Rect,top),
    ok = ?X:overlay(Pop,{10,32,200,200}),
    send(C,8,0,<<Bar:32/native>>),
    send(C,8,0,<<Pop:32/native>>),
    focus(C),
    %% Let the manager consume both MapNotify events, then simulate a
    %% different client moving and resizing each window.
    ok = ?X:detach(),
    [send(C,12,0,<<Id:32/native,15:16/native,0:16,75:32/native,77:32/native,
                   130:32/native,39:32/native>>) || Id <- [Bar,Pop]],
    ?assertEqual({75,77,130,39},geometry(C,Pop)),
    await_rect(C,Bar,Rect,40),
    ?assertEqual({75,77,130,39},geometry(C,Pop)).

await_rect(C,Id,Rect,Left) ->
    case geometry(C,Id) of
        Rect -> ok;
        _ when Left > 0 -> timer:sleep(20), await_rect(C,Id,Rect,Left-1);
        Actual -> error({geometry,Actual})
    end.
