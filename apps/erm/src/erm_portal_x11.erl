%% The GTKGS dialog owns text input, Tab, Return and ordinary mouse clicks.
%% Only the chooser's navigation and action keys use passive X11 grabs.
-module(erm_portal_x11).
-export([bounds/2,bind/4,event/2]).
-ifdef(TEST).
-export([parent_id/1,keys/0]).
-endif.
-import(erm_panel_x11_wire,[ask/4,send/4,intern/2]).

%% Match only this internally generated GTKGS instance, before it is mapped.
%% Outside HLWM, use the screen geometry and the normal WM dialog hints.
bounds(#{root:=Root}=C,Instance) ->
    Args = ["chain",",","rule","once","maxage=5","class=erm_portal",
            "instance=" ++ binary_to_list(Instance),"manage=on","floating=on",
            "floatplacement=center","focus=on",",","monitor_rect"],
    try
        {ok,Output} = erm_menu_exec:run("herbstclient",Args,500,128),
        [_,_,W,H] = string:lexemes(Output," \t\r\n"),
        Width = binary_to_integer(W),
        Height = binary_to_integer(H),
        true = Width > 0 andalso Height > 0,
        {Width,Height}
    catch error:_ ->
        <<1,_:120,SW:16/native,SH:16/native,_/binary>> = ask(C,get_geometry,0,<<Root:32/native>>),
        {SW,SH}
    end.

bind(C,Instance,Parent,Modal) ->
    {ok,Id} = erm_panel_x11:find_window(C,Instance),
    erm_menu_x11:dialog(C,Id),
    Attached = transient(C,Id,parent_id(Parent)),
    X = erm_menu_x11:shortcuts(C,Id,keys()),
    %% GTK writes _NET_WM_STATE when mapping the window. Let it apply
    %% the validated modal hint then so it survives the first show.
    X#{modal=>Attached andalso Modal}.

%% The caller supplies a parent handle, never a target for a write. Ignore
%% missing, stale, foreign-screen and root handles. A modal hint without a
%% transient parent could otherwise make a chooser desktop-modal.
parent_id(<<"x11:",Hex/binary>>) when byte_size(Hex) =< 10 ->
    case re:run(Hex,<<"\\A(?:0[xX])?([0-9a-fA-F]{1,8})\\z">>,[{capture,[1],binary}]) of
        {match,[Digits]} -> binary_to_integer(Digits,16);
        nomatch -> 0
    end;
parent_id(_) -> 0.

transient(#{root:=Root}=C,Id,Parent) when Parent > 0, Parent =/= Root, Parent =/= Id ->
    case ask(C,query_tree,0,<<Parent:32/native>>) of
        <<1,_:56,Root:32/native,_/binary>> ->
            For = intern(C,<<"WM_TRANSIENT_FOR">>),
            send(C,change_property,0,<<Id:32/native,For:32/native,33:32/native,32,0:24,
                                       1:32/native,Parent:32/native>>),
            true;
        _ -> false
    end;
transient(_,_,_) -> false.

keys() ->
    Ctrl = 4, Alt = 8,
    #{{16#ff52,0} => previous, {16#ff54,0} => next,
      {16#ff55,0} => page_up, {16#ff56,0} => page_down,
      {16#ff52,Alt} => parent, {16#ff50,Alt} => home,
      {$h,Ctrl} => hidden, {$l,Ctrl} => location, {$\s,Ctrl} => mark,
      {16#ff0d,Ctrl} => accept, {16#ff8d,Ctrl} => accept, {16#ff1b,0} => cancel}.

%% Switching applications must leave the pending portal request intact.
event(X,Packet) -> erm_menu_x11:shortcut(X,Packet).
