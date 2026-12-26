%% ERM desktop panel. Owns all GTKGS widgets and handles their input.
-module(erm_panel).
-behaviour(gen_server).
-export([main/0, start/0, stop/0, status/0, show/1, start_link/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-ifdef(TEST).
-export([config/1, hover_action/4, pointer/5]).
-endif.

%% Release entry point. Do not call main/0 in the user's running VM.
main() ->
    nonode@nohost = node(),
    %% Register the dedicated supervisor as an OTP application so SIGTERM
    %% closes its renderer and releases the tray before distribution stops.
    ok = application:load({application,erm_panel_session,[
        {description,"ERM desktop panel"},{vsn,"1"},
        {applications,[kernel,stdlib]},{mod,{erm_panel_sup,[]}}]}),
    case application:start(erm_panel_session) of
        ok ->
            Ref = monitor(process,erm_panel_sup),
            receive
                {'DOWN',Ref,process,_,shutdown} -> init:stop();
                {'DOWN',Ref,process,_,normal} -> init:stop();
                {'DOWN',Ref,process,_,Reason} -> failed(Reason)
            end;
        {error,Reason} -> failed(Reason)
    end.

failed(Reason) ->
    io:format(standard_error,"ERM panel failed to start or stopped unexpectedly (~p)~n",[Reason]),
    init:stop(1).

%% Optional interactive start for an ERM shell with a running GTKGS stack.
start() ->
    case {whereis(?MODULE),whereis(gtkgs)} of
        {Pid,_} when is_pid(Pid) -> {ok,Pid};
        {_,undefined} -> {error,gtkgs_not_running};
        _ -> start_shared()
    end.

%% A failed supervisor start can also deliver an EXIT over the initial
%% link. Keep that link off the interactive caller, even during startup.
start_shared() ->
    {Pid,Ref} = spawn_monitor(fun() ->
        process_flag(trap_exit,true),
        Result = case erm_panel_sup:start_link(shared) of
            {ok,Sup} -> unlink(Sup), {ok,whereis(?MODULE)};
            {error,{shutdown,{failed_to_start_child,erm_panel_x11,Reason}}} ->
                {error,Reason};
            Error -> Error
        end,
        exit({panel_start,Result})
    end),
    receive
        {'DOWN',Ref,process,Pid,{panel_start,Reply}} -> Reply;
        {'DOWN',Ref,process,Pid,Why} -> {error,Why}
    end.

stop() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid)
    end.
status() ->
    case whereis(?MODULE) of
        undefined -> stopped;
        Pid -> gen_server:call(Pid,status)
    end.
show(Kind) when Kind =:= wifi; Kind =:= kdeconnect; Kind =:= clock; Kind =:= activity; Kind =:= menu; Kind =:= windows ->
    gen_server:cast(?MODULE,{open,Kind}).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).

init([]) ->
    process_flag(trap_exit,true),
    ok = gtknode4:await_ready(6000),
    monitor(process,gtkgs:server()),
    ok = erm_panel_x11:subscribe(),
    ok = erm_panel_sni:subscribe(),
    ok = erm_panel_kdeconnect:subscribe(),
    ok = erm_panel_hlwm:subscribe(),
    Opts = config(fun os:getenv/2),
    Db = erm_panel_clock:load(),
    Sampler = start_sampler(),
    self() ! pointer,
    self() ! minute,
    self() ! wifi_poll,
    Keyboard = erm_panel_keyboard:init(Opts),
    erlang:send_after(300,self(),keyboard_poll),
    {ok,times(#{config=>Opts,db=>Db,bars=>[],history=>[],items=>[],count=>0,
                keyboard=>Keyboard,
                kdeconnect=>erm_panel_kdeconnect:empty(),wifi=>#{state=>loading,rows=>[]},
                popup=>none,hover=>none,mask=>0,sampler=>Sampler,
                xi=>erm_panel_x11:buttons()})}.

config(Env) ->
    Platform = Env("PLATFORM",""),
    Phone = Platform =:= "pinephone" orelse Env("ERM_LAYOUT_PROFILE","") =:= "pinephone",
    %% The dock runs at GDK_SCALE=1. Reserve 48 logical pixels at 2x.
    {Default,Max} = if Phone -> {96,128}; Platform =:= "surface" -> {48,80}; true -> {38,80} end,
    Edge = case Env("ERM_PANEL_EDGE","top") of "bottom" -> bottom; _ -> top end,
    Zones = Env("ERM_PANEL_ZONES","Australia/Sydney,Asia/Kolkata,Europe/London,America/New_York"),
    #{edge=>Edge,phone=>Phone,height=>number(Env("ERM_PANEL_HEIGHT",""),34,Max,Default),
      primary=>number(Env("ERM_PANEL_PRIMARY",""),0,65535,0),
      zones=>lists:sublist(lists:uniq([string:trim(Z) || Z <-
          binary:split(unicode:characters_to_binary(Zones),<<",">>,[global]),Z=/= <<>>]),6)}.

number(Value,Low,High,Default) ->
    case string:to_integer(Value) of
        {V,[]} when V>=Low,V=<High -> V;
        _ -> Default
    end.

%% Keep collecting at 1 Hz even if GTK is busy. At most one batch can be
%% in the panel mailbox. Hold missed readings here for the minute graph.
start_sampler() ->
    Owner = self(),
    spawn_link(fun() -> sample(Owner,erm_panel_metrics:new(),[],true) end).

sample(Owner,State,Pending,Ready) ->
    Start = erlang:monotonic_time(millisecond),
    {M,New} = erm_panel_metrics:sample(State),
    Wait = max(50,1000+Start-erlang:monotonic_time(millisecond)),
    erlang:send_after(Wait,self(),tick),
    sampling(Owner,New,[M|lists:sublist(Pending,59)],Ready).

sampling(Owner,State,[_|_]=Batch,true) ->
    Owner ! {samples,self(),Batch},
    sampling(Owner,State,[],false);
sampling(Owner,State,Pending,Ready) ->
    receive
        stop -> ok;
        next -> sampling(Owner,State,Pending,true);
        tick -> sample(Owner,State,Pending,Ready)
    end.

%% GTKGS routes events to the widget creator. Only pass explicit refs to
%% the helper, never ownership. Collapse intervening paints to the latest
%% history instead of replaying one synchronous GTK transaction per tick.
paint(#{history:=[]}=S) -> S;
paint(#{bars:=[]}=S) -> S;
paint(#{painter:=_}=S) -> S#{repaint=>true};
paint(#{bars:=Bars,history:=History,popup:=P}=S) ->
    Targets = [maps:with([width,phone,meter,memory,net,keyboard_width],B) || B <- Bars],
    Activity = case P of #{kind:=activity} -> P; _ -> none end,
    Pid = spawn_link(fun() ->
        lists:foreach(fun(B) -> erm_panel_view:metrics(B,History) end,Targets),
        erm_panel_flyout:activity(Activity,History)
    end),
    S#{painter=>Pid,repaint=>false}.

%% Retire the writer before destroying its refs or removing the graph CSS.
cancel_paint(#{painter:=Pid}=S) ->
    exit(Pid,shutdown),
    receive {'EXIT',Pid,_} -> ok end,
    maps:without([painter,repaint],S);
cancel_paint(S) -> S.

times(#{db:=Db,config:=#{zones:=Ids}}=S) ->
    T = erlang:system_time(second),
    S#{now=>T,local=>erm_panel_clock:local(T),pins=>erm_panel_clock:pins(Db,T,Ids)}.

handle_call(status,_,#{bars:=Bars,history:=H,items:=Items,count:=N,popup:=P}=S) ->
    {reply,#{docks=>[maps:with([index,rect,xid,primary],B) || B <- Bars],
             windows=>case Bars of [Bar|_] -> maps:get(window_count,Bar,0); [] -> 0 end,
             samples=>length(H),status_notifiers=>length(Items),xembed=>N,
             kdeconnect=>maps:with([state,connected,available],maps:get(kdeconnect,S,#{})),
             keyboard=>maps:with([auto,status],maps:get(keyboard,S,#{})),
             wifi=>maps:with([state,strength,interface,busy],maps:get(wifi,S,#{})),
             painting=>maps:is_key(painter,S),repaint=>maps:get(repaint,S,false),
             overlay=>case P of none -> none; _ -> maps:get(kind,P) end},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({open,Kind},S) -> {noreply,toggle(Kind,focused(S),S)};
handle_cast(_,S) -> {noreply,S}.

handle_info({panel_desktop,Ds},S) -> {noreply,desktop(Ds,S)};
handle_info({panel_hook,Hook},S) when Hook=:=quit; Hook=:=reload -> {stop,normal,S};
handle_info({panel_hook,Kind},S) when Kind=:=clock; Kind=:=activity; Kind=:=kdeconnect; Kind=:=wifi ->
    {noreply,toggle(Kind,focused(S),S)};
handle_info(keyboard_poll,#{keyboard:=Keyboard}=S) ->
    Next = keyboard(erm_panel_keyboard:poll(Keyboard),S),
    erlang:send_after(300,self(),keyboard_poll),
    {noreply,Next};
handle_info(wifi_poll,S) -> {noreply,erm_panel_wifi:poll(S)};
handle_info({wifi_result,Pid,Result},S) -> {noreply,erm_panel_wifi:finish(S,Pid,Result)};
handle_info({'EXIT',Pid,_},#{wifi_job:={Pid,_}}=S) ->
    {noreply,erm_panel_wifi:finish(S,Pid,{error,unavailable})};
handle_info({panel_kdeconnect,View},#{bars:=Bars,popup:=P}=S) ->
    Updated = [erm_panel_devices:update(B,View) || B <- Bars],
    {noreply,S#{kdeconnect=>View,bars=>Updated,popup=>erm_panel_devices:refresh(P,View)}};
handle_info({panel_items,Items},#{items:=Items}=S) -> {noreply,S};
handle_info({panel_items,Items},S) -> {noreply,schedule_tray(S#{items=>Items})};
handle_info({panel_xembed,N},#{count:=N}=S) -> {noreply,S};
handle_info({panel_xembed,N},S) -> {noreply,schedule_tray(S#{count=>N})};
handle_info({timeout,Ref,measure_titles},#{bars:=Bars}=S) ->
    {noreply,S#{bars=>[erm_panel_view:measure(Ref,B) || B <- Bars]}};
handle_info(refresh_tray,S) ->
    Page = case primary(S) of none -> 0; Bar -> maps:get(page,Bar) end,
    {noreply,tray(maps:remove(tray_pending,S),Page)};
handle_info({panel_menu,Key,[_|_]=Rows},#{items:=Items}=S) ->
    case lists:any(fun(#{id:=K}) -> Key=:=K end,Items) of
        true -> {noreply,open({sni,Key,Rows},primary(S),true,S)};
        false -> {noreply,S}
    end;
%% A live code load leaves the old sampler in its local loop. Replace it
%% once. Queued single samples from its PID are stale, but keep all input.
handle_info({sample,Pid,_},#{sampler:=Pid}=S) ->
    Pid ! stop,
    {noreply,S#{sampler=>start_sampler(),history=>[]}};
handle_info({samples,Pid,Batch},#{sampler:=Pid,history:=Old}=S) ->
    Pid ! next,
    {noreply,paint(S#{history=>lists:sublist(Batch++Old,60)})};
handle_info({'EXIT',Pid,Reason},#{painter:=Pid,repaint:=Again}=S) ->
    Next = maps:without([painter,repaint],S),
    case Reason of
        normal when Again -> {noreply,paint(Next)};
        normal -> {noreply,Next};
        _ ->
            logger:warning("ERM panel metric update failed: ~P",[Reason,6]),
            {noreply,Next}
    end;
handle_info(minute,S) ->
    #{bars:=Bars,popup:=P,local:=Local,pins:=Pins} = Next = times(S),
    erlang:send_after(60010-erlang:system_time(millisecond) rem 60000,self(),minute),
    Timed = [erm_panel_view:clocks(B,Local,Pins) || B <- Bars],
    {noreply,Next#{bars=>Timed,popup=>erm_panel_flyout:tick(P,Next)}};
handle_info(pointer,#{mask:=Old,popup:=Popup}=S) ->
    Watch = case Popup of none -> none; _ -> Old end,
    {X,Y,Mask,Target} = erm_panel_x11:pointer(Watch),
    Next = pointer(X,Y,Mask,Target,S),
    Delay = case Next of #{popup:=none,hover:=none} -> 95; _ -> 45 end,
    erlang:send_after(Delay,self(),pointer),
    {noreply,Next};
handle_info({panel_button,Id,Button,_X,_Y},#{popup:=#{xid:=Id,pinned:=false}=P}=S)
  when Button=:=1 ->
    {noreply,S#{popup=>erm_panel_flyout:pin(P)}};
handle_info({panel_button,_,Button,X,Y},S) -> {noreply,press(Button,X,Y,S)};
handle_info({gtkgs,_,click,Action,_},S) -> {noreply,click(Action,S)};
handle_info({gtkgs,_,keypress,{wifi,T,connect},['Return'|_]},S) ->
    {noreply,click({wifi,T,connect},S)};
handle_info({gtkgs,_,change,search,[#{text:=T}]},#{popup:=P}=S) ->
    {noreply,S#{popup=>erm_panel_flyout:search(P,T,S)}};
handle_info({gtkgs,_,keypress,_,[escape|_]},S) -> {noreply,close(S)};
handle_info({gtkgs,Ref,Event,_,_},#{popup:=#{win:=Ref}}=S)
  when Event=:=destroy; Event=:=hidden -> {noreply,close(S)};
handle_info({'DOWN',_,process,_,Why},S) -> {stop,{renderer_down,Why},S};
handle_info({'EXIT',Pid,Reason},#{sampler:=Pid}=S) -> {stop,{sampler_down,Reason},S};
handle_info(_,S) -> {noreply,S}.

terminate(_,#{sampler:=Pid}=S) ->
    Pid ! stop,
    erm_panel_wifi:stop(S),
    try teardown(S) catch _:_ -> ok end,
    [try gtkgs:remove_stylesheet(K) catch _:_ -> ok end ||
     K <- [erm_panel_style,erm_panel_tray,erm_panel_graph]],
    ok.

desktop([],S) ->
    {W,H} = erm_panel_x11:screen(),
    desktop([#{index=>0,rect=>{0,0,W,H},tags=>[],title=><<>>,focused=>true}],S);
desktop(Ds,#{bars:=Bars,config:=#{primary:=Pref}=Config,
             local:=Local,pins:=Pins}=S0) ->
    Capacity = erm_panel_view:style(Ds,maps:get(styled_tags,S0,0)),
    S = S0#{styled_tags=>Capacity},
    Old = [{I,R} || #{index:=I,monitor:=#{rect:=R}} <- Bars],
    New = [{I,R} || #{index:=I,rect:=R} <- Ds],
    case Old=:=New of
        true ->
            Updated = lists:zipwith(fun erm_panel_view:update/2,Bars,Ds),
            P = erm_panel_flyout:windows(maps:get(popup,S),Ds),
            S#{bars=>Updated,popup=>P};
        false ->
            Reset = teardown(S),
            First = case lists:keymember(Pref,1,New) of true -> Pref; false -> element(1,hd(New)) end,
            Built = [erm_panel_view:wifi(
                       erm_panel_devices:update(erm_panel_view:open(D,Config,I=:=First),
                                                maps:get(kdeconnect,S)),
                       maps:get(wifi,S,#{state=>loading})) || #{index:=I}=D <- Ds],
            Ready = tray(Reset#{bars=>Built},0),
            Timed = [erm_panel_view:keyboard(erm_panel_view:clocks(B,Local,Pins),
                                             maps:get(keyboard,S)) || B <- maps:get(bars,Ready)],
            [erm_panel_view:show(B) || B <- Timed],
            paint(Ready#{bars=>Timed})
    end.

teardown(#{bars:=Bars}=S) ->
    Reset = close(cancel_paint(S)),
    erm_panel_x11:detach(),
    [gtkgs:destroy(Win) || #{win:=Win} <- Bars],
    Reset#{bars=>[]}.

%% A burst of notifier changes needs a single paint. Input already in the
%% mailbox can run before the next frame, even with animated tray icons.
schedule_tray(#{tray_pending:=true}=S) -> S;
schedule_tray(S) ->
    erlang:send_after(16,self(),refresh_tray),
    S#{tray_pending=>true}.

tray(#{bars:=Bars,items:=Items,count:=N}=S,Page) ->
    Total = length(Items)+N,
    S#{bars=>[erm_panel_view:tray(B#{tray_total=>Total},Items,N,Page) || B <- Bars]}.
primary(#{bars:=Bars}) ->
    case [B || #{primary:=true}=B <- Bars] of [B] -> B; [] -> none end.
focused(#{bars:=Bars}=S) ->
    case [B || #{monitor:=#{focused:=true}}=B <- Bars] of [B|_] -> B; [] -> primary(S) end.

keyboard(Keyboard,#{keyboard:=Keyboard}=S) -> S;
keyboard(Keyboard,#{bars:=Bars}=S) ->
    S#{keyboard=>Keyboard,bars=>[erm_panel_view:keyboard(B,Keyboard) || B <- Bars]}.

%% These two buttons never replace a pinned flyout or transfer its focus.
click({keyboard,Action},#{keyboard:=Keyboard}=S) when Action=:=toggle; Action=:=automatic ->
    keyboard(erm_panel_keyboard:action(Action,Keyboard),S);
click({open,I,Kind},#{bars:=Bars}=S) ->
    case [B || #{index:=Index}=B <- Bars,I=:=Index] of
        [B] -> toggle(Kind,B,S);
        _ -> S
    end;
click(close,S) -> close(S);
click({wifi,T,advanced},#{popup:=#{kind:=wifi,wifi_token:=T}}=S) ->
    dispatch(["spawn","/usr/bin/nm-connection-editor"],S);
click({wifi,T,Action},S) -> erm_panel_wifi_ui:click(T,Action,S);
click({device_page,D},#{popup:=P}=S) -> S#{popup=>erm_panel_devices:turn(P,D)};
click({kdeconnect,refresh},#{popup:=#{kind:=kdeconnect}}=S) ->
    erm_panel_kdeconnect:action(refresh),S;
click({kdeconnect,V,{_,Id}=Action},#{popup:=#{kind:=kdeconnect,visible_devices:=Rows},
                                    kdeconnect:=#{version:=V}}=S) ->
    case lists:any(fun(#{id:=I}) -> I=:=Id end,Rows) of
        true ->
            %% Release X focus before opening the desktop file chooser.
            Next = case Action of {file,_} -> close(S); _ -> S end,
            erm_panel_kdeconnect:action(V,Action),
            Next;
        false -> S
    end;
click({use,I,Name},S) -> erm_panel_hlwm:use(I,Name),close(S);
click({turn,Delta},#{popup:=P}=S) ->
    S#{popup=>erm_panel_flyout:turn(P,Delta)};
click({recent,I,Id},#{bars:=Bars}=S) ->
    case lists:any(fun
        (#{index:=Index,recent:=Rows}) when Index=:=I -> lists:keymember(Id,1,Rows);
        (_) -> false
    end,Bars) of
        true -> dispatch(["jumpto",Id],S);
        false -> S
    end;
click({jump,Id},#{popup:=#{kind:=windows,window_rows:=Refs}}=S) ->
    case lists:any(fun(#{item:=#{id:=X}}) -> X=:=Id end,Refs) of
        true -> dispatch(["jumpto",Id],S);
        false -> S
    end;
click({spawn,Args},S) -> dispatch(["spawn"|Args],S);
click(windows,#{config:=#{phone:=true}}=S) ->
    case focused(S) of none -> S; B -> toggle(windows,B,S) end;
click(windows,S) -> click({spawn,[erm_panel_flyout:tool("erm-menu"),"launch","windows"]},S);
click(next_tray,S) -> tray(close(S),maps:get(page,primary(S))+1);
click({activate,Id},S) ->
    {X,Y,_} = erm_panel_x11:pointer(),
    erm_panel_sni:action(Id,activate,X,Y),close(S);
click({item,Key,Id},S) -> erm_panel_sni:click(Key,Id),close(S);
click(_,S) -> S.

%% Release any pinned overlay focus before asking HLWM to focus a client
%% or starting a password picker that captures the current input target.
dispatch(Args,S) ->
    Closed = close(S),
    spawn(fun() -> erm_panel_hlwm:command(Args) end),
    Closed.

toggle(K,#{index:=I},#{popup:=#{index:=I,kind:=K,pinned:=false}=P}=S) ->
    S#{popup=>erm_panel_flyout:pin(P)};
toggle(K,#{index:=I},#{popup:=#{index:=I,kind:=K}}=S) ->
    (close(S))#{hover=>{blocked,{I,K}}};
toggle(K,B,S) -> open(K,B,true,S).

open(_,none,_,S) -> S;
open(windows,B,Pin,S) when not is_map_key(anchor,B) ->
    open(windows,B#{anchor=>erm_panel_view:count_anchor(B)},Pin,S);
open(K,B,Pin,S) ->
    Next = close(S),
    Open = Next#{popup=>erm_panel_flyout:open(K,B,Pin,Next),hover=>none},
    case K of
        activity -> paint(Open);
        wifi -> erm_panel_wifi:opened(Open);
        _ -> Open
    end.

close(#{popup:=P}=S0) ->
    S = case P of #{kind:=activity} -> cancel_paint(S0); _ -> S0 end,
    erm_panel_flyout:close(P),
    %% Suppress a reopen only while the pointer is still on the trigger.
    %% Escape from elsewhere must allow the very next hover, even if the
    %% pointer returns before another poll.
    Hold = case {P,maps:get(hover,S,none)} of
        {none,_} -> blocked;
        {_,{over,Key}} -> {blocked,Key};
        _ -> none
    end,
    S#{popup=>none,hover=>Hold}.

locate(X,Y,#{bars:=Bars}) ->
    case [{B,Hit} || B <- Bars,Hit <- [erm_panel_view:hit(B,X,Y)],Hit=/=outside] of
        [] -> {none,outside};
        [First|_] -> First
    end.

press(Button,X,Y,S) ->
    case locate(X,Y,S) of
        {_,{icon,Id}} when Button>=2,Button=<5 ->
            Action = element(Button-1,{secondary,menu,up,down}),
            erm_panel_sni:action(Id,Action,X,Y),close(S);
        _ -> S
    end.

%% A separate keyboard may overlap the tray or extend beyond the popup.
%% Keep only its owning popup open and never dispatch these taps to the tray.
pointer(_,_,Mask,{keyboard,Owner},#{popup:=Popup}=S) ->
    Next = S#{mask=>Mask,hover=>none},
    case Popup of
        none -> Next;
        #{xid:=Owner} -> Next;
        _ -> close(Next)
    end;
pointer(X,Y,Mask,Target,#{mask:=Old,xi:=Xi,popup:=Popup}=S) ->
    New = Mask band (bnot Old) band 16#700,
    Inside = case Popup of #{xid:=Target} -> true; _ -> false end,
    %% Never hover or click through a keyboard covering a bottom dock.
    {Bar,Hit} = case locate(X,Y,S) of
        {#{xid:=Target},_}=Over -> Over;
        _ -> {none,outside}
    end,
    Next = S#{mask=>Mask},
    case {Inside,Hit,New} of
        {false,keyboard,_} -> Next#{hover=>none};
        {false,outside,Bits} when Bits=/=0 -> close(Next);
        {true,_,256} when not Xi -> Next#{popup=>erm_panel_flyout:pin(Popup)};
        {false,_,Bits} when not Xi, Bits>=512 -> press(if Bits>=1024 -> 3; true -> 2 end,X,Y,Next);
        _ -> hover(Bar,Hit,Inside,X,Next)
    end.

%% A single dwell timer serves all controls and monitors. The popup touches
%% its trigger edge. A short grace period also covers diagonal pointer paths.
hover(_,_,true,_,S) -> S#{hover=>none};
hover(#{index:=I}=Bar,K,false,X,#{popup:=#{kind:=K,index:=I,pinned:=false}=P}=S) ->
    S#{popup=>erm_panel_flyout:follow(P,Bar,X),hover=>{over,{I,K}}};
hover(Bar,Hit,false,X,#{popup:=Popup,hover:=H}=S) ->
    Key = case Hit of
        K when K=:=menu; K=:=windows; K=:=activity; K=:=clock; K=:=kdeconnect ->
            {maps:get(index,Bar),K};
        _ -> none
    end,
    case hover_action(Key,Popup,H,erlang:monotonic_time(millisecond)) of
        preview -> open(Hit,Bar#{anchor=>X},false,S);
        dismiss -> (close(S))#{hover=>none};
        State -> S#{hover=>State}
    end.

hover_action({I,K}=Key,#{index:=I,kind:=K},_,_) -> {over,Key};
hover_action(_,#{pinned:=true},_,_) -> none;
hover_action(none,none,_,_) -> none;
hover_action(none,_,{leave,T},Now) when Now-T>=210 -> dismiss;
hover_action(none,_,{leave,_}=Leaving,_) -> Leaving;
hover_action(none,_,_,Now) -> {leave,Now};
hover_action(Key,none,{blocked,Key}=Hold,_) -> Hold;
hover_action(Key,_,{wait,Key,T},Now) when Now-T>=160 -> preview;
hover_action(Key,_,{wait,Key,_}=Waiting,_) -> Waiting;
hover_action(Key,_,_,Now) -> {wait,Key,Now}.
