%% One short-lived VM per editor. No desktop daemon, distribution or GTK node.
-module(erm_shot).
-export([main/0]).
-ifdef(TEST).
-export([initial/4, key/3, press/2, motion/2, release/2, preview/1]).
-endif.

-define(X,erm_shot_x11).
-define(COLOURS,{16#ff7868,16#ffcf56,16#9de77b,16#66dafa}).

main() ->
    Code = try
        Mode = case init:get_plain_arguments() of
            ["region"] -> region;
            ["full"] -> full;
            ["window"] -> window;
            _ -> throw("Expected region, full or window")
        end,
        Wire = erm_panel_x11_wire:open(),
        try
            {C,Area,Active,P} = ?X:start(Wire,Mode),
            S = (initial(maps:get(all,C),Area,Active,P))#{monitor=>maps:get(monitor,C)},
            ?X:paint(C,S),
            loop(C,S,false)
        after erm_panel_x11_wire:close(Wire) end,
        0
    catch
        throw:Message -> io:format(standard_error,"ERM Shot: ~ts~n",[Message]), 1;
        _:_ -> io:format(standard_error,"ERM Shot could not access this X11 display.~n",[]), 1
    end,
    halt(Code).

initial(All,Area,Active,P) ->
    #{all=>All,monitor=>All,area=>Area,active=>Active,pos=>P,drag=>none,marks=>[],redo=>[],
      tool=>select,ink=>element(1,?COLOURS),hidden=>false,message=>[]}.

%% Keep every input event (including pen samples), coalesce only redraws.
loop(#{socket:=Sock}=C,S,Dirty) ->
    receive
        {x11_event,Sock,Packet} ->
            case event(C,S,Packet) of
                cancel -> ok;
                {export,Op,Ready} ->
                    case ?X:export(C,Ready,Op) of
                        {ok,clipboard} -> ok;
                        {ok,File} -> io:format("~ts~n",[File]);
                        {error,Msg} -> redraw(C,Ready#{message=>Msg},Dirty)
                    end;
                refresh -> redraw(C,S,Dirty);
                S -> loop(C,S,Dirty);
                Next -> redraw(C,Next,Dirty)
            end;
        {x11_error,Sock,_,_} -> throw("X11 drawing failed");
        {x11_closed,Sock,_} -> throw("Display disconnected");
        paint -> ?X:paint(C,preview(S)), loop(C,S,false)
    after 180000 -> ok
    end.

redraw(C,S,false) -> erlang:send_after(12,self(),paint), loop(C,S,true);
redraw(C,S,true) -> loop(C,S,true).

event(#{keys:=Keys},S,<<2,Code,_:208,Mods:16/native,_:16>>) ->
    {Lo,Hi} = maps:get(Code,Keys,{0,0}),
    Shift = Mods band 1 =/= 0,
    Char = case S of
        #{drag:={label,_,_}} when Mods band 4 =:= 0 ->
            Caps = Mods band 2 =/= 0 andalso Lo >= $a andalso Lo =< $z,
            case Shift xor Caps of true -> Hi; false -> Lo end;
        _ -> Lo
    end,
    key(S,Char,Mods);
event(C,S,<<4,1,_:144,X:16/signed-native,Y:16/signed-native,_/binary>>) ->
    P = {X,Y}, Ready = finish_label(S),
    case ?X:hit(C,Ready,P) of
        canvas -> press(Ready#{message=>[]},P);
        Action -> action(Ready,Action)
    end;
event(_,S,<<5,1,_:144,X:16/signed-native,Y:16/signed-native,_/binary>>) ->
    release(S,{X,Y});
event(_,S,<<6,_:152,X:16/signed-native,Y:16/signed-native,_/binary>>) ->
    motion(S,{X,Y});
event(_,_,<<4,3,_/binary>>) -> cancel;
event(_,_,<<12,_/binary>>) -> refresh;
event(_,_,<<18,_/binary>>) -> cancel;
event(_,S,_) -> S.

key(_,16#ff1b,_) -> cancel;
key(#{drag:={label,P,Str}}=S,K,Mods) when Mods band 4 =:= 0 ->
    case K of
        16#ff0d -> finish_label(S);
        16#ff8d -> finish_label(S);
        16#ff08 -> S#{drag=>{label,P,lists:sublist(Str,max(0,length(Str)-1))}};
        _ when K >= 32, K =< 126, length(Str) < 120 -> S#{drag=>{label,P,Str++[K]}};
        _ -> S
    end;
key(#{drag:=D}=S,_,_) when D =/= none, element(1,D) =/= label -> S;
key(S,K,Mods) when K >= 16#ff51, K =< 16#ff54 ->
    {DX,DY} = element(K-16#ff50,{{-1,0},{0,-1},{1,0},{0,1}}),
    Step = case Mods band 1 of 1 -> 10; _ -> 1 end,
    adjust(S,DX*Step,DY*Step,Mods band 4 =/= 0);
key(S,K,Mods) when Mods band 4 =/= 0 ->
    case K of
        $s -> action(finish_label(S),save);
        $c -> action(finish_label(S),copy);
        $z when Mods band 1 =:= 1 -> action(S,redo);
        $z -> action(S,undo);
        $y -> action(S,redo);
        _ -> S
    end;
key(S,K,_) ->
    case K of
        16#ff0d -> action(S,copy);
        16#ff8d -> action(S,copy);
        16#ff09 -> S#{hidden=>not maps:get(hidden,S),message=>[]};
        $w -> action(S,window);
        $m -> action(S,monitor);
        $f -> action(S,full);
        $s -> action(S,select);
        $r -> action(S,box);
        $a -> action(S,arrow);
        $b -> action(S,blackout);
        $p -> action(S,pen);
        $t -> action(S,label);
        _ when K >= $1, K =< $4 -> S#{ink=>element(K-$0,?COLOURS)};
        _ -> S
    end.

action(_,cancel) -> cancel;
action(#{active:=none}=S,window) -> S#{message=>"No visible active window. Drag a region or press F."};
action(#{active:=A}=S,window) -> S#{area=>A,message=>[]};
action(#{monitor:=A}=S,monitor) -> S#{area=>A,message=>[]};
action(#{all:=A}=S,full) -> S#{area=>A,message=>[]};
action(#{area:=none}=S,_) -> S#{message=>"Drag a region, or press F for the full screen."};
action(S,Op) when Op =:= copy; Op =:= save -> {export,Op,S};
action(#{marks:=[M|Ms],redo:=R}=S,undo) -> S#{marks=>Ms,redo=>[M|R]};
action(#{marks:=Ms,redo:=[M|R]}=S,redo) -> S#{marks=>[M|Ms],redo=>R};
action(S,K) when K =:= undo; K =:= redo -> S;
action(#{ink:=Ink}=S,colour) ->
    Colours = tuple_to_list(?COLOURS),
    [Ink,Next|_] = lists:dropwhile(fun(I) -> I =/= Ink end,Colours) ++ [hd(Colours)],
    S#{ink=>Next};
action(S,Tool) -> S#{tool=>Tool,message=>[]}.

%% Coordinates are in frozen root pixels. Changing the crop never moves ink
%% away from the content it highlights or hides.
adjust(#{area:=none}=S,_,_,_) -> S;
adjust(#{area:={X,Y,W,H},all:={0,0,SW,SH}}=S,DX,DY,Resize) ->
    Area = case Resize of
        true -> {X,Y,clamp(W+DX,1,SW-X),clamp(H+DY,1,SH-Y)};
        false -> {clamp(X+DX,0,SW-W),clamp(Y+DY,0,SH-H),W,H}
    end,
    S#{area=>Area,message=>[]}.

clamp(N,Lo,Hi) -> min(Hi,max(Lo,N)).
bounded({X,Y,W,H},{A,B}) -> {clamp(A,X,X+W),clamp(B,Y,Y+H)}.
box({X,Y},{A,B}) -> {min(X,A),min(Y,B),abs(A-X),abs(B-Y)}.

press(#{tool:=select}=S,P) -> S#{drag=>{select,P},pos=>P};
press(#{tool:=blackout,area:=Area}=S,P) ->
    %% Allow the drag to start just outside the crop to cover its very edge.
    From = bounded(Area,P),
    S#{drag=>{blackout,From},pos=>From};
press(#{tool:=Tool,area:=Area}=S,P) ->
    case bounded(Area,P) of
        P when Tool =:= label -> S#{drag=>{label,P,[]},pos=>P};
        P when Tool =:= pen -> S#{drag=>{pen,[P]},pos=>P};
        P -> S#{drag=>{Tool,P},pos=>P};
        _ -> S
    end.

motion(#{drag:=none}=S,_) -> S;
motion(#{drag:={label,_,_}}=S,_) -> S;
motion(#{drag:={select,_},all:=All}=S,P) -> S#{pos=>bounded(All,P)};
motion(#{drag:={pen,[Last|_]=Points},area:=Area}=S,P) ->
    case bounded(Area,P) of
        Last -> S;
        Next -> S#{drag=>{pen,[Next|Points]},pos=>Next}
    end;
motion(#{area:=Area}=S,P) -> S#{pos=>bounded(Area,P)}.

release(#{drag:=none}=S,_) -> S;
release(#{drag:={label,_,_}}=S,_) -> S;
release(S,P) ->
    Final = motion(S,P),
    Next = preview(Final),
    case maps:get(marks,Next) =:= maps:get(marks,S) of
        true -> Next#{drag=>none};
        false -> Next#{drag=>none,redo=>[]}
    end.

finish_label(#{drag:={label,_,[]}}=S) -> S#{drag=>none};
finish_label(#{drag:={label,P,Str}}=S) -> (add(S,label,{P,Str}))#{drag=>none,redo=>[]};
finish_label(S) -> S.

preview(#{drag:=none}=S) -> S;
preview(#{drag:={label,P,Str}}=S) -> add(S,label,{P,Str++"|"});
preview(#{drag:={pen,[_]}}=S) -> S;
preview(#{drag:={pen,Points}}=S) -> add(S,pen,Points);
preview(#{drag:={Tool,From},pos:=To}=S) ->
    case box(From,To) of
        _ when From =:= To -> S;
        _ when Tool =:= arrow -> add(S,arrow,{From,To});
        {_,_,0,_} -> S;
        {_,_,_,0} -> S;
        Box when Tool =:= select -> S#{area=>Box};
        Box -> add(S,Tool,Box)
    end.

add(#{marks:=Marks,ink:=Ink}=S,Kind,Data) -> S#{marks=>[{Kind,Ink,Data}|Marks]}.
