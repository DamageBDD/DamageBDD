%%% X11 desktop integration for GTKGS. GTK keeps ownership of its windows.
%%% This process owns only the two selection windows and XEmbed sockets.
-module(erm_panel_x11).
-behaviour(gen_server).

-export([start_link/0, subscribe/0, screen/0, pointer/0, pointer/1, buttons/0, find_window/1, find_window/2,
         dock/3, overlay/2, move_resize/2, focus/1, unfocus/1, tray/3, tray/4, detach/0, keyboard/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([strut/3, pointer_sample/3, keyboard_value/1]).
-endif.

-import(erm_panel_x11_wire, [send/4, ask/4]).
-define(STRUCTURE, (1 bsl 17)).
-define(SUBSTRUCTURE, ((1 bsl 19) bor (1 bsl 20))).
-define(PROPERTY, (1 bsl 22)).
-define(CARDINAL, 6).
-define(WINDOW, 33).
-define(ATOM, 4).
-define(MAX_ICONS, 128).
-define(BACKGROUND, 16#ff101823).

-record(slot, {icon, frame, visible}).
-record(state, {c, atoms, root, instance, xi, owner = 0, next = 1, icons = [],
                tray = undefined, subscribers = #{}, windows = #{}, previous = #{},
                checking = #{}}).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
subscribe() -> call(subscribe).
screen() -> call(screen).
pointer() ->
    {X,Y,Mask,_} = pointer(none),
    {X,Y,Mask}.
pointer(OldMask) -> call({pointer,OldMask}).
buttons() -> call(buttons).
keyboard(Action) -> call({keyboard,Action}).
find_window(Instance) -> call({find,iolist_to_binary(Instance)}).
dock(Xid,Rect,Edge) when Edge =:= top; Edge =:= bottom -> call({place,Xid,Rect,Edge}).
overlay(Xid,Rect) -> call({place,Xid,Rect,overlay}).
move_resize(Xid,Rect) -> call({place,Xid,Rect,move}).
focus(Xid) -> call({focus,Xid}).
unfocus(Xid) -> call({unfocus,Xid}).
tray(Xid,Rect,Size) -> tray(Xid,Rect,Size,0).
tray(Xid,Rect,Size,Offset) when is_integer(Size), Size > 0, Size =< 256,
                                is_integer(Offset), Offset >= 0 ->
    call({tray,{Xid,Rect,Size,Offset}}).
detach() -> call({tray,undefined}).
call(Req) -> gen_server:call(?MODULE,Req,4000).

init([]) ->
    process_flag(trap_exit,true),
    try erm_panel_x11_wire:open() of
        C -> init_display(C)
    catch
        error:{x11_setup_failed,_}=Reason -> {error,Reason}
    end.

init_display(C) ->
    #{root:=Root,screen:=Screen} = C,
    Atoms = atoms(C, integer_to_binary(Screen)),
    {Instance,S} = allocate(#state{c=C,root=Root,atoms=Atoms}),
    hidden(C,Instance,Root),
    case claim_instance(C,Instance,maps:get(instance,Atoms),20) of
        false ->
            erm_panel_x11_wire:close(C),
            {error,already_running};
        true -> {ok,try_tray(S#state{instance=Instance,xi=xinput(C)})}
    end.

atoms(C, Screen) ->
    Names = [{instance, <<"_ERM_PANEL_S",Screen/binary>>},
             {selection, <<"_NET_SYSTEM_TRAY_S",Screen/binary>>},
             {manager, <<"MANAGER">>}, {opcode, <<"_NET_SYSTEM_TRAY_OPCODE">>},
             {orientation, <<"_NET_SYSTEM_TRAY_ORIENTATION">>},
             {icon_size, <<"_NET_SYSTEM_TRAY_ICON_SIZE">>},
             {visual, <<"_NET_SYSTEM_TRAY_VISUAL">>}, {colors, <<"_NET_SYSTEM_TRAY_COLORS">>},
             {xembed, <<"_XEMBED">>}, {info, <<"_XEMBED_INFO">>},
             {keyboard, <<"_ERM_VIRTUAL_KEYBOARD">>},
             {kb_policy, <<"_ERM_KEYBOARD_POLICY">>}, {kb_next, <<"_ERM_KEYBOARD_NEXT">>},
             {kb_status, <<"_ERM_KEYBOARD_STATUS">>}, {kb_request, <<"_ERM_KEYBOARD_REQUEST">>},
             {type, <<"_NET_WM_WINDOW_TYPE">>}, {dock, <<"_NET_WM_WINDOW_TYPE_DOCK">>},
             {motif, <<"_MOTIF_WM_HINTS">>}, {desktop, <<"_NET_WM_DESKTOP">>},
             {state, <<"_NET_WM_STATE">>}, {sticky, <<"_NET_WM_STATE_STICKY">>},
             {above, <<"_NET_WM_STATE_ABOVE">>}, {taskbar, <<"_NET_WM_STATE_SKIP_TASKBAR">>},
             {pager, <<"_NET_WM_STATE_SKIP_PAGER">>}, {strut, <<"_NET_WM_STRUT">>},
             {partial, <<"_NET_WM_STRUT_PARTIAL">>}],
    maps:from_list([{K,erm_panel_x11_wire:intern(C,V)} || {K,V} <- Names]).

handle_call(subscribe,{Pid,_},S=#state{subscribers=Subs}) ->
    Pid ! {panel_xembed,count(S)},
    case maps:is_key(Pid,Subs) of
        true -> {reply,ok,S};
        false -> {reply,ok,S#state{subscribers=Subs#{Pid=>monitor(process,Pid)}}}
    end;
handle_call(screen,_,S) -> {reply,screen_size(S),S};
handle_call(buttons,_,S) -> {reply,S#state.xi =/= undefined,S};
handle_call({keyboard,Action},_,S) -> {reply,keyboard_action(Action,S),S};
handle_call({pointer,OldMask},_,S=#state{c=C,root=Root,atoms=A,windows=Windows}) ->
    Packet = ask(C,query_pointer,0,<<Root:32/native>>),
    Lookup = fun
        (Id) when is_map_key(Id,Windows) -> none;
        (Id) -> property(C,Id,maps:get(keyboard,A),?WINDOW,1)
    end,
    {reply,pointer_sample(Packet,OldMask,Lookup),S};
handle_call({find,Instance},_,S=#state{c=C}) ->
    {reply,find_window(C,Instance),S};
handle_call({place,Id,Rect,Mode},_,S=#state{c=C,windows=Windows}) ->
    case valid_rect(Rect) andalso valid_id(Id,S) of
        true ->
            case Mode of
                move -> configure(C,Id,Rect);
                _ ->
                    select(C,Id,?STRUCTURE),
                    buttons(C,Id,S#state.xi),
                    place(S,Id,Rect,Mode)
            end,
            %% Ensure GTK's subsequent map on its separate connection sees
            %% the geometry and properties, even with a busy X server.
            case geometry(C,Id) of
                {error,_} -> {reply,{error,no_window},S};
                _ ->
                    New = case {Mode,maps:find(Id,Windows)} of
                        {move,{ok,{_,Old}}} -> Windows#{Id=>{Rect,Old}};
                        {move,error} -> Windows;
                        _ -> Windows#{Id=>{Rect,Mode}}
                    end,
                    {reply,ok,S#state{windows=New}}
            end;
        false -> {reply,{error,bad_geometry},S}
    end;
handle_call({focus,Id},_,S=#state{c=C,windows=Windows,previous=Previous}) ->
    case maps:find(Id,Windows) of
        {ok,{_,overlay}} ->
            case get_focus(C) of
                {Id,_} -> {reply,ok,S};
                Before ->
                    set_focus(C,Id,1),
                    {reply,ok,S#state{previous=Previous#{Id=>Before}}}
            end;
        _ -> {reply,{error,not_overlay},S}
    end;
handle_call({unfocus,Id},_,S=#state{c=C,previous=Previous}) ->
    %% A click outside may already have focused a different application.
    case maps:take(Id,Previous) of
        {{Before,Revert},Rest} ->
            case get_focus(C) of
                {Id,_} -> set_focus(C,Before,Revert);
                _ -> ok
            end,
            {reply,ok,S#state{previous=Rest}};
        error -> {reply,ok,S}
    end;
handle_call({tray,Tray},_,S) ->
    case valid_tray(Tray,S) of
        true ->
            Next = set_tray(S,Tray),
            barrier(S#state.c),
            {reply,ok,Next};
        false -> {reply,{error,bad_tray},S}
    end;
handle_call(_,_,S) -> {reply,{error,bad_request},S}.

handle_cast(_,S) -> {noreply,S}.
handle_info({'EXIT',Reader,Why},S=#state{c=#{reader:=Reader}}) -> {stop,{x11_reader,Why},S};
handle_info({x11_closed,Socket,Why},S=#state{c=#{socket:=Socket}}) -> {stop,{x11_closed,Why},S};
handle_info({x11_event,Socket,Packet},S=#state{c=#{socket:=Socket}}) -> {noreply,event(Packet,S)};
handle_info({check_dock,Id,Attempt},S) -> {noreply,check_dock(Id,Attempt,S)};
handle_info({'DOWN',Ref,process,Pid,_},S=#state{subscribers=Subs}) ->
    case maps:find(Pid,Subs) of
        {ok,Ref} -> {noreply,S#state{subscribers=maps:remove(Pid,Subs)}};
        _ -> {noreply,S}
    end;
handle_info(try_tray,S=#state{owner=0}) -> {noreply,try_tray(S)};
%% Asynchronous void requests can race with the destruction of a client.
handle_info(_,S) -> {noreply,S}.

terminate(_,S=#state{c=C,root=Root,atoms=A,instance=Instance}) ->
    try
        case owner(C,maps:get(instance,A)) of
            Instance ->
                delete_prop(C,Root,maps:get(kb_next,A)),
                delete_prop(C,Root,maps:get(kb_policy,A));
            _ -> ok
        end,
        release(S),
        barrier(C)
    catch _:_ -> ok
    after erm_panel_x11_wire:close(C)
    end.

barrier(C) -> _ = ask(C,get_input_focus,0,<<>>), ok.

%% QueryPointer identifies the actual root child even if an overlay moved
%% to make room for the keyboard. Only a new button press with an open
%% popup needs a property lookup. Use none when there is no popup.
pointer_sample(<<_:96,Child:32/native,X:16/signed-native,Y:16/signed-native,
                 _:32,Mask:16/native,_/binary>>, OldMask, Lookup) ->
    Target = case Child =/= 0 andalso OldMask =/= none andalso
                  (Mask band (bnot OldMask) band 16#700) =/= 0 of
        true ->
            case Lookup(Child) of
                <<1,32,_:48,?WINDOW:32/native,0:32,1:32/native,_:96,Owner:32/native>>
                  when Owner =/= 0, Owner =/= Child -> {keyboard,Owner};
                _ -> Child
            end;
        false -> Child
    end,
    {X,Y,Mask,Target}.

get_focus(C) ->
    <<1,Revert,_:48,Id:32/native,_/binary>> = ask(C,get_input_focus,0,<<>>),
    {Id,Revert}.

set_focus(C,Id,Revert) ->
    send(C,set_input_focus,Revert,<<Id:32/native,0:32>>),
    barrier(C).

valid_rect({X,Y,W,H}) ->
    is_integer(X) andalso abs(X) < 32768 andalso is_integer(Y) andalso abs(Y) < 32768
        andalso is_integer(W) andalso W > 0 andalso W < 65536
        andalso is_integer(H) andalso H > 0 andalso H < 65536;
valid_rect(_) -> false.

valid_id(Id,#state{root=Root,instance=Instance,owner=Owner}) ->
    is_integer(Id) andalso Id > 0 andalso Id < 16#20000000 andalso
        Id =/= Root andalso Id =/= Instance andalso Id =/= Owner.

%% Also used by short-lived GTKGS windows before the WM reparents them.
find_window(#{root:=Root}=C,Instance) ->
    <<_:256,Children/binary>> = ask(C,query_tree,0,<<Root:32/native>>),
    Xids = lists:reverse([Id || <<Id:32/native>> <= Children]),
    find_instance(C,Xids,Instance).

find_instance(_,[],_) -> {error,not_found};
find_instance(C,[Id|More],Instance) ->
    Length = byte_size(Instance),
    case property(C,Id,67,31,128) of
        <<1,8,_:240,Instance:Length/binary,0,_/binary>> -> {ok,Id};
        _ -> find_instance(C,More,Instance)
    end.

screen_size(#state{c=C,root=Root}) ->
    <<_:128,W:16/native,H:16/native,_/binary>> = geometry(C,Root),
    {W,H}.

geometry(C,Id) -> ask(C,get_geometry,0,<<Id:32/native>>).
property(C,Id,Key,Type,Limit) ->
    ask(C,get_property,0,<<Id:32/native,Key:32/native,Type:32/native,0:32,Limit:32/native>>).

prop(C,Id,Key,Type,Values) ->
    Data = << <<N:32/native>> || N <- Values >>,
    send(C,change_property,0,<<Id:32/native,Key:32/native,Type:32/native,32,0:24,
                               (length(Values)):32/native,Data/binary>>).

delete_prop(C,Id,Key) -> send(C,delete_property,0,<<Id:32/native,Key:32/native>>).

%% A private GTKGS renderer may own the focused field. Exchange only
%% visibility and policy, never text, key events or an application PID.
keyboard_action({auto,On,Edge,H},S=#state{c=C,atoms=A,root=Root})
  when is_boolean(On), (Edge =:= top orelse Edge =:= bottom), is_integer(H), H>=0, H=<128 ->
    Enable = case On of true -> 1; false -> 0 end,
    Insets = case Edge of top -> [H,0]; bottom -> [0,H] end,
    delete_prop(C,Root,maps:get(kb_next,A)),
    prop(C,Root,maps:get(kb_policy,A),?CARDINAL,[Enable|Insets]),
    keyboard_action(poll,S);
keyboard_action(Action,S=#state{c=C}) when Action =:= poll; Action =:= toggle ->
    {Focus,_} = get_focus(C),
    case keyboard_pending(Action,keyboard_target(Focus,S),S) of
        {error,_}=Error -> Error;
        {_,Status} when Action =:= poll -> Status;
        {Id,Status} ->
            %% Do not forward a tap to a window that just lost focus.
            case get_focus(C) of
                {Focus,_} -> keyboard_toggle(Id,Status,S);
                _ -> {error,focus_changed}
            end
    end;
keyboard_action(_,_) -> {error,bad_request}.

keyboard_target(Id,S=#state{root=Root}) when Id =< 1; Id =:= Root -> keyboard_next(S);
keyboard_target(Id,S=#state{c=C,root=Root}) ->
    case keyboard_field(Id,S) of
        none ->
            %% A GTK focus proxy can be a child of the actual toplevel.
            case ask(C,query_tree,0,<<Id:32/native>>) of
                <<1,_:56,Root:32/native,Parent:32/native,_/binary>> when Parent > 1, Parent =/= Root ->
                    case keyboard_field(Parent,S) of
                        none -> keyboard_next(S);
                        Field -> Field
                    end;
                <<1,_:56,Root:32/native,Root:32/native,_/binary>> -> keyboard_next(S);
                _ -> {error,no_window}
            end;
        Field -> Field
    end.

keyboard_field(Id,#state{c=C,atoms=A}) ->
    case keyboard_value(property(C,Id,maps:get(kb_status,A),?CARDINAL,1)) of
        1 -> {Id,hidden};
        2 -> {Id,visible};
        Other -> Other
    end.

keyboard_next(#state{c=C,atoms=A,root=Root}) ->
    case keyboard_value(property(C,Root,maps:get(kb_next,A),?CARDINAL,1)) of
        none -> {Root,idle};
        1 -> {Root,armed};
        _ -> {error,bad_keyboard_next}
    end.

keyboard_value(<<1,0,_:16,0:128,_:96>>) -> none;
keyboard_value(<<1,32,_:16,1:32/native,?CARDINAL:32/native,0:32,1:32/native,_:96,N:32/native>>)
  when N =:= 1; N =:= 2 -> N;
keyboard_value({error,_}) -> {error,no_window};
keyboard_value(_) -> {error,bad_keyboard_status}.

%% A second tap can arrive before GTKGS consumes the first request.
%% Reverse that intent. A normal poll always reports the actual field.
keyboard_pending(toggle,{Id,Status}=Target,#state{c=C,atoms=A})
  when Status =:= hidden; Status =:= visible ->
    case keyboard_value(property(C,Id,maps:get(kb_request,A),?CARDINAL,1)) of
        none -> Target;
        1 -> {Id,visible};
        2 -> {Id,hidden};
        Error -> Error
    end;
keyboard_pending(_,Target,_) -> Target.

keyboard_toggle(Id,Status,#state{c=#{socket:=Socket}=C,root=Root,atoms=A}) ->
    Next = maps:get(kb_next,A),
    {Seq,Result} = case Status of
        idle -> {prop(C,Root,Next,?CARDINAL,[1]),armed};
        armed -> {delete_prop(C,Root,Next),idle};
        _ ->
            delete_prop(C,Root,Next),
            {Command,Pending} = case Status of hidden -> {1,visible}; visible -> {2,hidden} end,
            {prop(C,Id,maps:get(kb_request,A),?CARDINAL,[Command]),Pending}
    end,
    %% ChangeProperty has no success reply. Collect a raced BadWindow
    %% before claiming success. The next poll reads the renderer's status.
    barrier(C),
    receive {x11_error,Socket,Seq,_} -> {error,no_window} after 0 -> Result end.

configure(C,Id,{X,Y,W,H}) ->
    send(C,configure_window,0,<<Id:32/native,15:16/native,0:16,X:32/native,Y:32/native,W:32/native,H:32/native>>).

%% Combine a burst of ConfigureNotify events into one check of the live
%% geometry. Never apply root coordinates inside a WM's decoration frame.
%% Bound retries if GTK or the WM insists on a conflicting minimum size.
check_dock(Id,Attempt,S=#state{windows=Wins,c=C,root=Root,checking=Checks}) ->
    Done = S#state{checking=maps:remove(Id,Checks)},
    case maps:find(Id,Wins) of
        {ok,{Rect,Mode}} when Mode =/= overlay, Attempt < 3 ->
            case geometry(C,Id) of
                <<_:96,X:16/signed-native,Y:16/signed-native,W:16/native,H:16/native,_/binary>>
                  when {X,Y,W,H} =/= Rect ->
                    case ask(C,query_tree,0,<<Id:32/native>>) of
                        <<_:96,Root:32/native,_/binary>> ->
                            configure(C,Id,Rect),
                            erlang:send_after(100 bsl Attempt,self(),{check_dock,Id,Attempt+1}),
                            S;
                        _ -> Done
                    end;
                _ -> Done
            end;
        _ -> Done
    end.

select(C,Id,Mask) -> send(C,change_window_attributes,0,<<Id:32/native,2048:32/native,Mask:32/native>>).

%% Unlike the exclusive core ButtonPress mask, XI2 permits GTK and ERM
%% to receive the same clicks. Subscribe only on ERM's panel and flyouts.
xinput(C) ->
    case ask(C,query_extension,0,<<15:16/native,0:16,"XInputExtension",0>>) of
        <<_:64,1,Op,_/binary>> ->
            case ask(C,Op,47,<<2:16/native,0:16>>) of
                <<_:64,2:16/native,_/binary>> -> Op;
                _ -> undefined
            end;
        _ -> undefined
    end.

buttons(_,_,undefined) -> ok;
buttons(C,Id,Xi) -> send(C,Xi,46,<<Id:32/native,1:16/native,0:16,1:16/native,1:16/native,16,0:24>>).

place(#state{c=C,atoms=A},Id,Rect,overlay) ->
    send(C,change_window_attributes,0,<<Id:32/native,512:32/native,1:32/native>>),
    Motif = maps:get(motif,A),
    prop(C,Id,Motif,Motif,[2,0,0,0,0]),
    configure(C,Id,Rect);
place(S=#state{c=C,atoms=A},Id,Rect,Edge) ->
    {_,RootH} = screen_size(S),
    [L,R,T,B|_] = Full = strut(Rect,Edge,RootH),
    Motif = maps:get(motif,A),
    prop(C,Id,Motif,Motif,[2,0,0,0,0]),
    prop(C,Id,35,35,[1,0,0,0,0,0,0,0,0]), % WM_HINTS InputHint = False
    prop(C,Id,maps:get(type,A),?ATOM,[maps:get(dock,A)]),
    prop(C,Id,maps:get(desktop,A),?CARDINAL,[16#ffffffff]),
    prop(C,Id,maps:get(state,A),?ATOM,[maps:get(K,A) || K <- [sticky,above,taskbar,pager]]),
    prop(C,Id,maps:get(strut,A),?CARDINAL,[L,R,T,B]),
    prop(C,Id,maps:get(partial,A),?CARDINAL,Full),
    configure(C,Id,Rect).

%% Distances and inclusive spans are relative to the virtual root, not the
%% monitor. This matters for a short display next to a portrait screen.
strut({X,Y,W,H},top,_) -> [0,0,max(0,Y+H),0,0,0,0,0,max(0,X),max(0,X+W-1),0,0];
strut({X,Y,W,_},bottom,RootH) -> [0,0,0,max(0,RootH-Y),0,0,0,0,0,0,max(0,X),max(0,X+W-1)].

%% Management selections. A grab covers only the atomic owner check/set,
%% never file I/O or a call into GTK or the desktop.
allocate(S=#state{c=#{base:=Base,mask:=Mask},next=N}) when N =< Mask ->
    {Base bor N,S#state{next=N+1}}.

hidden(C,Id,Root) ->
    send(C,create_window,0,<<Id:32/native,Root:32/native,0:32,1:16/native,1:16/native,
                             0:16,1:16/native,0:32,2048:32/native,(?PROPERTY):32/native>>).

owner(C,Sel) ->
    <<_:64,Id:32/native,_/binary>> = ask(C,get_selection_owner,0,<<Sel:32/native>>),
    Id.

%% A WM reload may launch a replacement before the previous VM has
%% finished shutting down. Wait up to one second without grabbing X.
claim_instance(C,Id,Sel,Remaining) ->
    case owner(C,Sel) of
        0 -> claim(C,Id,Sel,0);
        _ when Remaining > 0 ->
            timer:sleep(50),
            claim_instance(C,Id,Sel,Remaining-1);
        _ -> false
    end.

claim(C,Id,Sel,Time) ->
    send(C,grab_server,0,<<>>),
    try
        case owner(C,Sel) of
            0 ->
                send(C,set_selection_owner,0,<<Id:32/native,Sel:32/native,Time:32/native>>),
                owner(C,Sel) =:= Id;
            _ -> false
        end
    after send(C,ungrab_server,0,<<>>)
    end.

try_tray(S=#state{c=C,atoms=A,root=Root}) ->
    Sel = maps:get(selection,A),
    case owner(C,Sel) of
        0 ->
            {Id,Next} = allocate(S),
            hidden(C,Id,Root),
            prop(C,Id,maps:get(orientation,A),?CARDINAL,[0]),
            prop(C,Id,maps:get(visual,A),32,[maps:get(visual,C)]),
            prop(C,Id,maps:get(icon_size,A),?CARDINAL,[slot_size(S)]),
            prop(C,Id,maps:get(colors,A),?CARDINAL,
                 [N * 257 || <<N>> <= <<16#e8eef6:24,16#ff967f:24,16#ffca78:24,16#81ebc4:24>>]),
            %% Use the same server timestamp for SetSelectionOwner and
            %% the ICCCM MANAGER announcement, before any grabbing.
            Time = receive
                {x11_event,_,<<28,_:24,Id:32/native,_:32,T:32/native,_/binary>>} -> T
            after 500 -> 0
            end,
            case claim(C,Id,Sel,Time) of
                true ->
                    message(C,Root,?STRUCTURE,maps:get(manager,A),[Time,Sel,Id,0,0]),
                    Next#state{owner=Id};
                false -> destroy(C,Id), retry(Next)
            end;
        _ -> retry(S)
    end.

retry(S) -> erlang:send_after(3000,self(),try_tray), S.

message(C,Dest,Mask,Atom,[A,B,X,Y,Z]) ->
    send(C,send_event,0,<<Dest:32/native,Mask:32/native,33,32,0:16,Dest:32/native,
                          Atom:32/native,A:32/native,B:32/native,X:32/native,Y:32/native,Z:32/native>>).

destroy(C,Id) -> send(C,destroy_window,0,<<Id:32/native>>).
map(C,Id,true) -> send(C,map_window,0,<<Id:32/native>>);
map(C,Id,false) -> send(C,unmap_window,0,<<Id:32/native>>).
reparent(C,Id,Parent) -> send(C,reparent_window,0,<<Id:32/native,Parent:32/native,0:32>>).

%% XEmbed manager. Each foreign plug gets a dedicated native child frame
%% with its visual and colormap, and an independently controlled mapping.
valid_tray(undefined,_) -> true;
valid_tray({Id,{X,Y,W,H},_,_},S) when is_integer(W), W >= 0 ->
    valid_id(Id,S) andalso valid_rect({X,Y,max(1,W),H});
valid_tray(_,_) -> false.

slot_size(#state{tray=undefined}) -> 22;
slot_size(#state{tray={_,_,Size,_}}) -> Size.
parent(#state{tray=undefined,owner=Owner}) -> Owner;
parent(#state{tray={Id,_,_,_}}) -> Id.

set_tray(S=#state{tray=Tray},Tray) -> S;
set_tray(S=#state{c=C,owner=Owner,icons=Icons,atoms=A},Tray) ->
    Next = S#state{tray=Tray},
    case Owner =/= 0 andalso slot_size(S) =/= slot_size(Next) of
        true -> prop(C,Owner,maps:get(icon_size,A),?CARDINAL,[slot_size(Next)]);
        false -> ok
    end,
    case parent(S) =/= parent(Next) of
        true ->
            [begin map(C,Frame,false), reparent(C,Frame,parent(Next)) end
                || #slot{frame=Frame} <- Icons];
        false -> ok
    end,
    layout(Next).

count(#state{icons=Icons}) -> length([ok || #slot{visible=true} <- Icons]).

notify(#state{subscribers=Subs},Msg) ->
    maps:foreach(fun(Pid,_) -> Pid ! Msg end,Subs).

changed(S,Icons) ->
    Next = layout(S#state{icons=Icons}),
    case count(Next) =:= count(S) of
        true -> ok;
        false -> notify(S,{panel_xembed,count(Next)})
    end,
    Next.

layout(S=#state{tray=undefined,c=C,icons=Icons}) ->
    [map(C,Frame,false) || #slot{frame=Frame} <- Icons],
    S;
layout(S=#state{tray={_,{X,Y,W,H},Size,Offset},c=C,icons=Icons}) ->
    lists:foldl(fun
        (#slot{icon=Id,frame=Frame,visible=false},I) ->
            map(C,Frame,false), map(C,Id,false), I;
        (#slot{frame=Frame,icon=Id},I) ->
            case I >= 0 andalso (I+1)*Size =< W of
                true ->
                    Side = min(Size,H),
                    configure(C,Frame,{X+I*Size,Y+(H-Side) div 2,Side,Side}),
                    configure(C,Id,{0,0,Side,Side}),
                    map(C,Id,true), map(C,Frame,true);
                false -> map(C,Frame,false)
            end,
            I+1
    end,-Offset,Icons),
    S.

info(#state{c=C,atoms=#{info:=Atom}},Id) ->
    case property(C,Id,Atom,Atom,2) of
        <<1,32,_:48,Atom:32/native,0:32,2:32/native,_:96,_Version:32/native,Flags:32/native>> -> (Flags band 1) =:= 1;
        _ -> invalid
    end.

embed(S=#state{owner=Owner,icons=Icons,windows=Wins,atoms=A,c=C},Id,Time) ->
    case valid_id(Id,S) andalso not maps:is_key(Id,Wins) andalso
         length(Icons) < ?MAX_ICONS andalso not lists:keymember(Id,#slot.icon,Icons)
         andalso owner(C,maps:get(selection,A)) =:= Owner of
        true ->
            case info(S,Id) of
                invalid -> S;
                Visible -> add_icon(S,Id,Visible,Time)
            end;
        false -> S
    end.

add_icon(S=#state{c=C,atoms=A,icons=Icons},Id,Visible,Time) ->
    case {geometry(C,Id),ask(C,get_window_attributes,0,<<Id:32/native>>)} of
        {<<1,Depth,_/binary>>,<<_:64,Visual:32/native,1:16/native,_:112,Colormap:32/native,_/binary>>} ->
            {Frame,Next} = allocate(S),
            Parent = parent(S),
            %% CWBackPixel | CWBorderPixel | CWEventMask | CWColormap.
            send(C,create_window,Depth,
                 <<Frame:32/native,Parent:32/native,0:32,1:16/native,1:16/native,
                   0:16,1:16/native,Visual:32/native,10250:32/native,(?BACKGROUND):32/native,
                   0:32,(?SUBSTRUCTURE):32/native,Colormap:32/native>>),
            send(C,change_save_set,0,<<Id:32/native>>), % save-set before reparenting
            select(C,Id,?PROPERTY),
            map(C,Id,false),
            reparent(C,Id,Frame),
            case ask(C,query_tree,0,<<Id:32/native>>) of
                <<_:96,Frame:32/native,_/binary>> ->
                    message(C,Id,0,maps:get(xembed,A),[Time,0,0,Frame,0]),
                    message(C,Id,0,maps:get(xembed,A),[Time,1,0,0,0]),
                    Slot = #slot{icon=Id,frame=Frame,visible=Visible},
                    changed(Next,Icons++[Slot]);
                _ ->
                    send(C,change_save_set,1,<<Id:32/native>>), destroy(C,Frame), Next
            end;
        _ -> S
    end.

forget(S=#state{c=C,icons=Icons},Id) ->
    case lists:keytake(Id,#slot.icon,Icons) of
        {value,#slot{frame=Frame},Rest} ->
            send(C,change_save_set,1,<<Id:32/native>>),
            destroy(C,Frame),
            changed(S,Rest);
        false -> S
    end.

release(S=#state{c=C,root=Root,owner=Owner,icons=Icons}) ->
    lists:foreach(fun(#slot{icon=Id,frame=Frame}) ->
        %% The client may already have moved to a replacement manager.
        case ask(C,query_tree,0,<<Id:32/native>>) of
            <<_:96,Frame:32/native,_/binary>> ->
                %% ParentRelative cannot cross depths (e.g. an ARGB plug
                %% returning to a 24-bit root). Give it a concrete pixel.
                select(C,Id,0), map(C,Id,false),
                send(C,change_window_attributes,0,<<Id:32/native,2:32/native,(?BACKGROUND):32/native>>),
                reparent(C,Id,Root);
            _ -> ok
        end,
        send(C,change_save_set,1,<<Id:32/native>>), destroy(C,Frame)
    end,Icons),
    case Owner of 0 -> ok; _ -> destroy(C,Owner) end,
    S#state{owner=0,icons=[]}.

%% XI2 root coordinates are signed FP1616 values. Decode the entire word
%% before dropping the fractional bits, including for negative positions.
event(<<35,Xi,_:48,4:16/native,_:48,Button:32/native,_:32,Id:32/native,_:32,
        X:32/signed-native,Y:32/signed-native,_/binary>>,S=#state{xi=Xi,windows=Wins})
  when Button >= 1, Button =< 7, is_map_key(Id,Wins) ->
    notify(S,{panel_button,Id,Button,X bsr 16,Y bsr 16}), S;
event(<<Code,32,_:16,Owner:32/native,Opcode:32/native,Time:32/native,0:32,Id:32/native,_/binary>>,
      S=#state{atoms=#{opcode:=Opcode},owner=Owner}) when Code band 127 =:= 33, Owner =/= 0 ->
    embed(S,Id,Time);
event(<<29,_:56,Owner:32/native,Sel:32/native,_/binary>>,S=#state{owner=Owner,atoms=#{selection:=Sel}}) ->
    notify(S,{panel_xembed,0}),
    retry(release(S));
event(<<28,_:24,Id:32/native,Info:32/native,_/binary>>,S=#state{icons=Icons,atoms=#{info:=Info}}) ->
    case lists:keyfind(Id,#slot.icon,Icons) of
        false -> S;
        Slot ->
            case info(S,Id) of
                invalid -> S;
                Flag when Flag =:= Slot#slot.visible -> S;
                Flag -> changed(S,lists:keyreplace(Id,#slot.icon,Icons,Slot#slot{visible=Flag}))
            end
    end;
event(<<17,_:56,Id:32/native,_/binary>>,S=#state{windows=Wins,previous=Prev}) ->
    forget(S#state{windows=maps:remove(Id,Wins),previous=maps:remove(Id,Prev)},Id);
event(<<21,_:56,Id:32/native,Parent:32/native,_/binary>>,S=#state{icons=Icons}) ->
    case lists:keyfind(Id,#slot.icon,Icons) of
        #slot{frame=Frame} when Frame =/= Parent -> forget(S,Id);
        _ -> S
    end;
event(<<22,_:56,Id:32/native,_:32,X:16/signed-native,Y:16/signed-native,W:16/native,H:16/native,_/binary>>,
      S=#state{windows=Wins,checking=Checks}) ->
    case maps:find(Id,Wins) of
        {ok,{Rect,Mode}} when Mode =/= overlay, {X,Y,W,H} =/= Rect, not is_map_key(Id,Checks) ->
            erlang:send_after(40,self(),{check_dock,Id,0}),
            S#state{checking=Checks#{Id=>true}};
        _ -> S
    end;
event(<<Type,_:56,Id:32/native,_/binary>>,S=#state{icons=Icons}) when Type =:= 20; Type =:= 23 ->
    case lists:keymember(Id,#slot.icon,Icons) of
        true -> layout(S);
        false -> S
    end;
event(<<19,_:56,Id:32/native,_/binary>>,S=#state{windows=Wins}) ->
    %% GTK can rewrite hints during its first map.
    case maps:find(Id,Wins) of
        {ok,{Rect,Mode}} -> place(S,Id,Rect,Mode);
        error -> ok
    end,
    S;
event(_,S) -> S.
