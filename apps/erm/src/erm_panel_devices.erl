%% GTKGS widgets owned by erm_panel. Only the displayed page has live buttons.
-module(erm_panel_devices).
-export([width/1, button/3, update/2, spec/2, open/3, refresh/2, turn/2]).
-import(erm_panel_view,[widget/3,row/2,col/2,button/5,label/3,set/2,bin/1,clip/2]).
-ifdef(TEST).
-export([caption/2, page/3]).
-endif.

width(W) when W>=660 -> 100;
width(W) when W>=360 -> 60;
width(_) -> 0.

button(Root,I,W) ->
    widget(button,Root,[{data,{open,I,kdeconnect}},{class,"ep_devices"},
        {show,W>0},{width,W},{accessible_label,"KDE Connect"}]).

update(#{device_button:=Ref,device_width:=W}=B,View) ->
    {Text,Hint0} = caption(W,View),
    {Class,Hint} = case View of
        #{alert:=true,notice:=Why} -> {"ep_devices ep_attention",bin([Hint0,". ",Why])};
        _ -> {"ep_devices",Hint0}
    end,
    case B of
        #{device_hint:=Hint} -> B;
        _ ->
            set(Ref,[{label,Text},{accessible_label,Hint},{classes,Class}]),
            B#{device_hint=>Hint}
    end.

caption(W,#{state:=ready,connected:=C,available:=A}) ->
    Prefix = if W>=100 -> "KDE  "; C>99; A>99 -> ""; true -> "⇄ " end,
    Sep = if W>=100 -> " · "; true -> "·" end,
    {bin([Prefix,short(C),Sep,short(A)]),
     bin(io_lib:format("KDE Connect, ~B connected, ~B available to pair",[C,A]))};
caption(W,#{state:=State}) ->
    Mark = case State of loading -> "…"; _ -> "—" end,
    {bin([if W>=100 -> "KDE  "; true -> "⇄ " end,Mark]),bin(["KDE Connect, ",message(State)])}.

short(N) when N>99 -> "99+";
short(N) -> integer_to_list(N).

message(loading) -> "Looking for devices…";
message(offline) -> "KDE Connect is not running";
message(error) -> "Could not read devices";
message(ready) -> "No reachable devices".

spec(#{width:=Width},#{devices:=Rows}) ->
    W = min(Width-8,514),
    Height = case Rows of
        [] -> 212;
        _ -> 181 + min(6,length(Rows))*row_height(W)
    end,
    {"KDE Connect",{activity,514,Height},[]}.

row_height(W) when W<440 -> 72;
row_height(_) -> 46.

open(Sheet,#{rect:={_,_,W,H}}=P,View) ->
    Body = widget(scrolled,Sheet,[{orient,vertical},{vexpand,true},{hexpand,true},
                                  {hscroll,automatic},{vscroll,automatic}]),
    Status = label(Sheet,"","ep_meta"),
    Footer = row(Sheet,"ep_win_footer"),
    Refresh = button(Footer,"Refresh",{kdeconnect,refresh},"ep_find","Discover nearby devices"),
    case os:find_executable("kdeconnect-app") of
        false -> ok;
        Path -> button(Footer,"Manage",{spawn,[Path]},"ep_menu","Open KDE Connect")
    end,
    widget(frame,Footer,[{hexpand,true}]),
    Prev = button(Footer,"‹",{device_page,-1},"ep_menu","Previous devices"),
    Num = label(Footer,"","ep_meta"),
    Next = button(Footer,"›",{device_page,1},"ep_menu","Next devices"),
    refresh(P#{device_body=>Body,device_status=>Status,refresh_button=>Refresh,
               device_nav=>{Prev,Num,Next},device_page=>1,device_per=>max(1,(H-181) div row_height(W))},View).

refresh(#{kind:=kdeconnect,device_status:=Status,device_page:=Page}=P,View) ->
    Notice = maps:get(notice,View,<<>>),
    set(Status,[{label,clip(Notice,max(26,(element(3,maps:get(rect,P))-40) div 7))},{tooltip,Notice}]),
    case P of
        #{device_view:=Old} when map_get(version,Old)=:=map_get(version,View),
                                 map_get(state,Old)=:=map_get(state,View) -> P;
        _ -> draw(P#{device_view=>View},Page)
    end;
refresh(P,_) -> P.

turn(#{kind:=kdeconnect,device_page:=Page}=P,Delta) -> draw(P,Page+Delta);
turn(P,_) -> P.

page(Rows,Per,Want) ->
    Pages = max(1,(length(Rows)+Per-1) div Per),
    Page = max(1,min(Want,Pages)),
    {Page,Pages,lists:sublist(Rows,1+(Page-1)*Per,Per)}.

draw(#{device_body:=Body,device_per:=Per,meta:=Meta,refresh_button:=Refresh,rect:={_,_,W,_},
       device_nav:={Prev,Num,Next},device_view:=#{devices:=Rows,version:=V,state:=State}=View}=P,Want) ->
    {Page,Pages,Visible} = page(Rows,Per,Want),
    set(Refresh,{label,case State of offline -> <<"Start">>; _ -> <<"Refresh">> end}),
    set(Meta,{label,case State of
        ready when W>=440 -> bin(io_lib:format("~B connected   ·   ~B available",
                                              [maps:get(connected,View),maps:get(available,View)]));
        ready -> bin(io_lib:format("~B · ~B",[maps:get(connected,View),maps:get(available,View)]));
        _ -> <<>>
    end}),
    set(Prev,[{show,Pages>1},{enable,Page>1}]),
    set(Next,[{show,Pages>1},{enable,Page<Pages}]),
    set(Num,[{show,Pages>1},{label,bin(io_lib:format(" ~B/~B ",[Page,Pages]))}]),
    case P of #{device_list:=Old} -> gtkgs:destroy(Old); _ -> ok end,
    Box = col(Body,""),
    case Visible of
        [] ->
            label(Box,message(State),"ep_key"),
            case State of
                ready -> label(Box,"Open KDE Connect on the other device.","ep_meta");
                offline -> label(Box,"Start kdeconnectd in this session.","ep_meta");
                _ -> ok
            end;
        _ ->
            group(Box,Visible,connected,"CONNECTED",V,W),
            group(Box,Visible,available,"AVAILABLE TO PAIR",V,W)
    end,
    P#{device_page=>Page,device_list=>Box,visible_devices=>Visible}.

group(Box,Rows,Kind,Title,V,W) ->
    case [D || #{status:=K}=D <- Rows,K=:=Kind] of
        [] -> ok;
        Selected ->
            label(Box,Title,"ep_legend"),
            [device(Box,D,V,W) || D <- Selected]
    end.

device(Box,#{name:=Name,id:=Id,status:=Kind}=Dev,V,W) ->
    Narrow = W<440,
    Frame = case Narrow of true -> col(Box,"ep_peer"); false -> row(Box,"ep_peer") end,
    Max = case {Kind,Narrow} of
        {connected,false} -> (W-309) div 10;
        _ -> (W-135) div 10
    end,
    Display = erm_panel_kdeconnect:display_name(Dev,max(9,Max)),
    Title = label(Frame,Display,"ep_key"),
    set(Title,[{hexpand,true},{tooltip,bin([Name,"  ·  ",Id])}]),
    Actions = case Narrow of true -> row(Frame,""); false -> Frame end,
    Choices = case Kind of
        connected -> [{"Ping",ping},{"Send clipboard",clipboard},{"Send file…",file}];
        available -> [{"Pair",pair}]
    end,
    [button(Actions,Text,{kdeconnect,V,{Action,Id}},"ep_menu",bin([Text,"  ·  ",Display]))
     || {Text,Action} <- Choices].
