%% X11 core drawing for ERM Shot. The frozen photo never leaves the X server.
%% Only a clean rendition of the selection is read back on explicit export.
-module(erm_shot_x11).
-export([start/2, paint/2, hit/3, export/3]).
-import(erm_panel_x11_wire, [send/4, ask/4, intern/2]).

-define(PANEL, 16#171e27).
-define(INK, 16#edf3fa).
-define(MUTED, 16#b2c3d5).
-define(ACCENT, 16#ace382).

start(#{depth:=24,root_format:={4,16#ff0000,16#ff00,16#ff},
        formats:=Formats,root:=Root,base:=Base,mask:=Mask}=C, Mode)
  when Mask band 15 =:= 15 ->
    lists:member({24,32,32}, Formats) orelse throw("Unsupported X11 pixel format"),
    {W,H} = size_of(C,Root),
    max(W,H) =< 32767 orelse throw("X screen exceeds the core coordinate range"),
    All = {0,0,W,H},
    Active = active(C,All),
    Initial = case Mode of
        region -> none;
        full -> All;
        window when Active =:= none -> throw("No visible active window");
        window -> Active
    end,
    <<1,_:120,PX:16/signed-native,PY:16/signed-native,_/binary>> =
        ask(C,query_pointer,0,<<Root:32/native>>),
    [Win,Photo,Frame,GC,Font,CF,Cursor,Tile,Brush,Shade] =
        [Base bor J || J <- lists:seq(1,10)],
    Keys = keymap(C),
    font(C,Font,<<"fixed">>),
    font(C,CF,<<"cursor">>),
    %% CreateGlyphCursor, XC_crosshair
    send(C,94,0,<<Cursor:32/native,CF:32/native,CF:32/native,
                  34:16/native,35:16/native,0:48,16#ffffffffffff:48>>),
    [pixmap(C,D,24,W,H) || D <- [Photo,Frame]],
    %% CreateGC with round joins, IncludeInferiors and graphics-exposures off.
    send(C,55,0,<<GC:32/native,Root:32/native,16#1c0c0:32/native,2:32/native,
                  1:32/native,Font:32/native,1:32/native,0:32>>),
    shade_gc(C,Shade,Tile,Brush),
    Screens = monitors(C,All),
    Monitor = screen_for(Screens,{PX,PY},All),
    X = C#{all=>All,win=>Win,photo=>Photo,frame=>Frame,gc=>GC,shade=>Shade,keys=>Keys,
           screens=>Screens,monitor=>Monitor},
    %% A competing grab (including another editor) must never see our overlay.
    grab(C,Root,15),
    copy(X,Root,Photo,All),
    %% Background pixmap, override-redirect, button/motion/expose, cursor.
    send(C,create_window,0,<<Win:32/native,Root:32/native,0:32,W:16/native,H:16/native,
          0:16,1:16/native,0:32,16#4a01:32/native,Photo:32/native,1:32/native,
          16#2804c:32/native,Cursor:32/native>>),
    send(C,change_property,0,<<Win:32/native,39:32/native,31:32/native,8,0:24,
                               8:32/native,"ERM Shot">>),
    sync(C),
    send(C,map_window,0,<<Win:32/native>>),
    {X,Initial,Active,{PX,PY}};
start(_,_) ->
    throw("ERM Shot needs a 24-bit TrueColor X11 display").

size_of(C,Id) ->
    <<1,_:120,W:16/native,H:16/native,_/binary>> = ask(C,get_geometry,0,<<Id:32/native>>),
    {W,H}.

%% XineramaQueryScreens supplies physical rectangles on a shared RandR root.
%% Keep controls on a usable output even if the monitors have unequal heights.
monitors(C,{0,0,SW,SH}) ->
    case ask(C,query_extension,0,<<8:16/native,0:16,"XINERAMA">>) of
        <<1,_:56,1,Op,_/binary>> ->
            case ask(C,Op,5,<<>>) of
                <<1,_:248,Data/binary>> ->
                    [{X,Y,W,H} || <<X:16/signed-native,Y:16/signed-native,
                                    W:16/native,H:16/native>> <= Data,
                                  X >= 0,Y >= 0,W > 0,H > 0,X+W =< SW,Y+H =< SH];
                _ -> []
            end;
        _ -> []
    end.

screen_for(Screens,{A,B},Default) ->
    case [R || {X,Y,W,H}=R <- Screens, A >= X, A < X+W, B >= Y, B < Y+H] of
        [First|_] -> First;
        [] -> Default
    end.

%% Capture the visible client rectangle, even when a WM reparents the client.
active(#{root:=Root}=C,{0,0,SW,SH}) ->
    Atom = intern(C,<<"_NET_ACTIVE_WINDOW">>),
    try
        <<1,32,_:240,Id:32/native>> =
            ask(C,get_property,0,<<Root:32/native,Atom:32/native,33:32/native,0:32,1:32/native>>),
        true = Id =/= 0 andalso Id =/= Root,
        <<1,_:200,2,_/binary>> = ask(C,get_window_attributes,0,<<Id:32/native>>),
        {W,H} = size_of(C,Id),
        <<1,1,_:80,X:16/signed-native,Y:16/signed-native,_/binary>> =
            ask(C,40,0,<<Id:32/native,Root:32/native,0:32>>),
        L = max(X,0), T = max(Y,0),
        R = min(SW,X+W), B = min(SH,Y+H),
        true = R > L andalso B > T,
        {L,T,R-L,B-T}
    catch error:{badmatch,_} -> none end.

keymap(#{keycodes:={Min,Max}}=C) ->
    <<1,Count,_:240,Data/binary>> = ask(C,get_keyboard_mapping,0,<<Min,(Max-Min+1),0:16>>),
    maps:from_list([{I,begin
        Offset = 4*(I-Min)*Count,
        <<_:Offset/binary,Lo:32/native,Rest/binary>> = Data,
        Hi = case Rest of <<K:32/native,_/binary>> when Count > 1, K > 0 -> K; _ -> Lo end,
        {Lo,Hi}
    end} || I <- lists:seq(Min,Max)]).

grab(C,Root,Tries) ->
    case ask(C,31,0,<<Root:32/native,0:32,1,1,0:16>>) of
        <<1,0,_/binary>> -> ok;
        <<1,1,_/binary>> when Tries > 0 -> timer:sleep(25), grab(C,Root,Tries-1);
        _ -> throw("Keyboard busy. Close the other picker and retry")
    end.

sync(#{socket:=Sock}=C) ->
    <<1,_/binary>> = ask(C,get_input_focus,0,<<>>),
    %% Fence preceding asynchronous draws. A failed blackout must not export.
    receive {x11_error,Sock,_,_} -> throw("X11 could not render this screenshot")
    after 0 -> ok end.

font(C,Font,Name) ->
    N = byte_size(Name),
    send(C,45,0,<<Font:32/native,N:16/native,0:16,Name/binary,0:(((-N) band 3)*8)>>).

pixmap(#{root:=R}=C,D,Depth,W,H) ->
    send(C,53,Depth,<<D:32/native,R:32/native,W:16/native,H:16/native>>).

%% Core stipple avoids a dependency on a compositor and works on bare Xorg.
shade_gc(#{root:=Root}=C,Shade,Tile,Brush) ->
    pixmap(C,Tile,1,2,2),
    send(C,55,0,<<Brush:32/native,Tile:32/native,4:32/native,0:32>>),
    rect(C,Tile,Brush,{0,0,2,2}),
    send(C,56,0,<<Brush:32/native,4:32/native,1:32/native>>),
    rect(C,Tile,Brush,{0,0,1,1}), rect(C,Tile,Brush,{1,1,1,1}),
    send(C,55,0,<<Shade:32/native,Root:32/native,16#904:32/native,
                  16#0b1017:32/native,2:32/native,Tile:32/native>>).

copy(#{gc:=G}=C,Src,Dst,{X,Y,W,H}) ->
    send(C,62,0,<<Src:32/native,Dst:32/native,G:32/native,X:16/native,Y:16/native,
                  X:16/native,Y:16/native,W:16/native,H:16/native>>).

pen(#{gc:=G}=C,RGB,Width) ->
    send(C,56,0,<<G:32/native,20:32/native,RGB:32/native,Width:32/native>>).

rect(C,D,G,{X,Y,W,H}) when W > 0, H > 0 ->
    send(C,70,0,<<D:32/native,G:32/native,X:16/native,Y:16/native,W:16/native,H:16/native>>);
rect(_,_,_,_) -> ok.

fill(#{frame:=D,gc:=G}=C,RGB,Box) ->
    pen(C,RGB,1), rect(C,D,G,Box).

line(C,RGB,Width,Points) ->
    pen(C,RGB,Width),
    polyline(C,<< <<X:16/native,Y:16/native>> || {X,Y} <- Points >>).

%% Bound core protocol request lengths even for a long unbroken pen stroke.
polyline(C,<<Part:8192/binary,Joint:4/binary,Rest/binary>>) when Rest =/= <<>> ->
    polyline(C,<<Part/binary,Joint/binary>>), polyline(C,<<Joint/binary,Rest/binary>>);
polyline(#{frame:=D,gc:=G}=C,Coords) ->
    send(C,65,0,<<D:32/native,G:32/native,Coords/binary>>).

outline(C,RGB,Width,{X,Y,W,H}) ->
    line(C,RGB,Width,[{X,Y},{X+W,Y},{X+W,Y+H},{X,Y+H},{X,Y}]).

text(#{frame:=D,gc:=G}=C,RGB,{X,Y},String) ->
    B = iolist_to_binary(String), N = byte_size(B),
    pen(C,RGB,1),
    send(C,74,0,<<D:32/native,G:32/native,X:16/native,Y:16/native,
                  N,0,B/binary,0:(((-N-2) band 3)*8)>>).

mark(C,{blackout,_,Box}) -> fill(C,0,Box);
mark(C,{box,Ink,Box}) -> outline(C,Ink,3,Box);
mark(C,{pen,Ink,Points}) -> line(C,Ink,3,Points);
mark(C,{label,Ink,{{X,Y},String}}) ->
    fill(C,?PANEL,{X,Y,12+6*length(String),22}),
    fill(C,Ink,{X,Y,3,22}),
    text(C,?INK,{X+7,Y+15},String);
mark(C,{arrow,Ink,{{X,Y},{A,B}}}) ->
    T = math:atan2(B-Y,A-X),
    Len = min(18,math:sqrt((A-X)*(A-X)+(B-Y)*(B-Y))*0.45),
    Tip = fun(D) -> {round(A-Len*math:cos(T+D)),round(B-Len*math:sin(T+D))} end,
    line(C,Ink,4,[{X,Y},{A,B}]),
    line(C,Ink,4,[Tip(0.5),{A,B},Tip(-0.5)]).

%% Render from the original every time. Never crop a UI frame or X window.
compose(#{photo:=Photo,frame:=D,all:=All}=C,Marks) ->
    copy(C,Photo,D,All),
    [mark(C,M) || M <- lists:reverse(Marks)].

export(#{frame:=D}=C,#{area:=Area,marks:=Marks},Action) ->
    compose(C,Marks),
    sync(C),
    erm_shot_export:run(C,D,Area,Action).

paint(#{frame:=D,win:=Win,all:=All}=C,#{area:=Area,marks:=Marks}=S) ->
    compose(C,Marks),
    case Area of
        none -> ok;
        _ -> surround(C,Area)
    end,
    case S of
        #{message:=Msg} when Msg =/= [] -> banner(C,S,Msg);
        #{hidden:=true} -> ok;
        #{area:=none} -> banner(C,S,"ERM SHOT    Drag a region    M  Monitor    F  Full screen    W  Window    Esc  Cancel");
        #{drag:=none} -> toolbar(C,S);
        _ -> dimensions(C,Area)
    end,
    copy(C,D,Win,All).

surround(#{all:={0,0,SW,SH},frame:=D,shade:=G}=C,{X,Y,W,H}) ->
    R = X+W, B = Y+H,
    [rect(C,D,G,Box) || Box <- [{0,0,SW,Y},{0,B,SW,SH-B},{0,Y,X,H},{R,Y,SW-R,H}]],
    outline(C,?PANEL,3,{X-1,Y-1,W+1,H+1}),
    outline(C,?ACCENT,1,{X-1,Y-1,W+1,H+1}),
    [fill(C,?ACCENT,{A-3,T-3,6,6}) || A <- [X,R], T <- [Y,B]].

banner(#{screens:=Screens,monitor:=Main}=C,#{pos:={PX,_}=P},Msg) ->
    {L,T,SW,SH} = screen_for(Screens,P,Main),
    Len = 6*length(Msg)+32, X = max(L,min(L+SW-Len,PX-Len div 2)), Y = T+max(0,SH-66),
    fill(C,?PANEL,{X,Y,Len,38}), fill(C,?ACCENT,{X,Y,3,38}),
    text(C,?INK,{X+16,Y+23},Msg).

size_text({_,_,W,H}) -> integer_to_list(W) ++ " x " ++ integer_to_list(H).

dimensions(#{all:={0,0,SW,SH}}=C,{X,Y,W,H}=Area) ->
    A = max(0,min(SW-100,X+W+10)), B = max(0,min(SH-26,Y+H+10)),
    fill(C,?PANEL,{A,B,98,24}), text(C,?INK,{A+9,B+16},size_text(Area)).

buttons() ->
    [{select,"S Crop"},{arrow,"A Arrow"},{box,"R Box"},{pen,"P Pen"},{label,"T Text"},
     {blackout,"B Blackout"},{colour,"1-4"},{undo,"Undo"},{redo,"Redo"},
     {save,"Save"},{copy,"Copy"},{cancel,"Esc"}].

%% The same layout drives display and hit testing. Wrap on narrow screens.
layout(#{all:=All,screens:=Screens,monitor:=Main},{X,Y,W,H}=Area) ->
    {SX,SY,SW,SH} = case Area of
        All -> Main;
        _ -> screen_for(Screens,{X+W div 2,Y+H div 2},Main)
    end,
    Btns = buttons(),
    Cols = min(length(Btns),max(1,(SW-16) div 76)),
    Rows = (length(Btns)+Cols-1) div Cols,
    BW = 12+Cols*76, BH = 34+Rows*34,
    L = max(SX,min(SX+SW-BW, X+(W-BW) div 2)),
    T = if Y+H >= SY, Y+H+BH+12 =< SY+SH -> Y+H+10;
           Y >= SY+BH+12, Y =< SY+SH -> Y-BH-10;
           true -> SY+max(0,SH-BH-12) end,
    {{L,T,BW,BH},[{K,Name,{L+8+(I rem Cols)*76,T+8+(I div Cols)*34,72,30}}
                   || {I,{K,Name}} <- lists:enumerate(0,Btns)]}.

hit(_,#{area:=none},_) -> canvas;
hit(_,#{hidden:=true},_) -> canvas;
hit(_,#{message:=M},_) when M =/= [] -> canvas;
hit(C,#{area:=Area},{X,Y}) ->
    {_,Buttons} = layout(C,Area),
    case [K || {K,_,{L,T,W,H}} <- Buttons, X >= L, X < L+W, Y >= T, Y < T+H] of
        [K] -> K;
        [] -> canvas
    end.

toolbar(C,#{area:=Area,tool:=Tool,ink:=Ink}) ->
    {{L,T,W,H}=Bar,Buttons} = layout(C,Area),
    fill(C,?PANEL,Bar),
    lists:foreach(fun({K,Name,{X,Y,BW,_}=Box}) ->
        {Bg,Fg} = case K of
            copy -> {?ACCENT,?PANEL};
            Tool -> {16#365d45,?INK};
            colour -> {Ink,?PANEL};
            _ -> {16#283441,?INK}
        end,
        fill(C,Bg,Box),
        text(C,Fg,{X+BW div 2-3*length(Name),Y+19},Name)
    end,Buttons),
    Msg = size_text(Area) ++ " px    Enter  Copy    Ctrl+S  Save    Tab  Hide tools    Arrows  Move    Ctrl+Arrows  Resize",
    text(C,?MUTED,{L+10,T+H-9},lists:sublist(Msg,(W-12) div 6)).
