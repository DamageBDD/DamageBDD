-module(erm_portal_x11_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_panel_x11_wire,[ask/4,send/4,intern/2]).
-define(X,erm_portal_x11).

parent_handle_test() ->
    ?assertEqual(16#21ab,?X:parent_id(<<"x11:21Ab">>)),
    ?assertEqual(16#21ab,?X:parent_id(<<"x11:0x000021ab">>)),
    [?assertEqual(0,?X:parent_id(P)) || P <- [<<>>,<<"wayland:21ab">>,<<"x11:">>,
        <<"x11:0">>,<<"x11:+123">>,<<"x11:-1">>,<<"x11:1\n">>,<<"x11:100000001">>]].

shortcuts_test() ->
    Keys = ?X:keys(),
    ?assertEqual(previous,maps:get({16#ff52,0},Keys)),
    ?assertEqual(parent,maps:get({16#ff52,8},Keys)),
    ?assertEqual(hidden,maps:get({$h,4},Keys)),
    ?assertEqual(location,maps:get({$l,4},Keys)),
    ?assertEqual(mark,maps:get({32,4},Keys)),
    ?assertEqual(accept,maps:get({16#ff0d,4},Keys)),
    ?assertEqual(cancel,maps:get({16#ff1b,0},Keys)),
    %% GTK retains text entry, Return and forward/backward focus traversal.
    [?assertNot(maps:is_key(K,Keys)) || K <- [{$h,0},{$l,0},{32,0},{16#ff0d,0},
                                               {16#ff09,0},{16#ff09,1}]].

events_test() ->
    ?assertEqual(previous,?X:event(#{},<<4,4,0:240>>)),
    ?assertEqual(next,?X:event(#{},<<4,5,0:240>>)),
    [?assertEqual(ignore,?X:event(#{},Packet)) || Packet <- [
        <<4,1,0:240>>, <<10,3,0:240>>, <<29,0:248>>, <<130,0:248>>, <<>>]].

%% Run only on the disposable X server used by the desktop integration suite.
desktop_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"),os:getenv("DISPLAY")} of
        {"1",[_|_]} -> {timeout,10,fun desktop/0};
        _ -> []
    end.

desktop() ->
    C = erm_panel_x11_wire:open(),
    try
        Instance = <<"erm-portal-test">>,
        {W,H} = ?X:bounds(C,Instance),
        ?assert(W > 0 andalso H > 0),
        Parent = window(C,1,<<"parent">>),
        Id = window(C,2,Instance),
        Handle = <<"x11:",(integer_to_binary(Parent,16))/binary>>,
        X = ?X:bind(C,Instance,Handle,true),
        ?assertEqual([Parent],property(C,Id,<<"WM_TRANSIENT_FOR">>)),
        ?assert(maps:get(modal,X)),
        ?assertEqual([intern(C,<<"_NET_WM_WINDOW_TYPE_DIALOG">>)],
                     property(C,Id,<<"_NET_WM_WINDOW_TYPE">>)),
        ?assertEqual([],property(C,Parent,<<"_NET_WM_STATE">>)),
        %% Up and Alt+Up share a physical key. Caps/Num Lock and either
        %% combination must not interfere with the requested action.
        [Up|_] = [Code || {{Code,0},previous} <- maps:to_list(maps:get(keys,X))],
        [?assertEqual(Action,?X:event(X,<<2,Up,0:208,(Mod bor Locks):16/native,0:16>>))
            || Locks <- [0,2,16,18], {Mod,Action} <- [{0,previous},{8,parent},{4,ignore}]],
        %% A parent that exited before the dialog was mapped must not leave
        %% an orphan modal blocking the desktop.
        send(C,destroy_window,0,<<Parent:32/native>>),
        Orphan = window(C,3,<<"orphan">>),
        ?assertMatch(#{modal:=false},?X:bind(C,<<"orphan">>,Handle,true)),
        ?assertEqual([],property(C,Orphan,<<"WM_TRANSIENT_FOR">>)),
        receive {x11_error,_,_,Reason} -> error({x11_error,Reason}) after 0 -> ok end
    after erm_panel_x11_wire:close(C) end.

window(#{root:=Root,base:=Base}=C,N,Instance) ->
    Id = Base bor N,
    send(C,create_window,0,<<Id:32/native,Root:32/native,0:32,50:16/native,20:16/native,
                             0:16,1:16/native,0:64>>),
    Class = <<Instance/binary,0,"erm_portal",0>>,
    Size = byte_size(Class),
    send(C,change_property,0,<<Id:32/native,67:32/native,31:32/native,8,0:24,
                               Size:32/native,Class/binary,0:(((-Size) band 3)*8)>>),
    Id.

property(C,Id,Name) ->
    Key = intern(C,Name),
    <<1,_:248,Data/binary>> = ask(C,get_property,0,<<Id:32/native,Key:32/native,
                                                      0:64,128:32/native>>),
    [Value || <<Value:32/native>> <= Data].
