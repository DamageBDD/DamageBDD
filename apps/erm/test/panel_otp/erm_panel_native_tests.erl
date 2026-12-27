%% Optional end-to-end GTKGS test. Run only on disposable displays with a
%% private bus. Connect to the same native node that ships with ERM.
-module(erm_panel_native_tests).
-include_lib("eunit/include/eunit.hrl").

native_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"),os:getenv("ERM_PANEL_TEST_GTK")} of
        {"1",Bin} when is_list(Bin),Bin=/=[] ->
            {timeout,30,fun() -> smoke(filename:absname(Bin)) end};
        _ -> []
    end.

smoke(Path) ->
    application:set_env(erm,gtknode4_cnode_executable,Path),
    {ok,Sup} = erm_panel_sup:boot(),
    unlink(Sup),
    Ref = monitor(process,Sup),
    try
        {ok,#{start:={gtknode4_sup,start_link,[Gtk]}}} =
            supervisor:get_childspec(Sup,gtknode4_sup),
        await(fun(#{docks:=Ds}) -> Ds=/=[] end),
        {W,H} = erm_panel_x11:screen(),
        %% Reconfigure from one output to two and back, without restarting.
        D = #{index=>0,rect=>{0,0,W div 2,H},tags=>[{$#,<<"1">>},{$-,<<"2">>}],
              title=><<"Editor">>,focused=>true},
        Other = D#{index=>1,rect=>{W div 2,0,W div 2,H},focused=>false,title=><<>>,
                   tags=>[{$%,<<"1">>},{$+,<<"2">>}]},
        erm_panel ! {panel_desktop,[D,Other]},
        #{docks:=[A,B]} = erm_panel:status(),
        ?assertNotEqual(maps:get(primary,A),maps:get(primary,B)),
        ?assertNotEqual(maps:get(xid,A),maps:get(xid,B)),
        devices(),
        wifi_picker(),
        Refs = tag_refs(),
        Left = D#{focused=>false,title=><<>>,tags=>[{$+,<<"1">>},{$%,<<"2">>}]},
        Right = Other#{focused=>true,title=><<"Terminal">>,tags=>[{$-,<<"1">>},{$#,<<"2">>}]},
        [erm_panel ! {panel_desktop,Ds} || _ <- lists:seq(1,4), Ds <- [[Left,Right],[D,Other]]],
        ?assertEqual(Refs,tag_refs()),
        monitor_groups(D,Other),
        tag_switches(D#{rect=>{0,0,W,H}}),
        recent_titles(D#{rect=>{0,0,W,H}}),
        window_list(D#{rect=>{0,0,W,H}}),
        erm_panel ! {panel_desktop,[D#{rect=>{0,0,W,H},title=>binary:copy(<<"m">>,250),
            tags=>[{$:,integer_to_binary(N)} || N <- lists:seq(1,9)]}]},
        #{docks:=[#{xid:=Bar}]} = erm_panel:status(),
        ok = erm_panel:show(clock),
        #{overlay:=clock} = erm_panel:status(),
        clock_keyboard(W,H),
        erm_panel ! {gtkgs,0,change,search,[#{text=><<"Sydney">>}]},
        erm_panel ! {gtkgs,0,keypress,[],[escape]},
        #{overlay:=none} = erm_panel:status(),
        sampler_backpressure(whereis(erm_panel)),
        erm_panel ! {panel_hook,activity},
        #{overlay:=activity} = erm_panel:status(),
        Item = #{id=><<"test">>,icon=><<"audio-volume-high-symbolic">>,
                 pixmap=>undefined,attention=>false,title=><<"Sound">>},
        Items = [Item#{id=>integer_to_binary(I)} || I <- lists:seq(1,15)],
        erm_panel ! {panel_items,Items},
        #{status_notifiers:=15} = erm_panel:status(),
        tray_updates_keep_buttons(Items),
        %% Allow GTK a frame to negotiate the natural width of the title
        %% and the full tray, then check the actual dock on the server.
        timer:sleep(120),
        C = erm_panel_x11_wire:open(),
        try
            <<_:128,Width:16/native,_/binary>> = erm_panel_x11_wire:ask(C,get_geometry,0,<<Bar:32/native>>),
            ?assertEqual(W,Width)
        after erm_panel_x11_wire:close(C) end,
        erm_panel ! {panel_items,[Item]},
        erm_panel ! {panel_menu,<<"test">>,[#{id=>1,label=><<"Muted">>,enabled=>true}]},
        #{overlay:={sni,_,_},status_notifiers:=1} = erm_panel:status(),
        erm_panel ! {panel_hook,reload},
        receive {'DOWN',Ref,process,Sup,shutdown} -> ok after 7000 -> error(shutdown_timeout) end,
        ?assertEqual(stopped,erm_panel:status()),
        ?assertEqual(undefined,whereis(erm_panel_x11)),
        shared_start(Gtk)
    after
        case is_process_alive(Sup) of true -> gen_server:stop(Sup); false -> ok end,
        application:unset_env(erm,gtknode4_cnode_executable)
    end.

%% A desktop-scale display must not squeeze the keyboard into the 490 px
%% clock popup. Check the separate mapped X window and retained input focus.
clock_keyboard(W,H) ->
    #{popup:=#{xid:=Pop,rect:={_,_,Frame,_}},bars:=[#{keyboard_button:=Button}]} =
        sys:get_state(erm_panel),
    {keyboard,toggle}=Toggle = gtkgs:read(Button,data),
    Click = fun() -> erm_panel ! {gtkgs,Button,click,Toggle,[]} end,
    %% Respect an existing manual preference. Never write the user's settings.
    #{keyboard:=#{auto:=Auto}} = erm_panel:status(),
    C = erm_panel_x11_wire:open(),
    try
        Key = erm_panel_x11_wire:intern(C,<<"_ERM_VIRTUAL_KEYBOARD">>),
        Check = fun(Status) ->
            await(fun(#{overlay:=Overlay,keyboard:=#{status:=Current}}) ->
                Overlay =:= clock andalso Current =:= Status andalso
                    keyboard_visible(C,Key,Pop,W,H,Frame) =:= (Status =:= visible)
            end),
            <<_:64,Pop:32/native,_/binary>> = erm_panel_x11_wire:ask(C,get_input_focus,0,<<>>)
        end,
        %% The display is isolated but the host's input devices are real.
        %% The native hardware fixture checks both outcomes deterministically.
        await(fun(#{keyboard:=#{status:=S}}) -> S =:= visible orelse S =:= hidden end),
        case erm_panel:status() of
            #{keyboard:=#{status:=visible}} -> ?assert(Auto);
            #{keyboard:=#{status:=hidden}} -> Check(hidden), Click()
        end,
        Check(visible),
        Click(), Check(hidden),
        Click(), Check(visible)
    after erm_panel_x11_wire:close(C) end.

keyboard_visible(#{root:=Root}=C,Key,Pop,W,H,Frame) ->
    <<_:256,Children/binary>> = erm_panel_x11_wire:ask(C,query_tree,0,<<Root:32/native>>),
    lists:any(fun(Id) ->
        Prop = erm_panel_x11_wire:ask(C,get_property,0,
            <<Id:32/native,Key:32/native,33:32/native,0:32,1:32/native>>),
        case Prop of
            <<1,32,_:48,33:32/native,0:32,1:32/native,_:96,Pop:32/native>> ->
                case {erm_panel_x11_wire:ask(C,get_window_attributes,0,<<Id:32/native>>),
                      erm_panel_x11_wire:ask(C,get_geometry,0,<<Id:32/native>>)} of
                    {<<_:208,2,_/binary>>,
                     <<_:96,X:16/signed-native,Y:16/signed-native,Width:16/native,
                       Height:16/native,_/binary>>} ->
                        X >= 0 andalso Y >= 0 andalso X+Width =< W andalso Y+Height =< H
                            andalso Width >= W*9 div 10 andalso (W < 600 orelse Width > Frame);
                    _ -> false
                end;
            _ -> false
        end
    end,[Id || <<Id:32/native>> <= Children]).

%% Exercise the same entry point as a user at the erm_user shell. The
%% panel must outlive its starter, and leave the existing GTK stack up.
shared_start(Gtk) ->
    {ok,Renderer} = gtknode4_sup:start_link(Gtk),
    unlink(Renderer),
    try
        {ok,Panel} = erm_panel:start(),
        await(fun(#{docks:=Ds}) -> Ds=/=[] end),
        ?assertEqual({ok,Panel},erm_panel:start()),
        Ref = monitor(process,erm_panel_sup),
        ok = erm_panel:stop(),
        receive {'DOWN',Ref,process,_,shutdown} -> ok after 7000 -> error(shutdown_timeout) end,
        ?assert(is_process_alive(Renderer))
    after
        gen_server:stop(Renderer)
    end.

await(Check) -> await(Check,100).
await(_,0) -> error({panel_timeout,erm_panel:status()});
await(Check,N) ->
    case Check(erm_panel:status()) of
        true -> ok;
        false -> timer:sleep(50),await(Check,N-1)
    end.

tray_updates_keep_buttons(Items) ->
    await_tray(),
    erm_panel ! {gtkgs,0,click,next_tray,[]},
    #{bars:=[#{page:=1,tray_buttons:=Buttons}]} = sys:get_state(erm_panel),
    [First|_] = Buttons,
    {activate,Key} = gtkgs:read(First,data),
    [erm_panel ! {panel_items,[I#{title=>integer_to_binary(N),attention=>true} || I <- Items]}
        || N <- lists:seq(1,50)],
    await_tray(),
    #{bars:=[#{page:=1,tray_buttons:=Buttons}]} = sys:get_state(erm_panel),
    ?assertEqual({activate,Key},gtkgs:read(First,data)),
    ?assertMatch(#{tooltip:=<<"50">>},gtkgs:read(First,options)).

await_tray() ->
    await(fun(_) -> not maps:is_key(tray_pending,sys:get_state(erm_panel)) end).

wifi_picker() ->
    #{bars:=Bars} = sys:get_state(erm_panel),
    [begin
        Action = gtkgs:read(Button,data),
        ?assertEqual({open,I,wifi},Action),
        erm_panel ! {gtkgs,Button,click,Action,[]},
        #{popup:=#{index:=I,kind:=wifi,pinned:=true}} = sys:get_state(erm_panel),
        erm_panel ! {gtkgs,0,keypress,[],[escape]},
        #{overlay:=none} = erm_panel:status()
    end || #{index:=I,wifi_button:=Button} <- Bars],
    ?assert(lists:all(fun(B) -> maps:is_key(wifi_button,B) end,Bars)).

devices() ->
    Rows = [#{id=>integer_to_binary(N),name=><<"Phone">>,status=>connected} || N <- lists:seq(1,12)],
    View = #{state=>ready,connected=>12,available=>0,version=>make_ref(),devices=>Rows},
    erm_panel ! {panel_kdeconnect,View},
    #{kdeconnect:=#{connected:=12,available:=0}} = erm_panel:status(),
    #{bars:=[_,_]=Bars} = sys:get_state(erm_panel),
    [begin
        ?assertEqual({open,I,kdeconnect},gtkgs:read(B,data)),
        ?assertMatch(#{accessible_label:= <<"KDE Connect, 12 connected, 0 available to pair">>},
                     gtkgs:read(B,options))
     end || #{device_button:=B,index:=I} <- Bars],
    ok = erm_panel:show(kdeconnect),
    #{popup:=#{visible_devices:=[#{id:=<<"1">>}|_],device_per:=Per,win:=Win}} = sys:get_state(erm_panel),
    erm_panel ! {gtkgs,0,click,{device_page,1},[]},
    #{popup:=#{device_page:=2,visible_devices:=[#{id:=Next}|_]}} = sys:get_state(erm_panel),
    ?assertEqual(integer_to_binary(Per+1),Next),
    erm_panel ! {panel_kdeconnect,erm_panel_kdeconnect:empty()},
    #{popup:=#{win:=Win,device_page:=1,visible_devices:=[]}} = sys:get_state(erm_panel),
    erm_panel ! {gtkgs,0,click,close,[]},
    #{overlay:=none} = erm_panel:status().

tag_refs() ->
    #{bars:=Bars} = sys:get_state(erm_panel),
    [Refs || #{tag_refs:=Refs} <- Bars].

tag_switches(D) ->
    erm_panel ! {panel_desktop,[D]},
    [Refs] = tag_refs(),
    erm_panel ! {panel_desktop,[D#{tags=>[{$.,<<"1">>},{$#,<<"2">>}]}]},
    ?assertEqual([Refs],tag_refs()),
    case Refs of
        [Only] ->
            ?assertEqual({open,0,tags},gtkgs:read(Only,data)),
            ?assertMatch(#{label:=<<"2 ▾"/utf8>>},gtkgs:read(Only,options));
        [First,Second] ->
            Box = gtkgs:read(First,parent),
            ?assertMatch(#{classes:=<<"ep_tags ep_empty1 ep_selected2">>},gtkgs:read(Box,options)),
            ?assertEqual({use,0,<<"2">>},gtkgs:read(Second,data)),
            erm_panel ! {panel_desktop,[D#{tags=>[{$#,<<"dev">>}]}]},
            ?assertEqual([[First]],tag_refs()),
            ?assertEqual({use,0,<<"dev">>},gtkgs:read(First,data)),
            ?assertMatch(#{label:=<<"dev">>,tooltip:=<<"Workspace dev">>},gtkgs:read(First,options))
    end.

monitor_groups(Left,Right) ->
    Rows = [#{id=>Id,title=><<"Report">>,app=><<"Editor">>,tag=>T,focused=>Id=:=<<"0x1">>}
            || {Id,T} <- [{<<"0x1">>,<<"1">>},{<<"0x2">>,<<"2">>},{<<"0x3">>,<<"1">>}]],
    erm_panel ! {panel_desktop,[Left#{windows=>Rows},Right#{windows=>Rows}]},
    erm_panel ! {gtkgs,0,click,{open,1,windows},[]},
    Check = fun(Ids,N) ->
        #{popup:=#{window_rows:=Widgets,divider:=Line}} = sys:get_state(erm_panel),
        ?assertEqual([{jump,Id} || Id <- Ids],[gtkgs:read(B,data) || #{name:=B} <- Widgets]),
        ?assertEqual(Line,maps:get(divider,lists:nth(N,Widgets))),
        ?assertMatch(#{shown:=true},gtkgs:read(Line,options))
    end,
    Check([<<"0x2">>,<<"0x1">>,<<"0x3">>],2),
    L = Left#{tags=>[{$-,<<"1">>},{$#,<<"2">>}]},
    R = Right#{tags=>[{$+,<<"1">>},{$%,<<"2">>}]},
    erm_panel ! {panel_desktop,[L#{windows=>Rows},R#{windows=>Rows}]},
    Check([<<"0x1">>,<<"0x3">>,<<"0x2">>],3),
    One = [hd(Rows)],
    erm_panel ! {panel_desktop,[L#{windows=>One},R#{windows=>One}]},
    #{popup:=#{divider:=none}} = sys:get_state(erm_panel),
    erm_panel ! {gtkgs,0,click,close,[]},
    #{overlay:=none} = erm_panel:status().

recent_titles(#{rect:={_,_,W,_}}=D) when W>=1024 ->
    Rows = [#{id=>integer_to_binary(I),title=><<"Notes">>,app=><<"Editor">>,
              tag=><<"1">>,focused=>I=:=1} || I <- lists:seq(1,40)],
    erm_panel ! {panel_desktop,[D#{windows=>Rows}]},
    Bar = fun() -> #{bars:=[B]} = sys:get_state(erm_panel), B end,
    await(fun(_) -> not maps:is_key(measuring,Bar()) end),
    #{title_refs:=[First,Second|_]=Refs,strip_width:=Space,viewport:=View,counter:=Counter} = Bar(),
    ?assertEqual(Space,gtkgs:read(View,allocated_width)),
    ?assertEqual(windows,gtkgs:read(First,data)),
    ?assertEqual({recent,0,<<"2">>},gtkgs:read(Second,data)),
    ?assertEqual({open,0,windows},gtkgs:read(Counter,data)),
    [A|Tail] = Rows,
    erm_panel ! {panel_desktop,[D#{windows=>[A#{title=><<"Edited">>}|Tail]}]},
    #{title_refs:=Refs} = Bar(),
    ?assertMatch(#{label:= <<"Edited">>},gtkgs:read(First,options)),
    %% The actual tray page consumes exactly two slots of title space.
    Items = [#{id=>Id,icon=><<"audio-volume-high-symbolic">>,pixmap=>undefined,
               attention=>false,title=><<"Sound">>} || Id <- [<<"a">>,<<"b">>]],
    erm_panel ! {panel_items,Items},
    await(fun(_) -> maps:get(strip_width,Bar()) =:= Space-52 end),
    erm_panel ! {panel_items,[]},
    await(fun(_) -> maps:get(strip_width,Bar()) =:= Space end);
recent_titles(_) -> ok.

window_list(#{rect:={_,_,W,H}}=D) ->
    All = [#{id=><<"0x",(integer_to_binary(I,16))/binary>>,
             title=><<"Report">>,app=><<"Editor">>,tag=><<"dev">>,
             focused=>I=:=1} || I <- lists:seq(1,max(12,1+(W div 480+1)*(H div 36+1)))],
    [First|Rest] = Rows = lists:sublist(All,12),
    erm_panel ! {panel_desktop,[D#{windows=>Rows}]},
    #{windows:=12} = erm_panel:status(),
    #{bars:=[#{counter:=Counter}]} = sys:get_state(erm_panel),
    ?assertMatch(#{label:=<<"▣ 12"/utf8>>},gtkgs:read(Counter,options)),
    ok = erm_panel:show(windows),
    #{popup:=#{window_rows:=[#{name:=Button}|_]=Shown,rect:=Start,xid:=Id}} = sys:get_state(erm_panel),
    ?assert(H < 600 orelse length(Shown) =:= 12),
    ?assertEqual({jump,<<"0x1">>},gtkgs:read(Button,data)),
    Name = binary:copy(<<"Weekly report ">>,10),
    erm_panel ! {panel_desktop,[D#{windows=>[First#{title=>Name}|Rest]}]},
    #{popup:=#{window_rows:=[#{name:=Button}|_],rect:=Wider,xid:=Id}} = sys:get_state(erm_panel),
    ?assert(W < 900 orelse element(3,Wider) > element(3,Start)),
    ?assertMatch(#{tooltip:=Name},gtkgs:read(Button,options)),
    await_size(Id,Wider),
    erm_panel ! {panel_desktop,[D#{windows=>All}]},
    #{popup:=#{per:=Per,rect:=Expanded,xid:=Id}} = sys:get_state(erm_panel),
    ?assert(Per < length(All)),
    await_size(Id,Expanded),
    erm_panel ! {gtkgs,0,click,{turn,1},[]},
    #{popup:=#{win_page:=2,window_rows:=[#{name:=Next}|_]}} = sys:get_state(erm_panel),
    ?assertEqual({jump,maps:get(id,lists:nth(Per+1,All))},gtkgs:read(Next,data)),
    %% A queued click from the previous page must not change focus.
    erm_panel ! {gtkgs,0,click,{jump,<<"0x1">>},[]},
    #{overlay:=windows} = erm_panel:status(),
    erm_panel ! {panel_desktop,[D#{windows=>[]}]},
    #{windows:=0,overlay:=windows} = erm_panel:status(),
    #{popup:=#{win_page:=1,window_rows:=[],empty:=Empty,rect:=Small}} = sys:get_state(erm_panel),
    await_size(Id,Small),
    ?assertMatch(#{shown:=true},gtkgs:read(Empty,options)),
    erm_panel ! {gtkgs,0,click,close,[]},
    #{overlay:=none} = erm_panel:status().

await_size(Id,{_,_,W,H}) ->
    %% Check the size after GTK has negotiated its minimum, not just the
    %% initial ConfigureWindow request from the Erlang connection.
    timer:sleep(120),
    C = erm_panel_x11_wire:open(),
    try
        await(fun(_) ->
            case erm_panel_x11_wire:ask(C,get_geometry,0,<<Id:32/native>>) of
                <<_:128,W:16/native,H:16/native,_/binary>> -> true;
                _ -> false
            end
        end)
    after erm_panel_x11_wire:close(C) end.

sampler_backpressure(Panel) ->
    await(fun(#{samples:=N}) -> N>0 end),
    #{sampler:=Old,history:=[M|_]} = sys:get_state(Panel),
    %% Simulate loading the fix into a running VM with the original sender
    %% and a backlog. Input behind the old readings must still reach GTK.
    [Panel ! {sample,Old,M} || _ <- lists:seq(1,2205)],
    Panel ! {gtkgs,0,click,{open,0,menu},[]},
    ?assertMatch(#{overlay:=menu},gen_server:call(Panel,status,3000)),
    Panel ! {gtkgs,0,click,close,[]},
    await(fun(#{samples:=N,overlay:=K}) -> N>0 andalso K=:=none end),
    #{sampler:=New,history:=Before} = sys:get_state(Panel),
    ?assertNotEqual(Old,New),
    %% Block the consumer for two sampling periods. Only one batch can be
    %% outstanding, and the withheld readings must reach the graph later.
    ok = sys:suspend(Panel),
    try
        timer:sleep(2200),
        {messages,Queue} = process_info(Panel,messages),
        ?assertEqual(1,length([ok || {samples,Pid,_} <- Queue,Pid=:=New]))
    after ok = sys:resume(Panel) end,
    await(fun(#{samples:=N}) -> N>=length(Before)+2 end).
