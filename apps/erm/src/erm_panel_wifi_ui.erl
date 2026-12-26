%% The panel owns the picker and its masked entry. A fresh token binds every
%% button to one rendering, even if the next scan reorders the list.
-module(erm_panel_wifi_ui).
-export([open/3, update/2, click/3, clear/1]).
-import(erm_panel_view,[widget/3,button/5,row/2,col/2,bin/1,set/2,clip/2,pct/1]).
-ifdef(TEST).
-export([caption/1,needs_password/1,page/2]).
-endif.

open(Sheet,P,View) ->
    Body = widget(scrolled,Sheet,[{orient,vertical},{hexpand,true},{vexpand,true},
                                  {hscroll,never},{vscroll,automatic}]),
    list_view(P#{wifi_body=>Body},View,1).

%% Do not rebuild a live credential form on a timer tick.
update(#{kind:=wifi,selected:=_}=P,_) -> P;
update(#{kind:=wifi,wifi_view:=View}=P,View) -> P;
update(#{kind:=wifi}=P,View) -> list_view(P,View,maps:get(page,P,1));
update(P,_) -> P.

clear(#{password:=Field}) when Field=/=undefined ->
    catch gtkgs:config(Field,{text,<<>>}),
    ok;
clear(_) -> ok.

reset(#{wifi_body:=Body}=P) ->
    clear(P),
    case P of #{wifi_box:=Box} -> gtkgs:destroy(Box); _ -> ok end,
    Fresh = maps:without([password,selected,remember,remember_button,error_label],P),
    set(Body,{scroll_y,0}),
    Fresh#{wifi_box=>col(Body,"ep_wifi_body"),wifi_token=>make_ref()}.

text(Parent,Value,Style) ->
    widget(label,Parent,[{label,bin(Value)},{align,fill},{wrap,true},{class,Style}]).

control(Parent,Token,Action,Name) ->
    B = button(Parent,Name,{wifi,Token,Action},"ep_menu",Name),
    set(B,{hexpand,true}),
    B.

page(Rows,N) ->
    Pages = max(1,(length(Rows)+7) div 8),
    Page = max(1,min(N,Pages)),
    {Page,Pages,lists:sublist(Rows,(Page-1)*8+1,8)}.

list_view(P,View,Want) ->
    #{wifi_box:=Box,wifi_token:=Token,meta:=Meta}=Next = reset(P),
    State = maps:get(state,View,loading),
    set(Meta,{label,clip(maps:get(interface,View,<<>>),8)}),
    text(Box,status(View),"ep_reading"),
    case maps:get(notice,View,<<>>) of
        <<>> -> ok;
        Notice -> text(Box,Notice,"ep_key")
    end,
    {Page,Pages,Rows} = page(maps:get(rows,View,[]),Want),
    case maps:is_key(busy,View) of
        true -> ok;
        false ->
            tools(Box,Token,View),
            case {Rows,State} of
                {[],disconnected} ->
                    case maps:get(detail,View,full) of
                        summary -> text(Box,"Looking for networks…","ep_meta");
                        full -> text(Box,"No networks found. Select Rescan to try again.","ep_meta")
                    end;
                {[],_} -> ok;
                _ ->
                    text(Box,"NETWORKS","ep_legend"),
                    [network(Box,Token,R) || R <- Rows]
            end,
            case Pages>1 of
                true ->
                    Nav = row(Box,"ep_wifi_actions"),
                    set(control(Nav,Token,{page,Page-1},"Previous"),{enable,Page>1}),
                    text(Nav,[integer_to_list(Page),"/",integer_to_list(Pages)],"ep_meta"),
                    set(control(Nav,Token,{page,Page+1},"Next"),{enable,Page<Pages});
                false -> ok
            end,
            case filelib:is_regular("/usr/bin/nm-connection-editor") of
                true -> control(Box,Token,advanced,"Manage connections…");
                false -> ok
            end
    end,
    Next#{wifi_view=>View,page=>Page,visible=>Rows}.

tools(Box,T,#{state:=off,hardware_enabled:=true}) -> control(Box,T,{radio,true},"Turn on Wi-Fi");
tools(Box,T,#{state:=State}) when State=:=connected; State=:=disconnected; State=:=connecting ->
    Actions = row(Box,"ep_wifi_actions"),
    control(Actions,T,scan,"Rescan"),
    control(Actions,T,{radio,false},"Turn off Wi-Fi");
tools(Box,T,_) -> control(Box,T,refresh,"Refresh").

status(#{state:=connected,ssid:=Name,strength:=N}) -> ["Connected · ",Name," · ",pct(N)];
status(#{state:=connecting}) -> "Connecting…";
status(#{state:=off,hardware_enabled:=false}) -> "Wi-Fi is blocked by the hardware switch.";
status(#{state:=off}) -> "Wi-Fi is off";
status(#{state:=disconnected}) -> "Choose a Wi-Fi network";
status(#{state:=no_adapter}) -> "No Wi-Fi adapter managed by NetworkManager.";
status(#{state:=unavailable}) -> "NetworkManager is unavailable. Check the system service and networking.";
status(_) -> "Looking for networks…".

network(Box,T,#{id:=Id,active:=Active,security:=Security}=Row) ->
    {Icon,Class} = if
        Active -> {"emblem-ok-symbolic","ep_wifi_row ep_current"};
        Security=:=open -> {"network-wireless-symbolic","ep_wifi_row"};
        true -> {"changes-prevent-symbolic","ep_wifi_row"}
    end,
    Name = caption(Row),
    widget(button,Box,[{data,{wifi,T,{select,Id}}},{class,Class},{hexpand,true},
        {icon_name,Icon},{icon_size,22},{icon_position,start},{label,Name},
        {accessible_label,Name},{tooltip,Name}]).

caption(#{ssid:=Name,active:=Active,saved:=Saved,strength:=N,security:=Sec}) ->
    Prefix = if Active -> "Connected · "; is_binary(Saved) -> "Saved · "; true -> "" end,
    bin([Name,"\n",Prefix,security(Sec)," · ",pct(N)]).

security(wpa_psk) -> "WPA Personal";
security(sae) -> "WPA3 Personal";
security(owe) -> "Enhanced Open";
security(enterprise) -> "Enterprise";
security(open) -> "Open";
security(unsupported) -> "Unsupported security".

needs_password(#{security:=S,saved:=undefined,active:=false}) -> S=:=wpa_psk orelse S=:=sae;
needs_password(_) -> false.

selection(P,#{ssid:=Name,security:=Sec,bssid:=Mac,saved:=Saved,active:=Active}=Row) ->
    #{wifi_box:=Box,wifi_token:=T}=Next = reset(P),
    control(Box,T,back,"‹  Networks"),
    text(Box,Name,"ep_h1"),
    text(Box,[security(Sec)," · ",Mac],"ep_meta"),
    Base = Next#{selected=>Row,remember=>false},
    case {Active,Saved,Sec} of
        {true,_,_} ->
            control(Box,T,disconnect,"Disconnect"),Base;
        {false,Path,_} when is_binary(Path) ->
            text(Box,"Connect with the saved profile.","ep_key"),
            control(Box,T,connect,"Connect"),Base;
        {false,_,Kind} when Kind=:=enterprise; Kind=:=unsupported ->
            text(Box,"Configure this network in your system connection editor first.","ep_key"),Base;
        _ -> new_connection(Box,T,Base)
    end.

new_connection(Box,T,#{selected:=Row}=P) ->
    Field = case needs_password(Row) of
        false ->
            case maps:get(security,Row) of
                open -> text(Box,"Open network. Traffic may be visible to others.","ep_key");
                _ -> ok
            end,
            undefined;
        true ->
            text(Box,"Wi-Fi password","ep_key"),
            widget(entry,Box,[{secret,true},{input_purpose,password},{enable,false},
                   {change_events,false},{hexpand,true},{height,46},
                   {accessible_label,"Wi-Fi password"},{data,{wifi,T,connect}}])
    end,
    case Field=:=undefined orelse gtkgs:read(Field,secret)=:=true of
        false ->
            text(Box,"Masked input is unavailable. Update the ERM renderer.","ep_key"),P;
        true ->
            Error = text(Box,"","ep_meta"),
            Remember = control(Box,T,remember,save_label(false)),
            control(Box,T,connect,"Connect"),
            case Field of
                undefined -> ok;
                _ -> set(Field,[{enable,true},{setfocus,true}])
            end,
            P#{password=>Field,remember_button=>Remember,error_label=>Error}
    end.

save_label(true) -> "☑  Save and auto-connect";
save_label(false) -> "☐  Save and auto-connect".

click(T,Action,#{popup:=#{kind:=wifi,wifi_token:=T}=P}=S) ->
    act(Action,P,S);
click(_,_,S) -> S.

act({select,Id},#{visible:=Rows}=P,S) ->
    case [R || #{id:=K}=R <- Rows,K=:=Id] of
        [Row] -> S#{popup=>selection(P,Row)};
        _ -> S
    end;
act({page,N},#{wifi_view:=View}=P,S) -> S#{popup=>list_view(P,View,N)};
act(back,P,#{wifi:=View}=S) -> S#{popup=>list_view(P,View,maps:get(page,P))};
act(remember,#{remember:=Old,remember_button:=B}=P,S) ->
    New = bin(save_label(not Old)),
    set(B,[{label,New},{tooltip,New},{accessible_label,New}]),
    S#{popup=>P#{remember=>not Old}};
act(connect,#{selected:=#{active:=false}=Row,wifi_view:=#{device:=D},remember:=Save}=P,S) ->
    %% Only a masked field may yield a password. Never include it in a
    %% widget's data, the panel state, an error, a command or a log.
    Old = process_flag(sensitive,true),
    try
        Secret = case P of
            #{password:=Field} when Field=/=undefined ->
                true = gtkgs:read(Field,secret),
                bin(gtkgs:read(Field,text));
            _ -> <<>>
        end,
        case is_binary(maps:get(saved,Row)) orelse
             erm_panel_wifi_nm:valid_password(maps:get(security,Row),Secret) of
            true -> action(P,S,{join,D,Row#{remember=>Save},Secret});
            false ->
                Hint = case maps:get(security,Row) of
                    sae -> "Enter a WPA3 password of 1–63 bytes.";
                    _ -> "Enter 8–63 bytes or 64 hexadecimal digits."
                end,
                set(maps:get(error_label,P),{label,bin(Hint)}),
                S
        end
    catch _:_ ->
        clear(P),
        S#{popup=>list_view(P,(maps:get(wifi,S))#{notice=><<"Password input unavailable.">>},1)}
    after process_flag(sensitive,Old) end;
act(disconnect,#{selected:=#{active:=true}=Row,wifi_view:=#{device:=D}}=P,S) ->
    action(P,S,{disconnect,D,maps:with([id,raw,security],Row)});
act(refresh,_,S) -> erm_panel_wifi:opened(S);
act(scan,P,S) -> action(P,S,scan);
act({radio,On},P,S) when is_boolean(On) -> action(P,S,{radio,On});
act(_,_,S) -> S.

action(P,S,Request) ->
    clear(P),
    erm_panel_wifi:request(S#{popup=>maps:remove(selected,P)},Request).
