%% One responsive dock per monitor. GTKGS owns widgets and accessibility,
%% the X connection supplies the desktop hints before the first map.
-module(erm_panel_view).
-export([style/2, open/3, update/2, metrics/2, clocks/3, wifi/2, keyboard/2, tray/4, hit/3, measure/2,
         window/3, show/1, widget/3, row/2, col/2, button/5, label/3, set/2,
         bin/1, clip/2, pct/1, rate/1, bytes/1, inside/3, current_tag/1, count_anchor/1]).
-ifdef(TEST).
-export([layout/1, layout/2, page/4, spark/1, tag_slots/2, tag_patch/3, tag_classes/1, stylesheet/1]).
-export([wifi_button/3, wifi_options/2, keyboard_buttons/2, keyboard_options/1]).
layout(W) -> layout(W,false).
-endif.

-define(SLOT, 26).
-define(MIN_TAG_WIDTH, 29).

bin(Text) -> unicode:characters_to_binary(Text).
widget(Type,Parent,Opts) ->
    {gtkgs_ref,_,_} = gtkgs:create(Type, Parent, Opts).
row(P,C) -> widget(frame,P,[{orient,horizontal},{class,C}]).
col(P,C) -> widget(frame,P,[{orient,vertical},{class,C}]).
button(P,Text,Data,C,Hint) ->
    widget(button,P,[{class,C}|button_content(Text,Data,Hint)]).
button_content(Text,Data,Hint) ->
    Tip = bin(Hint),
    [{label,bin(Text)},{data,Data},{tooltip,Tip},{accessible_label,Tip}].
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
layout(W,true) ->
    %% The panel renderer uses root pixels. On portrait phones reserve two
    %% tray slots (next page + one icon), Wi-Fi, battery and time before titles.
    {Brand,Count,Meter,Clock,Slot,Wifi} = if
        W>=640 -> {80,88,168,96,72,56};
        W>=480 -> {56,64,108,72,48,48};
        W>=400 -> {48,54,108,62,40,44};
        W>=360 -> {48,48,84,56,40,44};
        true   -> {40,44,84,56,32,32}
    end,
    Capacity = if W>=1200 -> 4; W>=800 -> 3; true -> 2 end,
    Device = if W>=960 -> erm_panel_devices:width(W); true -> 0 end,
    Ram = if W>=850 -> 96; true -> 0 end,
    Net = if W>=1110 -> 136; true -> 0 end,
    %% At phone widths put the two buttons below the battery reading in
    %% the same column. This preserves both tray slots even at 320 pixels.
    Keys = if W>=1250 -> 112; true -> 0 end,
    Budget = max(0,W-Brand-Count-Meter-Clock-Slot*Capacity-Device-Wifi-Keys-Ram-Net-44),
    #{width=>W,phone=>true,clock_width=>Clock,capacity=>Capacity,slot_width=>Slot,
      pins=>0,device_width=>Device,wifi_width=>Wifi,keyboard_width=>Keys,brand_width=>Brand,count_width=>Count,
      tag_budget=>Budget,meter_width=>Meter,ram_width=>Ram,net_width=>Net};
layout(W,false) ->
    Clock = if W>=850 -> 174; W>=340 -> 72; true -> 56 end,
    Capacity = if W>=1650 -> 9; W>=1350 -> 7; W>=1050 -> 6; W>=760 -> 5;
                  W>=500 -> 4; W>=360 -> 2; true -> 1 end,
    Pins = if W>=1780 -> 2; W>=1450 -> 1; true -> 0 end,
    Meter = if W>=1210 -> 176; W>=435 -> 88; true -> 0 end,
    Ram = if W>=1250 -> 182; W>=850 -> 96; true -> 0 end,
    Net = if W>=1110 -> 136; true -> 0 end,
    Brand = if W>=660 -> 76; true -> 36 end,
    Count = if W>=660 -> 64; true -> 48 end,
    Wifi = if W>=760 -> 44; true -> 36 end,
    Keys = if W>=600 -> 88; W>=360 -> 64; true -> 56 end,
    Free = W-Keys-Wifi-Clock-max(2,Capacity)*?SLOT-Pins*148-Meter-Ram-Net-Brand-Count,
    %% Preserve the workspace selector. On very narrow desktops KDE
    %% Connect remains in the application menu, as on compact phones.
    DeviceWidth = case erm_panel_devices:width(W) of
        Needed when Free>=Needed+36 -> Needed;
        _ when Free>=96 -> erm_panel_devices:width(360);
        _ -> 0
    end,
    Budget = max(0,Free-DeviceWidth-44),
    #{width=>W,phone=>false,clock_width=>Clock,capacity=>Capacity,pins=>Pins,device_width=>DeviceWidth,
      brand_width=>Brand,count_width=>Count,tag_budget=>Budget,wifi_width=>Wifi,keyboard_width=>Keys,
      meter_width=>Meter,ram_width=>Ram,net_width=>Net}.

tag_width({_,N}) ->
    case string:length(N) of 1 -> ?MIN_TAG_WIDTH; Size -> 16+min(6,Size)*13 end.

open(#{index:=I,rect:={X,Y,W,H}}=D,#{edge:=Edge,height:=Size}=Config,Primary) ->
    Top = case Edge of top -> Y; bottom -> Y+H-Size end,
    Rect = {X,Top,W,Size},
    Window = window("ERM Panel",Rect,Edge),
    Phone = maps:get(phone,Config,false),
    Layout = layout(W,Phone),
    Style = if Phone, W>=640 -> "ep_bar ep_phone"; Phone -> "ep_bar ep_compact";
               true -> "ep_bar" end,
    Root = row(maps:get(win,Window),Style),
    Mark = if W>=660, not Phone -> "≡ ECAI"; true -> "≡" end,
    control(Root,I,menu,Mark,"ep_brand",maps:get(brand_width,Layout),"ECAI applications and session"),
    Tags = row(Root,"ep_tags"),
    %% Keep untrusted title length out of the dock's minimum width. The
    %% viewport can shrink while the tray and clock retain exact positions.
    Narrow = maps:get(tag_budget,Layout) < 34,
    case Narrow of true -> widget(frame,Root,[{hexpand,true}]); false -> ok end,
    Viewport = widget(scrolled,Root,[{orient,horizontal},{hexpand,true},{show,not Narrow},
        {hscroll,automatic},{vscroll,never},{class,"ep_view"}]),
    Title = row(Viewport,"ep_titles"),
    Counter = control(Root,I,windows,"","ep_count",maps:get(count_width,Layout),"Open windows"),
    {Class,Hint} = case Phone of
        true when W<400 -> {"ep_battery ep_small","Battery"};
        true -> {"ep_battery","Battery"};
        false -> {"ep_percent","Processor"}
    end,
    KeyWidth = maps:get(keyboard_width,Layout),
    MeterParent = case KeyWidth of
        0 -> widget(frame,Root,[{orient,vertical},{homogeneous,true}]);
        _ -> Root
    end,
    MeterWidth = maps:get(meter_width,Layout),
    Meter = control(MeterParent,I,activity,"",Class,MeterWidth,Hint),
    Mem = control(Root,I,activity,"","ep_ram",maps:get(ram_width,Layout),"Memory"),
    Net = control(Root,I,activity,"","ep_net",maps:get(net_width,Layout),"Network"),
    Pins = control(Root,I,clock,"","ep_away",0,"World clock"),
    Device = erm_panel_devices:button(Root,I,maps:get(device_width,Layout)),
    {KeyParent,Buttons} = case KeyWidth of
        0 -> {row(MeterParent,"ep_keyboard_row"),keyboard_buttons(MeterWidth,Size div 2)};
        _ -> {Root,keyboard_buttons(KeyWidth,Size)}
    end,
    [Key,Auto] = [widget(button,KeyParent,Options) || Options <- Buttons],
    Wifi = widget(button,Root,wifi_button(I,maps:get(wifi_width,Layout),Size)),
    Tray = row(Root,"ep_tray"),
    Clock = control(Root,I,clock,"","ep_clock",maps:get(clock_width,Layout),"Local time and world clock"),
    B = maps:merge(Window,Layout#{viewport=>Viewport,strip_width=>0,recent=>[]}),
    update(B#{index=>I,primary=>Primary,tag_box=>Tags,title=>Title,counter=>Counter,
              meter=>Meter,memory=>Mem,net=>Net,away=>Pins,tray=>Tray,clock=>Clock,
              keyboard_button=>Key,automatic_button=>Auto,
              device_button=>Device,wifi_button=>Wifi,icons=>[],slots=>[],page=>0},D).

keyboard_buttons(W,H) ->
    Half = W div 2,
    Size = min(min(H-4,Half-6),if H>=60 -> 34; H>=42 -> 26; true -> 20 end),
    [[{data,{keyboard,toggle}},{width,Half},{icon_name,<<"input-keyboard-symbolic">>},{icon_size,Size}],
     [{data,{keyboard,automatic}},{width,W-Half},{label,<<"Auto">>}]].

%% Repaint only the changed indicator. The targets stay alive across
%% focus transitions, including a click while a poll is in flight.
keyboard(#{keyboard_button:=Key,automatic_button:=Button}=B,#{auto:=Auto,status:=Status}) ->
    case B of
        #{keyboard_status:=Status} -> ok;
        _ -> set(Key,keyboard_options(Status))
    end,
    case B of
        #{keyboard_auto:=Auto} -> ok;
        _ -> set(Button,keyboard_options(Auto))
    end,
    B#{keyboard_status=>Status,keyboard_auto=>Auto}.

keyboard_options(Value) ->
    {Class,Hint} = case Value of
        idle -> {"ep_keys",<<"Show keyboard on the next ERM input">>};
        hidden -> {"ep_keys",<<"Show keyboard">>};
        visible -> {"ep_keys ep_on",<<"Hide keyboard">>};
        armed -> {"ep_keys ep_armed",<<"Cancel keyboard on the next ERM input">>};
        true -> {"ep_auto ep_on",<<"Show when no physical keyboard is detected. Click to disable">>};
        false -> {"ep_auto",<<"Manual keyboard only. Click to enable hardware detection">>}
    end,
    [{classes,"ep_control "++Class},{tooltip,Hint},{accessible_label,Hint}].

%% Only the icon and its description change. A long or unusual SSID must
%% never resize the dock, shift the native tray or become a click command.
wifi_button(I,W,H) ->
    [{data,{open,I,wifi}},{class,"ep_control ep_wifi"},{width,W} |
     wifi_options({W,H},#{state=>loading})].

wifi(#{wifi_button:=Ref,wifi_width:=W,rect:={_,_,_,H}}=B,View) ->
    Options = wifi_options({W,H},View),
    case B of
        #{wifi_options:=Options} -> B;
        _ -> set(Ref,Options), B#{wifi_options=>Options}
    end;
wifi(B,_) -> B.

wifi_options({W,H},View) ->
    Size = min(H-10,if W>=56 -> 36; W>=44 -> 26; true -> 20 end),
    {Icon,Status} = case View of
        #{state:=connected} -> wifi_connected(View);
        #{state:=connecting} -> {"acquiring","Connecting"};
        #{state:=loading} -> {"acquiring","Checking connection"};
        #{state:=disconnected} -> {"offline","Disconnected"};
        #{state:=off,hardware_enabled:=false} -> {"hardware-disabled","Blocked by hardware switch"};
        #{state:=off} -> {"disabled","Off"};
        #{state:=no_adapter} -> {"hardware-disabled","No wireless adapter"};
        _ -> {"disabled","Unavailable"}
    end,
    Hint = bin(["Wi-Fi · ",Status," · Choose a network"]),
    [{icon_name,bin(["network-wireless-",Icon,"-symbolic"])},{icon_size,Size},
     {tooltip,Hint},{accessible_label,Hint}].

wifi_connected(View) ->
    Name = case maps:get(ssid,View,<<>>) of
        S when is_binary(S), S=/= <<>> ->
            case unicode:characters_to_binary(S) of
                S -> [" to ",clip(re:replace(S,"[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]"," ",
                                                [global,unicode,{return,binary}]),66)];
                _ -> []
            end;
        _ -> []
    end,
    case maps:get(strength,View,undefined) of
        N when is_integer(N), N>=0, N=<100 ->
            Signal = if N>=80 -> "excellent"; N>=55 -> "good"; N>=30 -> "ok";
                        N>0 -> "weak"; true -> "none" end,
            {"signal-"++Signal,["Connected",Name," · ",pct(N)," signal"]};
        _ -> {"connected",["Connected",Name]}
    end.

%% Preview targets have fixed widths and no native tooltip obscuring the
%% flyout. Both the GTK layout and the X11 hit test use these same widths.
control(Root,I,Kind,Text,Class,Width,Hint) ->
    widget(button,Root,[{data,{open,I,Kind}},{class,"ep_control "++Class},
        {label,bin(Text)},{show,Width>0},{width,Width},{accessible_label,Hint}]).

update(#{monitor:=D,tag_slots:=_}=B,D) -> B;
update(B,#{tags:=Tags}=D) ->
    Next = update_tags(B,Tags),
    N = length(maps:get(windows,D,[])),
    case B of
        #{window_count:=N} -> ok;
        #{counter:=Counter} ->
            Count = integer_to_list(N),
            Display = case B of
                #{phone:=true} when N>99 -> "99+";
                _ -> ["▣ ",Count]
            end,
            set(Counter,[{label,bin(Display)},
                         {accessible_label,bin([Count," open windows"])}]);
        _ -> ok
    end,
    titles(Next#{monitor=>D,window_count=>N}).

%% Measure after GTK has laid out the tags, pinned clocks and actual tray
%% page. No renderer queries on pointer motion or ordinary focus changes.
remeasure(#{viewport:=_}=B) ->
    case maps:find(measuring,B) of
        {ok,Timer} -> erlang:cancel_timer(Timer);
        error -> ok
    end,
    B#{measuring=>erlang:start_timer(50,self(),measure_titles)};
remeasure(B) -> B.

measure(Timer,#{viewport:=V,measuring:=Timer}=B) ->
    Ready = maps:without([measuring,measure_retry],B),
    case gtkgs:read(V,allocated_width) of
        Width when is_integer(Width), Width>0 ->
            titles(Ready#{strip_width=>Width});
        0 when not is_map_key(measure_retry,B) ->
            remeasure(Ready#{measure_retry=>true});
        _ -> Ready
    end;
measure(_,B) -> B.

titles(#{strip_width:=Width,monitor:=D}=B) ->
    Rows = maps:get(windows,D,[]),
    Ordered = case maps:get(focused,D,false) of
        true -> Rows;
        false ->
            %% The selected tag on another monitor has no global focus.
            %% Prefer its own windows without marking any as active.
            Local = erm_window_layout:group(current_tag(maps:get(tags,D)),Rows),
            [R#{focused=>false} || R <- Local]
    end,
    %% The title fitter measures at 13px. Budget proportionally for the
    %% phone's 20px titles and scale their button requests back to pixels.
    Items = case B of
        #{phone:=true,width:=W} when W>=640 ->
            [{Id,Active,T,Name,Size*20 div 13} || {Id,Active,T,Name,Size} <-
                erm_window_layout:strip((Width-8)*13 div 20,Ordered)];
        _ -> erm_window_layout:strip(Width-8,Ordered)
    end,
    render_titles(B,Items);
titles(B) -> B.

render_titles(#{recent:=Items}=B,Items) -> B;
render_titles(#{title:=Parent,index:=I,recent:=Old}=B,Items) ->
    %% Never retarget a button during a mouse press. A title-only update
    %% keeps the existing widgets and sends just the changed properties.
    Keys = fun(L) -> [{Id,F} || {Id,F,_,_,_} <- L] end,
    case Keys(Items) =:= Keys(Old) of
        true ->
            [set(Ref,title_opts(New)) ||
                {Ref,Before,New} <- lists:zip3(maps:get(title_refs,B),Old,Items),Before=/=New],
            B#{recent=>Items};
        false ->
            Strip = widget(frame,Parent,[{orient,horizontal},{spacing,4},{show,false}]),
            Refs = [title_button(Strip,I,Item) || Item <- Items],
            case maps:find(strip,B) of {ok,Prev} -> gtkgs:destroy(Prev); error -> ok end,
            set(Strip,{show,true}),
            B#{strip=>Strip,title_refs=>Refs,recent=>Items}
    end.

title_button(P,I,{Id,Focused,_,_,_}=Item) ->
    {Class,Action} = case Focused of
        true -> {"ep_title ep_active",windows};
        false -> {"ep_title",{recent,I,Id}}
    end,
    widget(button,P,[{class,Class},{data,Action}|title_opts(Item)]).

title_opts({_,Focused,Title,Label,Width}) ->
    Hint = case Focused of true -> "Search windows, "; false -> "Switch to " end,
    [{label,Label},{width,Width},{accessible_label,bin([Hint,Title])}].

%% Focus moves flip #/+ and %/- without changing their appearance. Keep
%% each GTK button in its slot so neither the row nor the title collapses
%% between synchronous GTKGS calls. Only names affect the width budget.
update_tags(#{monitor:=#{tags:=Tags},tag_slots:=_}=B,Tags) -> B;
update_tags(#{index:=I,tag_box:=Box}=B,Tags) ->
    Names = [N || {_,N} <- Tags],
    Mode = case B of
        #{tag_layout:={Names,Cached}} -> Cached;
        _ -> tag_mode(B,Tags)
    end,
    Refs = maps:get(tag_refs,B,[]),
    {OldKeys,OldStyles} = previous_slots(B),
    {Keys,Styles} = Slots = tag_slots(Mode,Tags),
    Next = sync_tags(Box,I,Refs,OldKeys,Keys),
    %% Switching the two buttons individually can paint a frame with no
    %% selection or two selections. Commit all states on the parent once.
    case Styles =:= OldStyles of
        true -> ok;
        false -> set(Box,{classes,tag_classes(Styles)})
    end,
    Updated = maps:remove(tag_state,B#{tag_layout=>{Names,Mode},tag_slots=>Slots,tag_refs=>Next}),
    case Keys =:= OldKeys of true -> Updated; false -> remeasure(Updated) end.

previous_slots(#{tag_slots:=Previous}) -> Previous;
previous_slots(#{tag_state:=Tags}=B) ->
    %% Live upgrade from individually styled buttons. Keep their bindings
    %% and install the new parent classes on the first desktop snapshot.
    {Keys,_} = tag_slots(tag_mode(B,Tags),Tags),
    {Keys,[]};
previous_slots(_) -> {[],[]}.

tag_mode(#{phone:=true,tag_budget:=B},_) when B<72 -> hidden;
tag_mode(#{phone:=true,tag_budget:=B},_) when B<180 -> icon;
tag_mode(#{phone:=true},_) -> compact;
tag_mode(#{tag_budget:=Budget},_) when Budget<72 -> icon;
tag_mode(#{width:=W},_) when W<760 -> compact;
tag_mode(#{tag_budget:=Budget},Tags) ->
    case lists:sum([tag_width(T) || T <- Tags]) > Budget of
        true -> compact;
        false -> full
    end.

tag_slots(_,[]) -> {[],[]};
tag_slots(hidden,_) -> {[],[]};
tag_slots(icon,Tags) ->
    Mark = case current_tag(Tags) of
        <<N>> when N >= $0, N =< $9 -> [N," ▾"];
        _ -> "▾"
    end,
    {[{menu,bin(Mark)}],["ep_selected"]};
tag_slots(full,Tags) -> lists:unzip([{N,tag_class(M)} || {M,N} <- Tags]);
tag_slots(compact,Tags) ->
    Current = case current_tag(Tags) of
        undefined -> <<"Tags">>;
        N -> clip(N,4)
    end,
    {[{menu,bin([Current," ▾"])}],["ep_selected"]}.

%% HLWM marks the local tag with + on an unfocused monitor.
current_tag([]) -> undefined;
current_tag([{M,N}|_]) when M =:= $#; M =:= $+ -> N;
current_tag([_|Rest]) -> current_tag(Rest).

tag_classes(Styles) ->
    iolist_to_binary(["ep_tags",[[" ",C,integer_to_list(N)] || {N,C} <- lists:enumerate(Styles)]]).

sync_tags(_,_,Refs,Keys,Keys) -> Refs;
sync_tags(_,_,Refs,_,[]) ->
    [gtkgs:destroy(R) || R <- Refs],
    [];
sync_tags(Box,I,[],[],Keys) ->
    [widget(button,Box,tag_content(I,Key)) || Key <- Keys];
sync_tags(Box,I,[R|Refs],[Old|As],[New|Bs]) ->
    case tag_patch(I,Old,New) of
        [] -> ok;
        Patch -> set(R,Patch)
    end,
    [R|sync_tags(Box,I,Refs,As,Bs)].

tag_patch(_,Same,Same) -> [];
tag_patch(_,{menu,_},{menu,Text}) -> [{label,Text}];
tag_patch(I,_,New) -> tag_content(I,New).

tag_content(I,{menu,Text}) -> button_content(Text,{open,I,tags},"Choose workspace");
tag_content(I,N) -> button_content(clip(N,6),{use,I,N},["Workspace ",N]).

tag_class($#) -> "ep_selected";
tag_class($+) -> "ep_selected";
tag_class($!) -> "ep_urgent";
tag_class($%) -> "ep_remote";
tag_class($-) -> "ep_remote";
tag_class($:) -> "ep_occupied";
tag_class(_) -> "ep_empty".

clocks(#{clock:=C,away:=A,pins:=N,clock_width:=CW}=B,#{time:=T,date:=Date},Pins) ->
    Text = case CW of 174 -> [Date,"   ",T]; _ -> T end,
    set(C,{label,bin(Text)}),
    Away = [[clip(City,10)," ",Time] || #{city:=City,time:=Time} <- lists:sublist(Pins,N)],
    Width = 148*length(Away),
    set(A,[{show,Away=/=[]},{width,Width},{label,bin(lists:join("    ",Away))}]),
    case B of
        #{away_width:=Width} -> B;
        _ -> remeasure(B#{away_width=>Width})
    end.

metrics(#{width:=W,phone:=Phone,meter:=C,memory:=M,net:=N}=Bar,[Latest|_]=History) ->
    #{cpu:=Cpu,memory:=Mem,rx:=Rx,battery:=Bat} = Latest,
    Power = if not Phone, is_number(Bat), W>=1250 -> ["    BAT ",pct(Bat)]; true -> [] end,
    if Phone ->
           Options = battery_options(Bat,maps:get(battery_status,Latest,undefined)),
           %% In the shared column keep the full charging status available
           %% in the tooltip and accessible label.
           case Bar of
               #{keyboard_width:=0} ->
                   Hint = proplists:get_value(accessible_label,Options),
                   set(C,[{label,bin(["BAT ",pct(Bat)])},{tooltip,Hint},{accessible_label,Hint}]);
               _ -> set(C,Options)
           end;
       W>=435 ->
           Graph = if W>=1210 -> ["  ",spark(History)]; true -> [] end,
           set(C,[{label,bin(["CPU ",pct(Cpu),Graph])}]);
       true -> ok end,
    if W>=850 -> set(M,{label,bin(["RAM ",pct(Mem),Power])}); true -> ok end,
    if W>=1110 -> set(N,[{label,bin(["↓ ",rate(Rx)])}]); true -> ok end.

%% Keep both lines bounded even if a driver supplies an unexpected status.
battery_options(undefined,_) ->
    [{label,bin("BAT —")},{accessible_label,<<"Battery unavailable">>}];
battery_options(Bat,Status) ->
    State = case Status of
        <<"Charging">> -> "Charging";
        <<"Discharging">> -> "On battery";
        <<"Full">> -> "Full";
        <<"Not charging">> -> "Not charging";
        _ -> "Unknown"
    end,
    [{label,bin(["BAT ",pct(Bat),"\n",State])},
     {accessible_label,bin(["Battery ",pct(Bat),", ",State])}].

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
tray(#{capacity:=Cap,icons:=Old}=B,Items,Count,Page) ->
    {Index,Pages,Start,Sni,Skip,N} = page(Cap,length(Items),Count,Page),
    Visible = lists:sublist(Items,Start+1,Sni),
    Layout = {Index,Pages,[Id || #{id:=Id} <- Visible],Skip,N},
    case icon_sources(Visible) =:= icon_sources(Old) of
        true -> ok;
        false ->
            Size = case B of
                #{phone:=true,width:=W} when W>=640 -> 36;
                #{phone:=true} -> 26;
                _ -> 18
            end,
            ok = gtkgs:set_stylesheet(erm_panel_tray,erm_panel_icons:css(Visible,Size))
    end,
    case B of
        #{tray_layout:=Layout,tray_buttons:=Buttons} ->
            %% Preserve the pressed widget when its title, image or status changes.
            [update_icon(Ref,Pos,Before,After) ||
                {Pos,{Ref,Before,After}} <- lists:enumerate(lists:zip3(Buttons,Old,Visible))],
            B#{icons=>Visible};
        _ ->
            rebuild_tray(B#{tray_layout=>Layout},Visible,Index,Pages,Skip,N)
    end.

rebuild_tray(#{tray:=T,xid:=Id,slots:=Slots,clock_width:=CW,rect:={X,_,W,H}}=B,
             Visible,Index,Pages,Skip,N) ->
    Slot = maps:get(slot_width,B,?SLOT),
    [gtkgs:destroy(R) || R <- Slots],
    More = case Pages>1 of
        false -> [];
        true -> [slot(T,"›",next_tray,"ep_more",["Next tray page  ",integer_to_list(Index+1),
                  " / ",integer_to_list(Pages)],Slot)]
    end,
    Buttons = [widget(button,T,[{data,{activate,Key}},{width,Slot}|icon_options(Num,Item)])
               || {Num,#{id:=Key}=Item} <- lists:enumerate(Visible)],
    Pad = case N of
        0 -> [];
        _ -> [widget(frame,T,[{width,N*Slot}])]
    end,
    Left = W-CW-N*Slot,
    ok = erm_panel_x11:tray(Id,{Left,0,N*Slot,H},Slot,Skip),
    remeasure(B#{page=>Index,icons=>Visible,tray_buttons=>Buttons,slots=>More++Buttons++Pad,
                 icon_x=>X+Left-length(Visible)*Slot}).

icon_sources(Items) -> [maps:with([icon,pixmap],Item) || Item <- Items].

icon_options(Pos,#{title:=Title,attention:=Attention}=Item) ->
    Suffix = case Attention of true -> " ep_attention"; false -> "" end,
    Class = bin(["ep_slot ep_icon",integer_to_list(Pos),Suffix]),
    [{label,erm_panel_icons:label(Item)},{classes,Class},{tooltip,Title},{accessible_label,Title}].

update_icon(_,_,Item,Item) -> ok;
update_icon(Ref,Pos,Before,After) ->
    case icon_options(Pos,After) -- icon_options(Pos,Before) of
        [] -> ok;
        Changes -> set(Ref,Changes)
    end.

slot(Parent,Text,Action,Class,Title,Width) ->
    B = button(Parent,Text,Action,bin(["ep_slot ",Class]),Title),
    set(B,{width,Width}), B.

inside({X,Y,W,H},A,B) -> A>=X andalso A<X+W andalso B>=Y andalso B<Y+H.

hit(#{rect:={X,Y,W,_}=Rect,clock_width:=C}=Bar,A,B) ->
    case inside(Rect,A,B) of
        false -> outside;
        true when A>=X+W-C -> clock;
        true ->
            Left = maps:get(icon_x,Bar,X+W-C),
            Items = maps:get(icons,Bar),
            Slot = maps:get(slot_width,Bar,?SLOT),
            case A>=Left andalso A<Left+length(Items)*Slot of
                true -> {icon,maps:get(id,lists:nth((A-Left) div Slot+1,Items))};
                false -> control_at(Bar,A-X,B-Y,Left-X-page_width(Bar))
            end
    end.

%% icon_x already accounts for the native tray and the visible icons.
%% Only the page arrow sits to its left, on the primary monitor.
page_width(#{primary:=true,capacity:=Cap,tray_total:=N}=B) when N>Cap -> maps:get(slot_width,B,?SLOT);
page_width(_) -> 0.

%% Keyboard activation and clicks before the hover timer fires use the
%% same boundaries as the pointer. Account for the current tray page.
count_anchor(#{rect:={X,_,W,_},clock_width:=Clock,count_width:=Count}=Bar) ->
    Right = maps:get(icon_x,Bar,X+W-Clock)-page_width(Bar),
    {_,_,_,_,StatsStart} = controls(Bar,Right),
    StatsStart-Count div 2.

controls(#{meter_width:=Meter,ram_width:=Ram,net_width:=Net}=Bar,Right) ->
    Wifi = Right-maps:get(wifi_width,Bar,0),
    Keys = Wifi-maps:get(keyboard_width,Bar,0),
    Devices = Keys-maps:get(device_width,Bar,0),
    StatsEnd = Devices-maps:get(away_width,Bar,0),
    {Wifi,Keys,Devices,StatsEnd,StatsEnd-Meter-Ram-Net}.

control_at(#{brand_width:=Brand,count_width:=Count,rect:={_,_,_,H}}=Bar,X,Y,Right) ->
    {Wifi,Keys,Devices,StatsEnd,StatsStart} = controls(Bar,Right),
    Strip = maps:get(strip_width,Bar,0),
    if
        X < Brand -> menu;
        X >= Right -> bar;  % native tray or page arrow
        X >= Wifi -> wifi;
        X >= Keys -> keyboard;
        X >= Devices -> kdeconnect;
        X >= StatsEnd -> clock;
        X >= StatsStart, X < StatsStart+map_get(meter_width,Bar),
          map_get(keyboard_width,Bar)=:=0, Y >= H div 2 -> keyboard;
        X >= StatsStart -> activity;
        X >= StatsStart-Count-Strip -> windows;
        true -> bar
    end;
control_at(_,_,_,_) -> bar.

%% Install the positional selectors once. Only grow the sheet if a larger
%% row can be displayed. Tag names never enter CSS or class names.
style(Ds,Capacity) ->
    Need = lists:max([min(length(Tags),max(1,W div ?MIN_TAG_WIDTH)) ||
                      #{tags:=Tags,rect:={_,_,W,_}} <- Ds]),
    case Capacity > 0 andalso Need =< Capacity of
        true -> Capacity;
        false ->
            Size = max(16,Need),
            ok = gtkgs:set_themed_stylesheet(erm_panel_style,stylesheet(Size)),
            Size
    end.

stylesheet(Size) -> iolist_to_binary([base_css(),tag_css(Size)]).

tag_css(Size) ->
    States = [{"ep_selected","color: {{on_accent}}; background: {{accent}};"},
              {"ep_occupied","color: {{text}}; background: {{card_alt}};"},
              {"ep_empty","color: {{muted}};"},
              {"ep_urgent","color: {{danger}}; background: {{danger_tint}};"},
              {"ep_remote","color: {{info}}; box-shadow: inset 0 -2px {{info}};"}],
    Positions = [integer_to_list(I) || I <- lists:seq(1,Size)],
    [[lists:join(", ",[[".ep .",C,N," > button:nth-child(",N,")"] || N <- Positions]),
      " { ",Props," }\n"] || {C,Props} <- States].

base_css() ->
    <<
"window.ep { background: {{bg}}; color: {{text}}; font: 13px 'DejaVu Sans', sans-serif; }
.ep label { color: inherit; }
.ep scrolledwindow, .ep viewport { background: transparent; }
.ep button { min-height: 0; min-width: 0; border: 0; box-shadow: none; color: {{text}};
  background: transparent; padding: 0 7px; margin: 4px 1px; border-radius: 6px; font-weight: 600; }
.ep button:hover { background-color: {{hover}}; color: {{text}}; }
.ep button:active { background-color: {{active}}; }
.ep button:focus-visible, .ep entry:focus { outline: 2px solid {{focus}}; outline-offset: -2px; }
.ep button:disabled { color: {{muted}}; }
.ep .ep_bar { border-bottom: 1px solid {{border}}; }
.ep button.ep_control { margin: 4px 0; padding: 0; }
.ep button.ep_brand { background: {{tint}}; color: {{accent_text}}; letter-spacing: 1px; }
.ep button.ep_count { color: {{info}}; font-weight: bold; background: {{card_alt}}; }
.ep button.ep_count:hover { color: {{text}}; background-color: {{hover}}; }
.ep .ep_tags button { min-width: 16px; padding: 0 5px; font: bold 12px 'DejaVu Sans';
  transition: none; }
.ep .ep_tags button:hover { outline: 1px solid {{focus}}; outline-offset: -1px; }
.ep .ep_view scrollbar { opacity: 0; min-height: 0; }
.ep .ep_titles { padding: 0 4px; }
.ep button.ep_title { margin: 4px 0; padding: 0 6px; color: {{text}};
  background: {{card}}; font-weight: normal; }
.ep button.ep_title.ep_active { background: {{tint}}; color: {{accent_text}};
  font-weight: 600; box-shadow: inset 0 -2px {{focus}}; }
.ep button.ep_title:hover { color: {{text}}; background: {{hover}}; }
.ep button.ep_devices { font: bold 12px 'DejaVu Sans'; color: {{accent_text}}; margin: 4px 0;
  padding: 0; background-color: {{tint}}; }
.ep button.ep_devices:hover { background-color: {{hover}}; color: {{text}}; }
.ep .ep_peer { padding: 5px 7px; margin-bottom: 4px; background-color: {{card}}; border-radius: 7px; }
.ep .ep_peer button.ep_menu { background-color: {{card_alt}}; font-size: 12px; }
.ep .ep_peer button.ep_menu:hover { color: {{accent_text}}; background-color: {{hover}}; }
.ep button.ep_percent { color: {{accent_text}}; }
.ep button.ep_battery { color: {{accent_text}}; font-size: 14px; margin: 0; }
.ep button.ep_battery.ep_small { font: 12px 'DejaVu Sans'; }
.ep button.ep_wifi { color: {{accent_text}}; }
.ep button.ep_keys { background: {{card_alt}}; border-radius: 6px 0 0 6px; }
.ep button.ep_auto { background: {{card_alt}}; color: {{muted}}; border-radius: 0 6px 6px 0;
  font: bold 11px 'DejaVu Sans'; box-shadow: inset 1px 0 {{border}}; }
.ep button.ep_on { background: {{accent}}; color: {{on_accent}}; }
.ep button.ep_armed { background: {{tint}}; color: {{accent_text}}; box-shadow: inset 0 -3px {{focus}}; }
.ep button.ep_keys:hover, .ep button.ep_auto:hover { outline: 1px solid {{focus}}; outline-offset: -1px; }
.ep .ep_phone button.ep_auto { font-size: 13px; }
.ep .ep_keyboard_row button { margin: 0; }
.ep .ep_wifi_body .ep_reading, .ep .ep_wifi_body .ep_key,
.ep .ep_wifi_body .ep_h1, .ep .ep_wifi_body .ep_meta { margin: 6px 3px; }
.ep .ep_sheet button.ep_wifi_row { background: {{card}}; margin: 2px 0;
  border-radius: 9px; min-height: 40px; padding: 6px 10px; }
.ep .ep_sheet button.ep_wifi_row.ep_current { color: {{accent_text}}; background: {{tint}}; }
.ep .ep_sheet button.ep_wifi_row:hover { background: {{hover}}; }
.ep .ep_touch button.ep_wifi_row { min-height: 82px; font-size: 20px; }
.ep .ep_touch .ep_wifi_body entry { min-height: 64px; font-size: 22px; }
.ep .ep_touch.ep_narrow .ep_wifi_body button.ep_menu { font-size: 16px; min-height: 48px; padding: 0 6px; }
.ep button.ep_ram { color: {{secondary}}; }
.ep button.ep_net { color: {{info}}; }
.ep button.ep_away { color: {{muted}}; font: 12px monospace; }
.ep button.ep_clock { font-family: monospace; font-size: 13px; padding: 0; margin: 0;
  border-radius: 0; color: {{text}}; background-color: {{card}}; }
.ep button.ep_slot { margin: 0; padding: 0; font-size: 12px; }
.ep button.ep_attention { box-shadow: inset 0 -2px {{warning}}; }
.ep button.ep_more { font-size: 19px; color: {{accent_text}}; }
.ep button.ep_brand:hover, .ep button.ep_clock:hover { background-color: {{hover}}; }
.ep .ep_sheet { background: {{surface}}; padding: 14px; border: 1px solid {{border}}; }
.ep .ep_header { margin-bottom: 10px; }
.ep .ep_h1 { font-size: 17px; font-weight: 700; color: {{text}}; }
.ep .ep_meta { color: {{muted}}; font-size: 12px; }
.ep .ep_time { color: {{accent_text}}; font-weight: bold; }
.ep .ep_card { background: {{card}}; border-radius: 9px; padding: 12px 10px; margin-bottom: 10px; }
.ep .ep_cpu, .ep .ep_memory, .ep .ep_network, .ep .ep_disk { background-color: {{hero}}; border-radius: 5px; }
.ep .ep_zones { font-family: monospace; font-size: 12px; margin-bottom: 5px; }
.ep .ep_legend { margin: 10px 0 6px; font-size: 11px; font-weight: bold; color: {{muted}}; }
.ep .ep_key { color: {{text}}; font-weight: bold; margin-bottom: 2px; }
.ep .ep_reading { color: {{accent_text}}; font-size: 14px; font-weight: bold; margin: 4px 0; }
.ep .ep_reading_alt { color: {{info}}; }
.ep entry placeholder { color: {{muted}}; }
.ep entry selection { background: {{accent}}; color: {{on_accent}}; }
.ep entry { background: {{input}}; color: {{text}}; border: 1px solid {{border}};
  border-radius: 7px; padding: 5px 10px; min-height: 24px; }
.ep .ep_sheet button { margin: 1px; padding: 5px 8px; min-height: 20px; }
.ep .ep_sheet button.ep_close { padding: 1px 6px; margin: 0 0 0 10px; color: {{muted}}; }
.ep .ep_sheet button.ep_menu { background-color: {{card}}; }
.ep .ep_sheet button.ep_menu:hover { background-color: {{hover}}; }
.ep .ep_win { background: {{card}}; margin: 2px 0; border-radius: 6px; border-left: 3px solid transparent; }
.ep .ew_divider { min-height: 1px; margin: 5px 2px; background: {{border}}; }
.ep .ep_win.ep_current { background: {{tint}}; border-left-color: {{focus}}; }
.ep .ep_win:hover { background: {{hover}}; }
.ep .ep_win button { color: {{text}}; padding: 6px 8px; margin: 0; background: transparent; }
.ep .ep_win.ep_roomy button { padding-top: 9px; padding-bottom: 9px; }
.ep .ep_win button.ep_gap { padding: 0; }
.ep .ep_win button.ep_detail { font-size: 12px; color: {{muted}}; }
.ep .ep_current button.ep_detail { color: {{accent_text}}; }
.ep .ep_sheet button.ep_find { color: {{accent_text}}; }
.ep .ep_win_footer { margin-top: 6px; }
.ep .ep_phone button.ep_brand, .ep .ep_compact button.ep_brand { font-size: 32px; }
.ep .ep_phone button.ep_count, .ep .ep_phone button.ep_clock { font-size: 26px; }
.ep .ep_phone button.ep_battery, .ep .ep_phone button.ep_title { font-size: 20px; }
.ep .ep_phone .ep_tags button, .ep .ep_compact .ep_tags button {
  min-width: 62px; padding: 0 4px; font-size: 22px; }
.ep .ep_phone button.ep_slot { font-size: 19px; }
.ep .ep_phone button.ep_more { font-size: 36px; }
.ep .ep_compact button.ep_count, .ep .ep_compact button.ep_clock { font-size: 16px; }
.ep .ep_touch .ep_h1 { font-size: 24px; }
.ep .ep_touch .ep_time, .ep .ep_touch .ep_meta { font-size: 18px; }
.ep .ep_touch button.ep_close, .ep .ep_touch .ep_win_footer button.ep_menu {
  min-width: 80px; min-height: 80px; margin: 0; padding: 0; font-size: 34px; }
.ep .ep_touch button.ep_win, .ep .ep_touch button.ep_menu {
  min-height: 88px; margin: 4px 0; padding: 0 14px; font-size: 22px;
  border-radius: 14px; background-color: {{card}}; }
.ep .ep_touch.ep_narrow button.ep_win, .ep .ep_touch.ep_narrow button.ep_choice { font-size: 18px; }
.ep .ep_touch button.ep_win.ep_current { background-color: {{tint}}; color: {{accent_text}}; }
.ep .ep_touch button.ep_win:hover, .ep .ep_touch button.ep_menu:hover { background-color: {{hover}}; }
.ep .ep_touch button.ep_win:active, .ep .ep_touch button.ep_menu:active { background-color: {{active}}; }
">>.
