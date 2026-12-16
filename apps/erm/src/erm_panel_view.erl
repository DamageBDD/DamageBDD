%% One responsive dock per monitor. GTKGS owns widgets and accessibility,
%% the X connection supplies the desktop hints before the first map.
-module(erm_panel_view).
-export([style/0, open/3, update/2, metrics/2, clocks/3, tray/4, hit/3,
         window/3, show/1, widget/3, row/2, col/2, button/5, label/3, set/2,
         bin/1, clip/2, pct/1, rate/1, bytes/1, inside/3]).
-ifdef(TEST).
-export([layout/1, page/4, spark/1]).
-endif.

-define(SLOT, 26).

bin(Text) -> unicode:characters_to_binary(Text).
widget(Type,Parent,Opts) ->
    {gtkgs_ref,_,_} = gtkgs:create(Type, Parent, Opts).
row(P,C) -> widget(frame,P,[{orient,horizontal},{class,C}]).
col(P,C) -> widget(frame,P,[{orient,vertical},{class,C}]).
button(P,Text,Data,C,Hint) ->
    widget(button,P,[{label,bin(Text)},{data,Data},{class,C},
                     {tooltip,bin(Hint)},{accessible_label,bin(Hint)}]).
label(P,Text,C) -> widget(label,P,[{label,bin(Text)},{class,C},{align,start}]).
set(Ref,Options) -> ok = gtkgs:config(Ref,Options).

window(Title,{_,_,W,H}=Rect,Kind) ->
    Id = bin(["erm-panel-",os:getpid(),"-",integer_to_list(erlang:unique_integer([positive]))]),
    Win = widget(window,gtkgs:server(),[{title,Title},{wm_class,"erm_panel"},
        {wm_instance,Id},{width,W},{height,H},{class,"ep"},{show,false},
        {chat_shortcuts,Kind =:= overlay}]),
    Xid = find(Id, 5),
    case Kind of
        overlay -> ok = erm_panel_x11:overlay(Xid,Rect);
        Edge -> ok = erm_panel_x11:dock(Xid,Rect,Edge)
    end,
    #{win=>Win,xid=>Xid,rect=>Rect}.

find(Id,N) ->
    case erm_panel_x11:find_window(Id) of
        {ok,X} -> X;
        {error,not_found} when N>0 -> timer:sleep(20),find(Id,N-1);
        Error -> error({gtk_window_unavailable,Error})
    end.

show(#{win:=Win,xid:=Xid,rect:=Rect}) ->
    set(Win,{show,true}),
    ok = erm_panel_x11:move_resize(Xid,Rect).

%% Fixed widths at the right edge make native tray coordinates independent
%% of title length, tag count and changes to the local clock.
layout(W) ->
    Clock = if W>=850 -> 174; true -> 72 end,
    Capacity = if W>=1650 -> 9; W>=1350 -> 7; W>=1050 -> 6; W>=760 -> 5;
                  W>=500 -> 4; W>=360 -> 2; true -> 1 end,
    Pins = if W>=1780 -> 2; W>=1450 -> 1; true -> 0 end,
    Cpu = if W>=1210 -> 176; W>=435 -> 88; true -> 0 end,
    Ram = if W>=1250 -> 182; W>=850 -> 96; true -> 0 end,
    Net = if W>=1110 -> 136; true -> 0 end,
    Budget = W-Clock-Capacity*?SLOT-Pins*142-Cpu-Ram-Net-130,
    #{width=>W,clock_width=>Clock,capacity=>Capacity,pins=>Pins,
      tag_budget=>Budget,cpu_width=>Cpu,net_width=>Net}.

tag_width({_,N}) ->
    case string:length(N) of 1 -> 29; Size -> 16+min(6,Size)*13 end.

open(#{index:=I,rect:={X,Y,W,H}}=D,#{edge:=Edge,height:=Size},Primary) ->
    Top = case Edge of top -> Y; bottom -> Y+H-Size end,
    Rect = {X,Top,W,Size},
    Window = window("ERM Panel",Rect,Edge),
    Layout = layout(W),
    Root = row(maps:get(win,Window),"ep_bar"),
    Mark = if W>=660 -> "≡  ERM"; true -> "≡" end,
    button(Root,Mark,{open,I,menu},"ep_brand","ERM applications and session"),
    Tags = row(Root,"ep_tags"),
    %% Keep untrusted title length out of the dock's minimum width. The
    %% viewport can shrink while the tray and clock retain exact positions.
    Viewport = widget(scrolled,Root,[{orient,horizontal},{hexpand,true},
        {hscroll,automatic},{vscroll,never},{class,"ep_view"},{show,W>=760}]),
    Title = button(Viewport,"",windows,"ep_title","Window picker"),
    case W<760 of true -> widget(frame,Root,[{hexpand,true}]); false -> ok end,
    Cpu = button(Root,"",{open,I,activity},"ep_percent","System activity"),
    Mem = button(Root,"",{open,I,activity},"ep_ram","Memory"),
    Net = button(Root,"",{open,I,activity},"ep_net","Network"),
    Pins = button(Root,"",{open,I,clock},"ep_away","World clock"),
    Tray = row(Root,"ep_tray"),
    %% A native tooltip here would cover the preview.
    Clock = widget(button,Root,[{data,{open,I,clock}},{class,"ep_clock"},
        {width,maps:get(clock_width,Layout)},{accessible_label,"Local time and world clock"}]),
    set(Mem,{show,W>=850}),
    set(Net,[{show,W>=1110},{width,maps:get(net_width,Layout)}]),
    set(Cpu,[{show,W>=435},{width,maps:get(cpu_width,Layout)}]),
    set(Pins,{show,false}),
    B = maps:merge(Window,Layout),
    update(B#{index=>I,monitor=>D,primary=>Primary,tag_box=>Tags,title=>Title,
              cpu=>Cpu,memory=>Mem,net=>Net,away=>Pins,tray=>Tray,clock=>Clock,
              icons=>[],slots=>[],page=>0},D).

update(#{monitor:=D,tag_refs:=_}=B,D) -> B;
update(#{index:=I,width:=W,tag_box:=Box,title:=Title}=B,#{tags:=Tags,title:=Name}=D) ->
    Compact = W<760 orelse lists:sum([tag_width(T) || T <- Tags])>maps:get(tag_budget,B),
    Refs = case maps:get(tag_state,B,undefined) of
        Tags -> maps:get(tag_refs,B);
        _ ->
            [gtkgs:destroy(R) || R <- maps:get(tag_refs,B,[])],
            case {Tags,Compact} of
                {[],_} -> [];
                {_,true} ->
                    Active = [N || {M,N} <- Tags,M =:= $# orelse M =:= $+],
                    Current = case Active of [] -> "Tags"; [A|_] -> clip(A,4) end,
                    [button(Box,[Current," ▾"],{open,I,tags},"ep_selected","Choose workspace")];
                _ ->
                    [button(Box,clip(N,6),
                            {use,I,N},tag_class(M),["Workspace ",N]) || {M,N} <- Tags]
            end
    end,
    Limit = min(64,max(0,W div 18)),
    set(Title,[{label,clip(Name,Limit)},{tooltip,Name},{show,Limit>3 andalso Name=/= <<>>},
               {enable,os:find_executable("rofi")=/=false}]),
    B#{monitor=>D,tag_state=>Tags,tag_refs=>Refs}.

tag_class($#) -> "ep_selected";
tag_class($+) -> "ep_selected";
tag_class($!) -> "ep_urgent";
tag_class($%) -> "ep_remote";
tag_class($-) -> "ep_remote";
tag_class($:) -> "ep_occupied";
tag_class(_) -> "ep_empty".

clocks(#{clock:=C,away:=A,pins:=N,clock_width:=CW},#{time:=T,date:=Date},Pins) ->
    Text = case CW of 72 -> T; _ -> [Date,"   ",T] end,
    set(C,{label,bin(Text)}),
    Away = [[clip(City,10)," ",Time] || #{city:=City,time:=Time} <- lists:sublist(Pins,N)],
    set(A,[{show,Away=/=[]},{label,bin(lists:join("    ",Away))}]).

metrics(#{width:=W,cpu:=C,memory:=M,net:=N},[Latest|_]=History) ->
    #{cpu:=Cpu,memory:=Mem,rx:=Rx,tx:=Tx,battery:=Bat} = Latest,
    Graph = if W>=1210 -> ["  ",spark(History)]; true -> [] end,
    Power = if is_number(Bat), W>=1250 -> ["    BAT ",pct(Bat)]; true -> [] end,
    if W>=435 -> set(C,[{label,bin(["CPU ",pct(Cpu),Graph])},
                       {tooltip,bin(["Processor  ",pct(Cpu),"  ·  View system activity"])}]);
       true -> ok end,
    if W>=850 -> set(M,{label,bin(["RAM ",pct(Mem),Power])}); true -> ok end,
    if W>=1110 -> set(N,[{label,bin(["↓ ",rate(Rx)])},
                         {tooltip,bin(["Down ",rate(Rx),"   Up ",rate(Tx)])}]); true -> ok end.

spark(H) ->
    [case V of
        undefined -> 16#b7;
        _ -> 16#2581 + min(7,max(0,round(V*7/100)))
    end || #{cpu:=V} <- lists:reverse(lists:sublist(H,8))].

pct(undefined) -> "—";
pct(N) -> [integer_to_list(round(N)),"%"].
rate(undefined) -> "—";
rate(V) -> [bytes(V),"/s"].
bytes(undefined) -> "—";
bytes(N) -> bytes(N,["B","KiB","MiB","GiB","TiB","PiB"]).
bytes(N,[_|[_|_]=T]) when N>=1024 -> bytes(N/1024,T);
bytes(N,[U|_]) when N>=10; N==0 -> [integer_to_list(round(N))," ",U];
bytes(N,[U|_]) -> [float_to_list(float(N),[{decimals,1}])," ",U].

clip(_,N) when N=<0 -> <<>>;
clip(T,N) ->
    Line = re:replace(bin(T),"[\\x00-\\x1f\\x7f]"," ",[global,{return,binary}]),
    case string:length(Line)>N of
        true -> bin([string:slice(Line,0,N-1),"…"]);
        false -> Line
    end.

%% Native plugs follow the StatusNotifier buttons on the same page.
page(Cap,Len,Count,Requested) ->
    Total = Len+Count,
    Per = case Total>Cap of true -> max(1,Cap-1); false -> Cap end,
    Pages = max(1,(Total+Per-1) div Per),
    Index = Requested rem Pages,
    Start = Index*Per,
    Sni = max(0,min(Per,Len-Start)),
    Skip = max(0,Start-Len),
    X = min(Per-Sni,max(0,Count-Skip)),
    {Index,Pages,Start,Sni,Skip,X}.

tray(#{primary:=false}=B,_,_,_) -> B;
tray(#{tray:=T,xid:=Id,slots:=Slots,capacity:=Cap,clock_width:=CW,
       rect:={X,_,W,H}}=B,Items,Count,Page) ->
    {Index,Pages,Start,Sni,Skip,N} = page(Cap,length(Items),Count,Page),
    Visible = lists:sublist(Items,Start+1,Sni),
    [gtkgs:destroy(R) || R <- Slots],
    ok = gtkgs:set_stylesheet(erm_panel_tray,erm_panel_icons:css(Visible)),
    More = case Pages>1 of
        false -> [];
        true -> [slot(T,"›",next_tray,"ep_more",["Next tray page  ",integer_to_list(Index+1),
                  " / ",integer_to_list(Pages)])]
    end,
    Buttons = [slot(T,erm_panel_icons:label(Item),{activate,Key},
                    ["ep_icon",integer_to_list(Num),case Attention of true -> " ep_attention"; false -> "" end],
                    Title) || {Num,#{id:=Key,title:=Title,attention:=Attention}=Item} <- lists:enumerate(Visible)],
    Pad = case N of
        0 -> [];
        _ -> [widget(frame,T,[{width,N*?SLOT}])]
    end,
    Left = W-CW-N*?SLOT,
    ok = erm_panel_x11:tray(Id,{Left,0,N*?SLOT,H},?SLOT,Skip),
    B#{page=>Index,icons=>Visible,slots=>More++Buttons++Pad,icon_x=>X+Left-Sni*?SLOT}.

slot(Parent,Text,Action,Class,Title) ->
    B = button(Parent,Text,Action,bin(["ep_slot ",Class]),Title),
    set(B,{width,?SLOT}), B.

inside({X,Y,W,H},A,B) -> A>=X andalso A<X+W andalso B>=Y andalso B<Y+H.

hit(#{rect:={X,_,W,_}=Rect,clock_width:=C}=Bar,A,B) ->
    case inside(Rect,A,B) of
        false -> outside;
        true when A>=X+W-C -> clock;
        true ->
            Left = maps:get(icon_x,Bar,0),
            Items = maps:get(icons,Bar),
            case A>=Left andalso A<Left+length(Items)*?SLOT of
                true -> {icon,maps:get(id,lists:nth((A-Left) div ?SLOT+1,Items))};
                false -> bar
            end
    end.

style() ->
    ok = gtkgs:set_stylesheet(erm_panel_style, <<
"window.ep { background: #101823; color: #eff5fc; font: 13px 'DejaVu Sans', sans-serif; }
.ep button { min-height: 0; min-width: 0; border: 0; box-shadow: none; color: #c6d6e9;
  background: transparent; padding: 0 7px; margin: 4px 1px; border-radius: 6px; font-weight: 600; }
.ep button:hover { background-color: #2c4057; color: white; }
.ep button:active { background-color: #364c65; }
.ep button:focus-visible, .ep entry:focus { outline: 2px solid #60e5c4; outline-offset: -2px; }
.ep button:disabled { color: #8094aa; }
.ep .ep_bar { border-bottom: 1px solid #304256; }
.ep button.ep_brand { background: #203345; color: #78efcf; margin: 4px 5px; letter-spacing: 1px; }
.ep .ep_tags button { min-width: 16px; padding: 0 5px; font: bold 12px 'DejaVu Sans'; }
.ep button.ep_selected { color: #0c2628; background: #60e5c4; }
.ep button.ep_occupied { color: #f0f6fc; background: #243347; }
.ep button.ep_empty { color: #889fb7; }
.ep button.ep_urgent { color: white; background: #8e4cae; }
.ep button.ep_remote { color: #8acbff; box-shadow: inset 0 -2px #7cbaff; }
.ep .ep_view scrollbar { opacity: 0; min-height: 0; }
.ep button.ep_title { color: #afc4d8; font-weight: normal; }
.ep button.ep_percent { color: #60e5c4; }
.ep button.ep_ram { color: #c1adff; }
.ep button.ep_net { color: #89cdff; }
.ep button.ep_away { color: #a9bcd4; font-weight: normal; }
.ep button.ep_clock { font-family: monospace; font-size: 13px; padding: 0; margin: 0;
  border-radius: 0; color: #e2effc; background-color: #1c2b3e; }
.ep button.ep_slot { margin: 0; padding: 0; font-size: 12px; }
.ep button.ep_attention { box-shadow: inset 0 -2px #ffc05c; }
.ep button.ep_more { font-size: 19px; color: #60e5c4; }
.ep button.ep_brand:hover, .ep button.ep_clock:hover { background-color: #30465f; }
.ep .ep_sheet { background: #121c29; padding: 14px; border: 1px solid #354960; }
.ep .ep_header { margin-bottom: 10px; }
.ep .ep_h1 { font-size: 17px; font-weight: 700; color: #f1f6ff; }
.ep .ep_meta { color: #a8bed4; font-size: 12px; }
.ep .ep_time { color: #60e5c4; font-weight: bold; }
.ep .ep_card { background: #1c2b3c; border-radius: 9px; padding: 12px 10px; margin-bottom: 10px; }
.ep .ep_zones { font-family: monospace; font-size: 12px; margin-bottom: 5px; }
.ep .ep_legend { margin: 10px 0 6px; font-size: 11px; font-weight: bold; color: #92b0ca; }
.ep .ep_key { color: #dbeafa; font-weight: bold; margin-bottom: 2px; }
.ep .ep_reading { color: #60e5c4; font-size: 14px; font-weight: bold; margin: 4px 0; }
.ep entry { background: #0c141e; color: #eef5fb; border: 1px solid #415771;
  border-radius: 7px; padding: 5px 10px; min-height: 24px; }
.ep .ep_sheet button { margin: 1px; padding: 5px 8px; min-height: 20px; }
.ep .ep_sheet button.ep_close { padding: 1px 6px; margin: 0 0 0 10px; color: #b4c8db; }
.ep .ep_sheet button.ep_menu { background-color: #1c2b3c; }
.ep .ep_sheet button.ep_menu:hover { background-color: #30465f; }
">>).
