%% A hover preview never takes keyboard focus. Click or use a WM hook to
%% pin it. Only one overlay exists across all displays.
-module(erm_panel_flyout).
-export([open/4, pin/1, close/1, search/3, tick/2, activity/2, tool/1, windows/2, turn/2, follow/3]).
-import(erm_panel_view,[widget/3, row/2, col/2, label/3, button/5, set/2, bin/1,
                        clip/2, pct/1, rate/1, bytes/1]).
-ifdef(TEST).
-export([geometry/3, zone_text/3, window_page/3, phone_apps/1, spec/2, phone_window/1]).
-endif.

open(Kind,Bar,Pin,S) ->
    {Title,Size,Content} = case Kind of
        kdeconnect -> erm_panel_devices:spec(Bar,maps:get(kdeconnect,S));
        _ -> spec(Kind,Bar)
    end,
    Edge = maps:get(edge,maps:get(config,S)),
    Rect = geometry(Bar,Size,Edge),
    Win = erm_panel_view:window(Title,Rect,overlay),
    Touch = maps:get(phone,Bar,false) andalso
        (Kind =:= wifi orelse Kind =:= windows orelse Kind =:= menu orelse Kind =:= tags orelse is_tuple(Kind)),
    Sheet = col(maps:get(win,Win),if
        Touch, element(3,Rect)<440 -> "ep_sheet ep_touch ep_narrow";
        Touch -> "ep_sheet ep_touch";
        true -> "ep_sheet"
    end),
    Header = row(Sheet,"ep_header"),
    label(Header,Title,"ep_h1"),
    widget(frame,Header,[{hexpand,true}]),
    Meta = label(Header,"","ep_time"),
    button(Header,"×",close,"ep_close","Close  ·  Escape"),
    P = Win#{kind=>Kind,index=>maps:get(index,Bar),pinned=>false,meta=>Meta},
    View = case Kind of
        clock -> clock(Sheet,P,S);
        activity -> stats(Sheet,P);
        wifi -> erm_panel_wifi_ui:open(Sheet,P,maps:get(wifi,S,#{state=>loading,rows=>[]}));
        kdeconnect -> erm_panel_devices:open(Sheet,P,maps:get(kdeconnect,S));
        windows ->
            %% Retain the anchor, not a stale copy of the desktop or tray.
            Pos = maps:with([rect,anchor,phone],Bar),
            Monitor = maps:with([rect],maps:get(monitor,Bar)),
            window_list(Sheet,P#{placement=>Pos#{monitor=>Monitor},edge=>Edge},Content);
        _ ->
            Menu = scroll(Sheet,Touch),
            [item(Menu,Choice,Touch) || Choice <- Content],
            P
    end,
    erm_panel_view:show(View),
    case Pin of true -> pin(View); false -> View end.

available(#{rect:={_,_,W,H},monitor:=#{rect:={_,_,_,Height}}}) ->
    {max(1,W-8),max(1,Height-H-10)}.

geometry(#{rect:={X,Y,W,H}}=Bar,{Side,PW,PH},Edge) ->
    {MaxW,MaxH} = available(Bar),
    Width = min(PW,MaxW),
    Size = min(PH,MaxH),
    Default = case Side of
        left -> X+4;
        right -> X+W-Width-4;
        activity -> X+max(4,W-Width-174)
    end,
    %% Keep the preview directly reachable from the pointer, including
    %% the world clocks when there is a full tray on a wide monitor.
    Anchor = maps:get(anchor,Bar,Default+Width div 2),
    Left = max(X+4,min(X+W-Width-4,Anchor-Width div 2)),
    Top = case Edge of top -> Y+H; bottom -> Y-Size end,
    {Left,Top,Width,Size}.

%% A single preview can span several adjacent buttons. Moving from CPU
%% to network (or city to local time) should still allow a straight path
%% into the dropdown, without recreating it or resetting its scroll.
follow(#{rect:={Left,Y,W,H},xid:=Id}=P,#{rect:={Start,_,Width,_}},X)
  when X<Left; X>=Left+W ->
    case max(Start+4,min(Start+Width-W-4,X-W div 2)) of
        Left -> P;
        New ->
            Rect = {New,Y,W,H},
            ok = erm_panel_x11:move_resize(Id,Rect),
            case P of
                #{placement:=Pos} -> P#{rect=>Rect,placement=>Pos#{anchor=>X}};
                _ -> P#{rect=>Rect}
            end
    end;
follow(P,_,_) -> P.

spec(clock,_) -> {"World clock",{right,490,566},[]};
spec(activity,_) -> {"System activity",{activity,472,466},[]};
spec(wifi,#{phone:=true}) -> {"Wi-Fi",{right,680,1080},[]};
spec(wifi,_) -> {"Wi-Fi",{right,430,570},[]};
spec(windows,#{monitor:=D}=Bar) ->
    {Tag,Rows} = window_groups(D),
    #{width:=W,height:=H} = Layout = window_plan(Bar,Rows),
    {"Windows",{left,W,H},{Tag,Rows,Layout}};
spec(menu,#{phone:=true,index:=I}=Bar) ->
    Apps = phone_apps(os:getenv("ERM_DESKTOP_RELEASE","/opt/erm-user")),
    Devices = [{"KDE Connect",{open,I,kdeconnect},true} || maps:get(device_width,Bar)=:=0],
    Tags = [{"Workspaces",{open,I,tags},true} || maps:get(tag_budget,Bar)<72],
    menu("ECAI",left,Apps++Tags++Devices,Bar);
spec(menu,#{width:=W,index:=I}=Bar) ->
    Extra = case W<435 of
        true -> [{"System activity",{open,I,activity},true}];
        false -> []
    end,
    Devices = [{"KDE Connect",{open,I,kdeconnect},true} || maps:get(device_width,Bar)=:=0],
    menu("ECAI",left,Extra++Devices++apps(),Bar);
spec(tags,#{monitor:=#{tags:=Tags,index:=I}}=Bar) ->
    menu("Workspaces",left,[{N,{use,I,N},true} || {_,N} <- Tags],Bar);
spec({sni,Key,Rows},Bar) ->
    menu("Tray menu",right,[{Text,{item,Key,Id},Enabled} ||
                            #{id:=Id,label:=Text,enabled:=Enabled} <- Rows],Bar).

menu(Name,Side,Items,#{phone:=true}) -> {Name,{Side,520,124+length(Items)*96},Items};
menu(Name,Side,Items,_) -> {Name,{Side,294,min(580,76+length(Items)*34)},Items}.

window_plan(#{phone:=true}=Bar,Rows) ->
    #{height:=H,per:=Per} = Layout = erm_window_layout:plan(phone_panel,available(Bar),Rows),
    %% A single page has no pager. Don't leave its space below the list.
    Height = case Rows of
        [] -> min(H,200);
        _ when length(Rows)>Per -> H;
        _ -> min(H,erm_window_layout:preferred_height(phone_panel,Rows)-80)
    end,
    Layout#{phone=>true,height=>Height};
window_plan(Bar,Rows) -> erm_window_layout:plan(panel,available(Bar),Rows).

tool(Name) ->
    Dir = case code:priv_dir(erm) of
        {error,_} -> filename:absname("apps/erm/priv");
        Priv -> Priv
    end,
    filename:join([Dir,"herbstluftwm","bin",Name]).

%% Use the bundled phone client and the native app picker. The desktop's
%% optional helpers are not part of the phone package.
phone_apps(Root) ->
    Client = filename:join(Root,"erm-phone"),
    Desktop = filename:join([Root,"bin","erm-desktop"]),
    [{Title,{spawn,[Client,"open",Page]},true} || {Title,Page} <-
        [{"ECAI Launcher","home"},{"DamageBDD dashboard","dashboard"},{"ECAI Chat","chat"}]] ++
    [{"System apps",{spawn,[Desktop,"menu","apps"]},true}].

apps() ->
    Menus = [{Label,{spawn,[tool("erm-menu"),"launch",Mode]},true} ||
        {Label,Mode} <- [{"Applications","apps"},{"Clipboard","clipmenu"},{"Passwords","passmenu"}]],
    Commands = case os:find_executable("erm") of
        false -> [];
        Path -> [{Title,{spawn,[Path,Arg]},true} || {Title,Arg} <-
                 [{"ECAI Chat","chat"},{"ECAI Robotics Lab","robotics"},
                  {"Voice","voice"},{"Maps","maps"},
                  {"Media","player"},{"ECDJ","dj"},{"Gym","gym"},{"Shop","shop"},
                  {"Theme & Appearance","appearance"}]]
    end,
    Menus ++ [{"Terminal",{spawn,[tool("term.sh"),"--plain"]},true}] ++
        Commands ++ [{"Session…",{spawn,[tool("session-menu")]},true}].

item(P,{Text,Action,Enabled},true) ->
    Icon = case Action of
        {spawn,[_,"open","home"]} -> "go-home-symbolic";
        {spawn,[_,"open","dashboard"]} -> "view-grid-symbolic";
        {spawn,[_,"open","chat"]} -> "chat-message-new-symbolic";
        {spawn,[_,"menu","apps"]} -> "view-app-grid-symbolic";
        {open,_,kdeconnect} -> "phone-symbolic";
        {open,_,tags} -> "view-paged-symbolic";
        {use,_,_} -> "focus-windows-symbolic";
        _ -> "go-next-symbolic"
    end,
    widget(button,P,[{class,"ep_menu ep_choice"},{data,Action},{enable,Enabled},{hexpand,true},
        {icon_position,start},{icon_name,Icon},{icon_size,40},
        {label,clip(Text,128)},{accessible_label,bin(Text)}]);
item(P,{Text,Action,Enabled},false) ->
    B = button(P,clip(Text,29),Action,"ep_menu",Text),
    set(B,{enable,Enabled}).

scroll(P) -> scroll(P,false).
scroll(P,Touch) ->
    Horizontal = case Touch of true -> never; false -> automatic end,
    widget(scrolled,P,[{orient,vertical},{vexpand,true},{hexpand,true},
                       {hscroll,Horizontal},{vscroll,automatic}]).

pin(#{xid:=X}=P) ->
    ok = erm_panel_x11:focus(X),
    case P of #{entry:=Entry} -> set(Entry,{setfocus,true}); _ -> ok end,
    P#{pinned=>true}.

close(none) -> ok;
close(#{win:=Win,xid:=X,kind:=Kind}=P) ->
    case Kind of wifi -> erm_panel_wifi_ui:clear(P); _ -> ok end,
    erm_panel_x11:unfocus(X),
    gtkgs:destroy(Win),
    case Kind of
        activity -> gtkgs:remove_stylesheet(erm_panel_graph);
        _ -> ok
    end.

%% Only construct one page of buttons, even on desktops with hundreds of
%% clients. Each target carries its XID, never a row number or a title.
window_list(Sheet,P,{Tag,Rows,#{per:=Per}=Layout}) ->
    Body = scroll(Sheet,maps:get(phone,Layout,false)),
    Empty = label(Body,"No open windows","ep_meta"),
    Footer = row(Sheet,"ep_win_footer"),
    Find = case element(3,maps:get(rect,P)) < 410 of
        true -> "Search…";
        false -> "Search windows and tabs"
    end,
    case maps:get(placement,P) of
        #{phone:=true} -> ok;
        _ -> button(Footer,Find,windows,"ep_find","Open the full picker")
    end,
    widget(frame,Footer,[{hexpand,true}]),
    Prev = button(Footer,"‹",{turn,-1},"ep_menu","Previous page"),
    Num = label(Footer,"","ep_meta"),
    Next = button(Footer,"›",{turn,1},"ep_menu","Next page"),
    draw_page(P#{body=>Body,empty=>Empty,nav=>{Prev,Num,Next},per=>Per,
                  current_tag=>Tag,layout=>Layout,grid=>none,window_rows=>[]},Rows,1).

turn(#{kind:=windows,win_page:=Page,entries:=Rows}=P,Delta) ->
    draw_page(P,Rows,Page+Delta);
turn(P,_) -> P.

window_groups(#{tags:=Tags}=D) ->
    Tag = erm_panel_view:current_tag(Tags),
    {Tag,erm_window_layout:group(Tag,maps:get(windows,D,[]))}.

%% A preview on another monitor leaves keyboard focus where it was. Its
%% own visible workspace determines which windows go above the divider.
windows(#{kind:=windows,index:=I}=P,Ds) ->
    case lists:search(fun(#{index:=Index}) -> Index =:= I end,Ds) of
        {value,D} -> update_windows(P,window_groups(D));
        false -> P
    end;
windows(P,_) -> P.

update_windows(#{entries:=Rows,current_tag:=Tag}=P,{Tag,Rows}) -> P;
update_windows(#{win_page:=Page,placement:=Bar,edge:=Edge,rect:=Old,current_tag:=Previous,
                 win:=Win,xid:=Id,per:=OldPer}=P,{Tag,Rows}) ->
    #{width:=W,height:=H,per:=Per} = Layout = window_plan(Bar,Rows),
    Rect = geometry(Bar,{left,W,H},Edge),
    case Rect of
        Old -> ok;
        _ ->
            set(Win,[{width,W},{height,H}]),
            ok = erm_panel_x11:move_resize(Id,Rect)
    end,
    First = case Tag of Previous -> (Page-1)*OldPer; _ -> 0 end,
    draw_page(P#{rect=>Rect,per=>Per,layout=>Layout,current_tag=>Tag},Rows,1+First div Per).

window_page(Rows,Per,Requested) ->
    Pages = max(1,(length(Rows)+Per-1) div Per),
    Page = max(1,min(Pages,Requested)),
    {Page,Pages,lists:sublist(Rows,1+(Page-1)*Per,Per)}.

draw_page(#{body:=Body,per:=Per,meta:=Meta,empty:=Empty,window_rows:=Old,
            nav:={Prev,Num,Next},layout:=Layout,grid:=Grid}=P,Rows,Requested) ->
    {Page,Pages,Visible} = window_page(Rows,Per,Requested),
    N = length(Rows),
    set(Meta,{label,bin([integer_to_list(N)," open"])}),
    set(Empty,{show,Rows=:=[]}),
    set(Prev,[{show,Pages>1},{enable,Page>1}]),
    set(Next,[{show,Pages>1},{enable,Page<Pages}]),
    set(Num,[{show,Pages>1},{label,bin(io_lib:format("  ~B / ~B  ",[Page,Pages]))}]),
    %% Retain the pressed widget when only a title changes. Never bind a
    %% different XID to a button that might still be under a mouse press.
    Shape = maps:with([columns,rows,grouped],Layout),
    Same = [I || #{item:=#{id:=I}} <- Old] =:= [I || #{id:=I} <- Visible],
    {NewGrid,Refs,Previous} = case Same andalso maps:get(shape,P,none) =:= Shape of
        true ->
            {Grid,lists:zipwith(fun(R,I) -> paint_window(R,I,Layout) end,Old,Visible),
             maps:get(divider,P,none)};
        false ->
            case Grid of
                none -> [gtkgs:destroy(Ref) || #{row:=R,divider:=D} <- Old,Ref <- [R,D],Ref =/= none];
                Box -> gtkgs:destroy(Box)
            end,
            {Root,Parents} = erm_window_layout:containers(Body,Layout),
            {Root,[window_row(B,I,Layout) || {B,I} <- lists:zip(Parents,Visible,trim)],none}
    end,
    Divider = erm_window_layout:show_divider(Visible,Refs,Previous),
    P#{window_rows=>Refs,entries=>Rows,win_page=>Page,grid=>NewGrid,shape=>Shape,divider=>Divider}.

%% Use one accessible touch target per window. Both lines ellipsize at the
%% available width and the XID stays bound while titles or focus change.
window_row(Body,#{id:=Id}=Item,#{phone:=true}=Layout) ->
    Divider = erm_window_layout:divider(Body,Layout),
    Fields = phone_window(Item),
    Title = widget(button,Body,[{data,{jump,Id}},{hexpand,true}|Fields]),
    #{row=>Title,divider=>Divider,name=>Title,item=>Item,fields=>Fields};
window_row(Body,#{id:=Id}=Item,Layout) ->
    {Class,Name,Info} = Fields = window_fields(Item,Layout),
    Divider = erm_window_layout:divider(Body,Layout),
    Row = row(Body,Class),
    Action = {jump,Id},
    Title = widget(button,Row,[{class,"ep_name"},{data,Action}|Name]),
    widget(button,Row,[{class,"ep_gap"},{hexpand,true},{data,Action},
                       {accessible_label,"Activate window"}]),
    Detail = widget(button,Row,[{class,"ep_detail"},{data,Action}|Info]),
    #{row=>Row,divider=>Divider,name=>Title,detail=>Detail,item=>Item,fields=>Fields}.

phone_window(#{title:=Title,app:=App,tag:=Tag,focused:=Focus}) ->
    Class = case Focus of true -> "ep_win ep_current"; false -> "ep_win" end,
    Detail = case string:lowercase(App) of
        <<"erm_",_/binary>> -> ["Workspace ",clip(Tag,40)];
        <<>> -> ["Workspace ",clip(Tag,40)];
        _ -> [clip(App,80),"  ·  ",clip(Tag,40)]
    end,
    Text = bin([clip(Title,512),"\n",Detail]),
    [{classes,Class},{icon_position,start},{icon_size,44},
     {icon_name,erm_launcher_catalog:window_icon(App)},
     {label,Text},{tooltip,Title},{accessible_label,Text}].

paint_window(#{row:=Row,fields:=Before}=R,Item,#{phone:=true}) ->
    Fields = phone_window(Item),
    case Fields of Before -> ok; _ -> set(Row,Fields) end,
    R#{item=>Item,fields=>Fields};
paint_window(#{row:=Row,name:=Title,detail:=Detail,fields:={Before,OldName,OldInfo}}=R,Item,Layout) ->
    {Class,Name,Info} = Fields = window_fields(Item,Layout),
    case Class of Before -> ok; _ -> set(Row,{classes,Class}) end,
    case Name of OldName -> ok; _ -> set(Title,Name) end,
    case Info of OldInfo -> ok; _ -> set(Detail,Info) end,
    R#{item=>Item,fields=>Fields}.

window_fields(#{title:=Title,app:=App,tag:=Tag,focused:=Focus}=Item,Layout) ->
    {Name,Info} = erm_window_layout:fields(Item,Layout),
    Base = case Focus of true -> "ep_win ep_current"; false -> "ep_win" end,
    Class = case Layout of #{roomy:=true} -> Base ++ " ep_roomy"; _ -> Base end,
    Hint = bin([App," on ",Tag]),
    {Class,[{label,Name},{tooltip,Title},{accessible_label,Title}],
           [{label,Info},{tooltip,Hint},{accessible_label,Hint}]}.

clock(Sheet,P,#{pins:=Pins}=S) ->
    Starred = col(Sheet,"ep_card"),
    PinLabel = label(Starred,"","ep_zones"),
    set(Starred,{show,Pins=/=[]}),
    Entry = widget(entry,Sheet,[{change_events,true},{data,search},{width_chars,12},
        {placeholder,"Search city, region or UTC offset"},{accessible_label,"Search time zones"}]),
    Count = label(Sheet,"","ep_legend"),
    Scroll = scroll(Sheet),
    tick(P#{entry=>Entry,pin_label=>PinLabel,count=>Count,scroll=>Scroll,
            rows=>[],query=><<>>,width=>element(3,maps:get(rect,P))},S).

tick(#{kind:=clock,meta:=Meta,pin_label:=Label,width:=Width}=P,
     #{local:=#{time:=T},pins:=Pins}=S) ->
    set(Meta,{label,T}),
    set(Label,{markup,zone_text(Pins,city,Width)}),
    zones(P,S);
tick(P,_) -> P.

search(#{kind:=clock,scroll:=Scroll}=P,Text,S) ->
    set(Scroll,{scroll_y,0}),
    zones(P#{query=>Text},S);
search(P,_,_) -> P.

zones(#{query:=Query,count:=Count,scroll:=Scroll,rows:=Old,width:=W}=P,
      #{db:=Db,now:=Time}) ->
    Rows = erm_panel_clock:rows(Db,Time,Query),
    Heading = case Query of <<>> -> "ALL TIME ZONES"; _ -> "RESULTS" end,
    set(Count,{label,bin([Heading,"     ",integer_to_list(length(Rows))])}),
    %% Split into bounded Pango blocks to keep scrolling native and preserve
    %% the current scroll position when the minute changes.
    Blocks = case Rows of
        [] -> [<<"No matching time zones">>];
        _ -> [zone_text(Chunk,zone,W) || Chunk <- chunks(Rows)]
    end,
    Refs = blocks(Scroll,Old,Blocks),
    P#{rows=>Refs}.

chunks([]) -> [];
chunks(Rows) ->
    {Part,Rest} = lists:split(min(20,length(Rows)),Rows),
    [Part|chunks(Rest)].

blocks(_,Old,[]) -> [gtkgs:destroy(R) || R <- Old], [];
blocks(P,[],[Text|Rest]) ->
    L = label(P,"","ep_zones"),
    blocks(P,[L],[Text|Rest]);
blocks(P,[L|Tail],[Text|Rest]) ->
    set(L,{markup,Text}),
    [L|blocks(P,Tail,Rest)].

zone_text(Rows,Key,W) ->
    N = min(33,max(12,(W-55) div 8-22)),
    %% Inline colours would outlive a change of the shared stylesheet.
    Lines = [[sun(maps:get(day,R)), "  ",escape(string:pad(clip(maps:get(Key,R),N),N)),
          " ",maps:get(offset,R),"  ",maps:get(weekday,R),
          "  <b>",maps:get(time,R),"</b>"] || R <- Rows],
    bin(["<span line_height='1.55'>",lists:join("\n",Lines),"</span>"]).

escape(T) ->
    lists:foldl(fun({A,B},V) -> binary:replace(V,A,B,[global]) end,bin(T),
        [{<<"&">>,<<"&amp;">>},{<<"<">>,<<"&lt;">>},{<<">">>,<<"&gt;">>}]).
sun(true) -> "☀";
sun(false) -> "☾".

stats(Sheet,P) ->
    List = scroll(Sheet),
    Cards = [{cpu,"Processor","ep_cpu"},{memory,"Memory","ep_memory"},
             {network,"Network","ep_network"},{disk,"Storage","ep_disk"}],
    Stack = element(3,maps:get(rect,P))<450,
    Refs = maps:from_list([{K,card(List,T,C,Stack)} || {K,T,C} <- Cards]),
    Footer = label(List,"","ep_meta"),
    P#{cards=>Refs,footer=>Footer}.

card(List,Title,Class,Stack) ->
    Box = col(List,"ep_card"),
    Line = case Stack of true -> col(Box,""); false -> row(Box,"") end,
    Left = col(Line,""),
    label(Left,Title,"ep_key"),
    Value = label(Left,"",case Class of
        "ep_memory" -> "ep_reading ep_reading_alt";
        _ -> "ep_reading"
    end),
    widget(frame,Line,[{hexpand,true}]),
    widget(frame,Line,[{width,160},{height,38},{valign,center},{class,Class}]),
    Detail = label(Box,"","ep_meta"),
    {Value,Detail}.

activity(#{kind:=activity,cards:=Cards,footer:=Footer,meta:=Meta}=P,[M|_]=History) ->
    ok = gtkgs:set_stylesheet(erm_panel_graph,erm_panel_graph:css(History)),
    set(Meta,{label,bin(uptime(maps:get(uptime,M)))}),
    Temp = case maps:get(temperature,M) of
        undefined -> [];
        V -> ["   ",integer_to_list(round(V))," °C"]
    end,
    reading(Cards,cpu,[pct(maps:get(cpu,M)),Temp],load(maps:get(load,M))),
    reading(Cards,memory,pct(maps:get(memory,M)),
            [bytes(maps:get(mem_available,M))," available of ",bytes(maps:get(mem_total,M))]),
    reading(Cards,network,duplex("↓ ",maps:get(rx,M),"↑ ",maps:get(tx,M)),
            clip(lists:join(", ",maps:get(interfaces,M)),45)),
    reading(Cards,disk,duplex("R ",maps:get(read,M),"W ",maps:get(write,M)),
            ["Root  ",pct(maps:get(disk,M))," used   ·   ",bytes(maps:get(disk_free,M)),
             " free of ",bytes(maps:get(disk_total,M))]),
    Battery = case maps:get(battery,M) of
        undefined -> [];
        B -> ["    ·    Battery ",pct(B),"  ",case maps:get(battery_status,M) of undefined -> ""; Status -> Status end]
    end,
    set(Footer,{label,bin(["Last ",integer_to_list(length(History))," samples",Battery])}),
    P;
activity(P,_) -> P.

reading(Cards,Key,Value,Detail) ->
    {V,D} = maps:get(Key,Cards),
    set(V,{label,bin(Value)}),
    set(D,{label,bin(Detail)}).

duplex(In,R,Out,T) ->
    [In,rate(R),"   ",Out,rate(T)].

load({A,B,C}) ->
    io_lib:format("Load   1 / 5 / 15 min      ~.2f     ~.2f     ~.2f",[float(A),float(B),float(C)]);
load(_) -> "Load unavailable".

uptime(undefined) -> "";
uptime(V) ->
    M = trunc(V/60),
    io_lib:format("Up ~Bd ~Bh ~Bm",[M div 1440,M div 60 rem 24,M rem 60]).
