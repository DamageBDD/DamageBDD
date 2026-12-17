%% Window-local navigation on the existing Erlang X11 transport. GTK's entry
%% handles editing, IME, Return and Escape. No global keyboard grab or poller.
-module(erm_menu_x11).
-export([bind/2, event/2]).
-import(erm_panel_x11_wire, [ask/4, send/4, intern/2]).

bind(C, Instance) ->
    {ok, Id} = erm_panel_x11:find_window(C,Instance),
    %% One picker per X screen, including across separate HLWM invocations.
    Selection = intern(C, <<"_ERM_MENU_S",(integer_to_binary(maps:get(screen,C)))/binary>>),
    case ask(C,get_selection_owner,0,<<Selection:32/native>>) of
        <<1,_:56,0:32,_/binary>> ->
            send(C,set_selection_owner,0,<<Id:32/native,Selection:32/native,0:32>>),
            install(C,Id);
        _ -> busy
    end.

%% Advertise a temporary chooser to other WMs and desktop switchers, even
%% when herbstclient is unavailable. Set the hints on the unmapped window.
dialog(C,Id) ->
    Type = intern(C, <<"_NET_WM_WINDOW_TYPE">>),
    Dialog = intern(C, <<"_NET_WM_WINDOW_TYPE_DIALOG">>),
    State = intern(C, <<"_NET_WM_STATE">>),
    SkipTask = intern(C, <<"_NET_WM_STATE_SKIP_TASKBAR">>),
    SkipPager = intern(C, <<"_NET_WM_STATE_SKIP_PAGER">>),
    send(C,change_property,0,<<Id:32/native,Type:32/native,4:32/native,32,0:24,
                               1:32/native,Dialog:32/native>>),
    send(C,change_property,0,<<Id:32/native,State:32/native,4:32/native,32,0:24,
                               2:32/native,SkipTask:32/native,SkipPager:32/native>>),
    Motif = intern(C, <<"_MOTIF_WM_HINTS">>),
    send(C,change_property,0,<<Id:32/native,Motif:32/native,Motif:32/native,
                               32,0:24,5:32/native,2:32/native,0:128>>).

install(#{keycodes := {Min,Max}} = C, Id) ->
    dialog(C,Id),
    %% FocusChangeMask, only on the picker's own top level.
    send(C,change_window_attributes,0,<<Id:32/native,2048:32/native,16#200000:32/native>>),
    <<1,Per,_:240,Data/binary>> = ask(C,get_keyboard_mapping,0,<<Min,(Max-Min+1),0:16>>),
    Keys = #{16#ff52 => previous,16#ff54 => next,16#ff55 => page_up,
             16#ff56 => page_down,16#ff09 => tab},
    Bindings = maps:from_list([{Code,Dir} || Code <- lists:seq(Min,Max),
        <<Sym:32/native>> <- [binary:part(Data,4*(Code-Min)*Per,4)],
        {ok,Dir} <- [maps:find(Sym,Keys)]]),
    maps:foreach(fun(Code,Dir) ->
        %% Include Caps Lock and Num Lock. Leave WM shortcuts untouched.
        Modifiers = case Dir of tab -> [0,1]; _ -> [0] end,
        [send(C,grab_key,0,<<Id:32/native,(Mod bor Locks):16/native,Code,1,1,0:24>>)
          || Mod <- Modifiers, Locks <- [0,2,16,18]]
    end,Bindings),
    %% Core wheel events arrive as buttons 4 and 5. Leave normal button
    %% presses, scrollbar gestures and modified WM combinations to GTK/HLWM.
    [send(C,grab_button,0,<<Id:32/native,4:16/native,1,1,0:64,B,0,Locks:16/native>>)
       || B <- [4,5], Locks <- [0,2,16,18]],
    %% Barrier before GTK maps this window on its own X connection.
    <<1,_/binary>> = ask(C,get_input_focus,0,<<>>),
    C#{keys => Bindings}.

%% Drop the passive grab immediately, even while an arrow is held.
event(#{keys := Keys} = C, <<2,Code,_:16,Time:32/native,_:160,Mods:16/native,_:16>>) ->
    send(C,ungrab_keyboard,0,<<Time:32/native>>),
    case maps:get(Code,Keys,ignore) of
        tab when Mods band 1 =/= 0 -> previous;
        tab -> next;
        Dir -> Dir
    end;
event(_, <<4,4,_/binary>>) -> previous;
event(_, <<4,5,_/binary>>) -> next;
%% Ignore crossing a child, temporary grabs, and ungrabs.
event(_, <<10,Detail,_:48,0,_/binary>>) when Detail =/= 2 -> cancel;
event(_, <<29,_/binary>>) -> cancel;
event(_, _) -> ignore.
