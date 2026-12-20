%% Window lists share a monitor budget, in pixels. The caller already has
%% the local monitor bounds and has deducted the panel or floating margins.
-module(erm_window_layout).
-export([plan/3, preferred_height/2, fields/2, containers/2, group/2, divider/2, show_divider/3,
         strip/2]).
-ifdef(TEST).
-export([boundary/1]).
-endif.

%% Partition the original rows, retaining their XIDs or provider indices.
%% Only mark a mixed list. A tag with no windows needs no leading rule.
group(Tag,Items) when is_binary(Tag), Tag =/= <<>> ->
    case lists:partition(fun(#{tag:=T}) -> T =:= Tag; (_) -> false end,Items) of
        {[],_} -> Items;
        {_,[]} -> Items;
        {Here,Rest} -> [I#{on_tag=>true} || I <- Here] ++ Rest
    end;
group(_,Items) -> Items.

%% The bar takes the most recent prefix that still leaves room to read
%% each title. Short names give space back. Use the remainder for the
%% active title first, then expand the other visible titles in MRU order.
-define(GAP,4).
-define(PAD,22).

strip(Width,Items) ->
    {Slots,Spare,Hidden} = reserve(Width,Items,[]),
    Need = lists:sum([Ideal-Min || {_,_,_,Min,Ideal} <- Slots]),
    Pad = case Hidden andalso Spare>Need andalso Slots=/=[] of
        true -> min(40,(Spare-Need) div length(Slots));
        false -> 0
    end,
    {Visible,_} = lists:mapfoldl(fun({Id,Focus,Title,Min,Ideal},Left) ->
        Extra = min(Left,Ideal-Min),
        W = Min+Extra+Pad,
        {{Id,Focus,Title,fit(Title,W-?PAD,1),W},Left-Extra}
    end,Spare,Slots),
    Visible.

reserve(W,[#{id:=Id,title:=T,focused:=Focus}|Rest],Acc) when W>=80 ->
    Ideal = max(80,width(T)+?PAD),
    Limit = case Focus of true -> 208; false -> 152 end,
    Min = min(Ideal,Limit),
    case Min =< W orelse Acc =:= [] of
        true ->
            Used = min(W,Min),
            reserve(W-Used-?GAP,Rest,[{Id,Focus,T,Used,Ideal}|Acc]);
        false -> {lists:reverse(Acc),W+?GAP,true}
    end;
reserve(W,Rest,Acc) -> {lists:reverse(Acc),W+?GAP,Rest=/=[]}.

%% The divider belongs to the view. It never consumes a result, a keyboard
%% stop or a page slot. Locate it again after filtering or turning a page.
boundary(Items) -> boundary(Items,1).
boundary([#{on_tag:=true}|Rest],N) -> boundary(Rest,N+1);
boundary([_|_],N) when N > 1 -> N;
boundary(_,_) -> none.

divider(Parent,#{grouped:=true}) ->
    {gtkgs_ref,_,_} = Ref = gtkgs:create(frame,Parent,[{class,"ew_divider"},{show,false}]),
    Ref;
divider(_,_) -> none.

show_divider(Items,Slots,Old) ->
    New = case boundary(Items) of
        none -> none;
        N -> maps:get(divider,lists:nth(N,Slots))
    end,
    case New =:= Old of
        true -> ok;
        false ->
            case Old of none -> ok; _ -> ok = gtkgs:config(Old,{show,false}) end,
            case New of none -> ok; _ -> ok = gtkgs:config(New,{show,true}) end
    end,
    New.

%% Fixed header/footer, row pitch, horizontal padding and icon, title scale,
%% extra line height, preferred single-column width. Match the GTKGS styles.
metrics(panel)   -> {101,36, 90,100,18,640};
metrics(phone_panel) -> {220,96,108,145,24,800};
metrics(phone)   -> {276,96,108,145,24,800};
metrics(compact) -> {175,38,120,100,20,760};
metrics(desktop) -> {175,47,120,100,20,760};
metrics(touch)   -> {210,60,136,130,25,840}.

%% One hairline and five pixels of breathing room on either side.
divider_height([#{on_tag:=true}|_]) -> 11;
divider_height(_) -> 0.

preferred_height(Style,Items) ->
    {Chrome,Pitch,_,_,_,_} = metrics(Style),
    Chrome + length(Items)*Pitch + divider_height(Items).

plan(Style,{W,H},Items) ->
    Gap = divider_height(Items),
    Fit = fit_area(Style,{W,H-Gap},Items),
    Layout = case Style of
        panel -> panel_spacing(Fit,W,H-Gap);
        _ -> Fit
    end,
    case Gap of
        0 -> Layout;
        _ -> Layout#{height=>min(max(1,H),maps:get(height,Layout)+Gap),grouped=>true}
    end.

%% Give the full list a wider reading area and taller targets where there
%% is spare height. Never trade a visible row or column for extra padding.
panel_spacing(#{width:=Width,height:=Height,columns:=Cols,rows:=Rows}=Plan,W,H) ->
    Preferred = max(760,min(1080,W*3 div 5)),
    New = min(max(1,W),max(Width,Preferred)),
    Extra = (New-Width) div Cols,
    Wide = Plan#{width=>New,room=>maps:get(room,Plan)+Extra},
    case Height+Rows*6 =< H of
        true -> Wide#{height=>Height+Rows*6,roomy=>true};
        false -> Wide
    end.

%% Phone rows have one wide button with a title and optional subtitle.
%% GTK ellipsizes both lines, so a long title never changes the page.
fit_area(Style,{AvailableW,AvailableH},Items) when Style=:=phone; Style=:=phone_panel ->
    {Chrome,Pitch,Insets,Scale,_,Preferred} = metrics(Style),
    W = max(1,min(Preferred,AvailableW)),
    H = max(1,AvailableH),
    Rows = min(max(1,length(Items)),max(1,(H-Chrome) div Pitch)),
    #{width=>W,height=>min(H,Chrome+Rows*Pitch),columns=>1,rows=>Rows,per=>Rows,
      room=>max(32,(W-Insets)*100 div Scale),lines=>1};
fit_area(Style,{AvailableW,AvailableH},Items) ->
    {Chrome,Pitch,Insets,Scale,_,_} = metrics(Style),
    W = max(1,AvailableW),
    H = max(1,AvailableH),
    N = max(1,length(Items)),
    MaxRows = max(1,(H-Chrome) div Pitch),
    %% Only add a column if titles still fit. A URL can be arbitrarily long
    %% and must not force every tab into a very wide column.
    Widths = [begin
        {Title,Detail} = content(Item),
        {Title,width(Title),min(240,width(Detail))}
    end || Item <- Items],
    Needed = lists:foldl(fun({_,T,D},A) -> max(A,T+D) end,0,Widths),
    Desired = max(480,Insets+ceil_div(Needed*Scale,100)),
    Target = ceil_div(N,MaxRows),
    Natural = min(Target,max(1,W div Desired)),
    %% Before paging, try wrapping outlier titles in the extra columns.
    %% Keep the wider columns if the resulting lines cannot all fit.
    Cols = case Target =< W div 480 of true -> Target; false -> Natural end,
    arrange(Style,{W,H},Widths,Desired,{N,MaxRows},Cols,Natural).

arrange(Style,{W,H}=Bounds,Widths,Desired,{N,MaxRows}=Counts,Cols,Natural) ->
    {Chrome,Pitch,Insets,Scale,Line,Preferred} = metrics(Style),
    Rows = min(MaxRows,ceil_div(N,Cols)),
    Column = min(W div Cols,max(Preferred,Desired)),
    Room = max(32,(Column-Insets)*100 div Scale),
    Base = Chrome+Rows*Pitch,
    %% With spare vertical space a long title can span multiple lines.
    %% Filtering a single page can only reduce its total line count.
    Spare = max(0,(H-Base) div Line),
    Extra = case N =< Rows*Cols of
        true -> [extra_lines(Title,title_room(Room,T,D),Spare+1)
                 || {Title,T,D} <- Widths, T+D > Room];
        false -> []
    end,
    case Cols > Natural andalso lists:sum(Extra) > Spare of
        true -> arrange(Style,Bounds,Widths,Desired,Counts,Natural,Natural);
        false ->
            {Limit,Used} = line_budget(Extra,Spare),
            %% Leave room for GTK's minimum scrolled viewport even when empty.
            Min = case Style of panel -> Chrome+48; _ -> Base end,
            #{width=>Column*Cols,height=>min(H,max(Min,Base+Used*Line)),columns=>Cols,
              rows=>Rows,per=>Rows*Cols,room=>Room,lines=>Limit+1}
    end.

ceil_div(A,B) -> (A+B-1) div B.

line_budget([],_) -> {0,0};
line_budget(Extra,Spare) ->
    case lists:sum(Extra) of
        Sum when Sum =< Spare -> {lists:max(Extra),Sum};
        _ ->
            Limit = Spare div length([X || X <- Extra,X>0]),
            {Limit,lists:sum([min(X,Limit) || X <- Extra])}
    end.

content(#{title:=T,app:=App,tag:=Tag}) -> {T,<<App/binary,"  [",Tag/binary,"]">>};
content(#{label:=T}=I) ->
    {unicode:characters_to_binary(T),unicode:characters_to_binary(maps:get(detail,I,<<>>))};
content(T) when is_binary(T) -> {T,<<>>}.

%% Let the title take space back from long details first.
title_room(Room,T,D) ->
    max(20,Room-min(D,max(Room div 5,Room-T))).

fields(Item,#{room:=Room,lines:=Lines}) ->
    {Title,Detail} = content(Item),
    NameRoom = title_room(Room,width(Title),min(240,width(Detail))),
    {fit(Title,NameRoom,Lines),fit(Detail,Room-NameRoom,1)}.

%% Conservative pixel estimates for the panel's 13px semibold font. Walk
%% grapheme clusters at a line break so accented letters stay together.
width(Bin) -> lists:sum([advance(C) || <<C/utf8>> <= Bin]).

advance(C) when C >= 16#300, C =< 16#36f -> 0;
advance(C) when C=:=32; C=:=$.; C=:=$,; C=:=$i; C=:=$l; C=:=$!; C=:=$| -> 5;
advance(C) when C=:=$W; C=:=$M; C=:=$@; C=:=$m -> 15;
advance(C) when C=:=$w; C=:=$%; C=:=$& -> 13;
advance(C) when C >= $A, C =< $Z -> 11;
advance(C) when C=:=$r; C=:=$t; C=:=$f; C=:=$j; C=:=$-; C=:=$/ -> 7;
advance(C) when C < 128 -> 9;
advance(_) -> 18.

%% Count the actual breaks, including short lines at word boundaries.
extra_lines(_,_,0) -> 0;
extra_lines(Bin,N,Limit) ->
    case take(Bin,N) of
        {_,<<>>} -> 0;
        {<<>>,_} -> 0;
        {_,Tail} -> 1+extra_lines(Tail,N,Limit-1)
    end.

fit(Bin,N,Lines) ->
    case width(Bin) =< N of
        true -> Bin;
        false when N<16 -> <<>>;
        false when Lines>1 ->
            case take(Bin,N) of
                {<<>>,_} -> <<"…"/utf8>>;
                {Head,Tail} -> <<Head/binary,"\n",(fit(Tail,N,Lines-1))/binary>>
            end;
        false ->
            {Head,_} = prefix(Bin,N-14),
            <<Head/binary,"…"/utf8>>
    end.

take(Bin,N) ->
    {Head,Tail} = Split = prefix(Bin,N),
    case {Tail,binary:matches(Head,<<" ">>)} of
        {<<>>,_} -> Split;
        {_,[]} -> Split;
        {_,Spaces} ->
            {K,_} = lists:last(Spaces),
            case K*4 >= byte_size(Head)*3 of
                true -> <<Before:(K+1)/binary,After/binary>> = Bin, {Before,After};
                false -> Split
            end
    end.

prefix(Bin,N) ->
    Rest = drop(Bin,N),
    {binary:part(Bin,0,byte_size(Bin)-byte_size(Rest)),Rest}.

drop(<<>>,_) -> <<>>;
drop(Bin,N) ->
    [G|Rest] = string:next_grapheme(Bin),
    Size = case G of C when is_integer(C) -> advance(C); _ -> width(unicode:characters_to_binary(G)) end,
    case Size > N of true -> Bin; false -> drop(Rest,N-Size) end.

%% GTK box order follows the keyboard order, top to bottom then left to
%% right. A partially filled last column must not stretch its buttons.
containers(Parent,#{columns:=1,rows:=Rows}) -> {none,lists:duplicate(Rows,Parent)};
containers(Parent,#{columns:=Cols,rows:=Rows}) ->
    {gtkgs_ref,_,_} = Box = gtkgs:create(frame,Parent,[{orient,horizontal},{homogeneous,true},{spacing,12}]),
    Slots = [begin
        {gtkgs_ref,_,_} = Col = gtkgs:create(frame,Box,[{orient,vertical},{hexpand,true}]),
        lists:duplicate(Rows,Col)
    end || _ <- lists:seq(1,Cols)],
    {Box,lists:append(Slots)}.
