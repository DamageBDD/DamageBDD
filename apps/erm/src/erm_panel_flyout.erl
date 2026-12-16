%% A hover preview never takes keyboard focus. Click or use a WM hook to
%% pin it. Only one overlay exists across all displays.
-module(erm_panel_flyout).
-export([open/4, pin/1, close/1, search/3, tick/2, activity/2]).
-import(erm_panel_view,[widget/3, row/2, col/2, label/3, button/5, set/2, bin/1,
                        clip/2, pct/1, rate/1, bytes/1]).
-ifdef(TEST).
-export([geometry/3, zone_text/3]).
-endif.

open(Kind,Bar,Pin,S) ->
    {Title,Size,Content} = spec(Kind,Bar),
    Rect = geometry(Bar,Size,maps:get(edge,maps:get(config,S))),
    Win = erm_panel_view:window(Title,Rect,overlay),
    Sheet = col(maps:get(win,Win),"ep_sheet"),
    Header = row(Sheet,"ep_header"),
    label(Header,Title,"ep_h1"),
    widget(frame,Header,[{hexpand,true}]),
    Meta = label(Header,"","ep_time"),
    button(Header,"×",close,"ep_close","Close  ·  Escape"),
    P = Win#{kind=>Kind,index=>maps:get(index,Bar),pinned=>false,meta=>Meta},
    View = case Kind of
        clock -> clock(Sheet,P,S);
        activity -> stats(Sheet,P,S);
        _ ->
            Menu = scroll(Sheet),
            [item(Menu,Choice) || Choice <- Content],
            P
    end,
    erm_panel_view:show(View),
    case Pin of true -> pin(View); false -> View end.

geometry(#{rect:={X,Y,W,H},monitor:=#{rect:={_,_,_,Height}}},{Side,PW,PH},Edge) ->
    Width = min(PW,W-8),
    Size = min(PH,Height-H-10),
    Left = case Side of
        left -> X+4;
        right -> X+W-Width-4;
        activity -> X+max(4,W-Width-174)
    end,
    Top = case Edge of top -> Y+H; bottom -> Y-Size end,
    {Left,Top,Width,Size}.

spec(clock,_) -> {"World clock",{right,490,566},[]};
spec(activity,_) -> {"System activity",{activity,472,466},[]};
spec(menu,#{width:=W,index:=I}) ->
    Extra = case W<435 of
        true -> [{"System activity",{open,I,activity},true}];
        false -> []
    end,
    menu("ERM",left,Extra++apps());
spec(tags,#{monitor:=#{tags:=Tags,index:=I}}) ->
    menu("Workspaces",left,[{N,{use,I,N},true} || {_,N} <- Tags]);
spec({sni,Key,Rows},_) ->
    menu("Tray menu",right,[{Text,{item,Key,Id},Enabled} ||
                            #{id:=Id,label:=Text,enabled:=Enabled} <- Rows]).

menu(Name,Side,Items) -> {Name,{Side,294,min(580,76+length(Items)*34)},Items}.

apps() ->
    Dir = case code:priv_dir(erm) of
        {error,_} -> filename:absname("apps/erm/priv");
        Priv -> Priv
    end,
    Tool = fun(Name) -> filename:join([Dir,"herbstluftwm","bin",Name]) end,
    Rofi = case os:find_executable("rofi") of
        false -> [];
        _ -> [{"Applications",{spawn,[Tool("app-menu.sh"),os:getenv("TOUCH_MODE","0")]},true}]
    end,
    Commands = case os:find_executable("erm") of
        false -> [];
        Path -> [{Title,{spawn,[Path,Arg]},true} || {Title,Arg} <-
                 [{"ECAI Chat","chat"},{"Voice","voice"},{"Maps","maps"},
                  {"Media","player"},{"ECDJ","dj"},{"Shop","shop"}]]
    end,
    Rofi ++ [{"Terminal",{spawn,[Tool("term.sh"),"--plain"]},true}] ++
        Commands ++ [{"Session…",{spawn,[Tool("session-menu")]},true}].

item(P,{Text,Action,Enabled}) ->
    B = button(P,clip(Text,29),Action,"ep_menu",Text),
    set(B,{enable,Enabled}).

scroll(P) ->
    widget(scrolled,P,[{orient,vertical},{vexpand,true},{hexpand,true},
                       {hscroll,automatic},{vscroll,automatic}]).

pin(#{xid:=X}=P) ->
    ok = erm_panel_x11:focus(X),
    case P of #{entry:=Entry} -> set(Entry,{setfocus,true}); _ -> ok end,
    P#{pinned=>true}.

close(none) -> ok;
close(#{win:=Win,xid:=X,kind:=Kind}) ->
    erm_panel_x11:unfocus(X),
    gtkgs:destroy(Win),
    case Kind of
        activity -> gtkgs:remove_stylesheet(erm_panel_graph);
        _ -> ok
    end.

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
    Lines = [[sun(maps:get(day,R)), "  ",escape(string:pad(clip(maps:get(Key,R),N),N)),
          " <span foreground='#a7bfd7'>",maps:get(offset,R),"  ",maps:get(weekday,R),
          "</span>  <b><span foreground='#75ebce'>",maps:get(time,R),"</span></b>"] || R <- Rows],
    bin(["<span line_height='1.55'>",lists:join("\n",Lines),"</span>"]).

escape(T) ->
    lists:foldl(fun({A,B},V) -> binary:replace(V,A,B,[global]) end,bin(T),
        [{<<"&">>,<<"&amp;">>},{<<"<">>,<<"&lt;">>},{<<">">>,<<"&gt;">>}]).
sun(true) -> "<span foreground='#ffc766'>☀</span>";
sun(false) -> "<span foreground='#b9abff'>☾</span>".

stats(Sheet,P,S) ->
    List = scroll(Sheet),
    Cards = [{cpu,"Processor","ep_cpu"},{memory,"Memory","ep_memory"},
             {network,"Network","ep_network"},{disk,"Storage","ep_disk"}],
    Stack = element(3,maps:get(rect,P))<450,
    Refs = maps:from_list([{K,card(List,T,C,Stack)} || {K,T,C} <- Cards]),
    Footer = label(List,"","ep_meta"),
    activity(P#{cards=>Refs,footer=>Footer},maps:get(history,S)).

card(List,Title,Class,Stack) ->
    Box = col(List,"ep_card"),
    Line = case Stack of true -> col(Box,""); false -> row(Box,"") end,
    Left = col(Line,""),
    label(Left,Title,"ep_key"),
    Value = label(Left,"","ep_reading"),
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
    reading(Cards,memory,["<span foreground='#7cbaff'>",pct(maps:get(memory,M)),"</span>"],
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
    set(V,{markup,bin(Value)}),
    set(D,{label,bin(Detail)}).

duplex(In,R,Out,T) ->
    [In,rate(R),"   <span foreground='#7cbaff'>",Out,rate(T),"</span>"].

load({A,B,C}) ->
    io_lib:format("Load   1 / 5 / 15 min      ~.2f     ~.2f     ~.2f",[float(A),float(B),float(C)]);
load(_) -> "Load unavailable".

uptime(undefined) -> "";
uptime(V) ->
    M = trunc(V/60),
    io_lib:format("Up ~Bd ~Bh ~Bm",[M div 1440,M div 60 rem 24,M rem 60]).
