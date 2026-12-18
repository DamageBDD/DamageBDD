%% A fixed page of GTKGS controls. Changing the selection only repaints the
%% two affected rows. Provider values never become widget data or labels.
-module(erm_menu_view).
-export([open/3, render/2, show/1, close/1, layout/3]).
-import(erm_menu_model, [page/1,info/1]).

open(Input, Opts, Instance) ->
    {W,H,Tag} = monitor(Instance),
    Items = case Opts of
        #{layout:=windows} -> erm_window_layout:group(Tag,Input);
        _ -> Input
    end,
    #{width:=Width,height:=Height,style:=Style,per:=Per} = Layout = plan(W,H,Opts,Items),
    Model = erm_menu_model:new(Items,Per,maps:get(rank,Opts,true)),
    {ok,Css} = file:read_file(filename:join(priv(),"menu.css")),
    ok = gtkgs:set_themed_stylesheet(erm_menu,Css),
    Title = maps:get(title,Opts,<<"Choose an item">>),
    Win = widget(window,gtkgs:server(),[{title,Title},{wm_class,"erm_menu"},
        {wm_instance,Instance},{width,Width},{height,Height},{show,false},{chat_shortcuts,true},
        {class,"erm_menu " ++ Style}]),
    Root = box(Win,vertical,"em_sheet"),
    Top = box(Root,horizontal,"em_top"),
    label(Top,<<"ERM">>,"em_brand"),
    label(Top,Title,"em_title"),
    spacer(Top),
    Count = label(Top,<<>>,"em_count"),
    button(Top,<<"×"/utf8>>,cancel,"em_close",<<"Cancel">>),
    Search = box(Root,horizontal,"em_search"),
    widget(button,Search,[{icon_name,"system-search-symbolic"},{icon_size,18},
        {class,"em_glass"},{data,focus},{accessible_label,"Focus search"}]),
    Entry = widget(entry,Search,[{placeholder,maps:get(prompt,Opts,<<"Search…"/utf8>>)},
        {accessible_label,Title},{change_events,true},{data,query},{width_chars,10},
        {hexpand,true},{class,"em_input"}]),
    List = box(Root,vertical,"em_results"),
    SizePx = case Style of "em_touch" -> 26; _ -> 21 end,
    {_,Parents} = erm_window_layout:containers(List,Layout),
    Slots = [slot(P,SizePx,Layout,R) || {P,R} <- lists:zip(Parents,page(Model),trim)],
    Empty = widget(label,List,[{class,"em_empty"},{align,start},{wrap,true},
        {max_width_chars,max(16,(Width-56) div 10)}]),
    widget(frame,List,[{vexpand,true}]),
    Footer = box(Root,horizontal,"em_footer"),
    button(Footer,<<"↑"/utf8>>,previous,"em_nav",<<"Previous result">>),
    button(Footer,<<"↓"/utf8>>,next,"em_nav",<<"Next result">>),
    case Width >= 520 of
        true -> label(Footer,<<"Navigate     Esc  Close">>,"em_legend");
        false -> ok
    end,
    spacer(Footer),
    Action = maps:get(action,Opts,<<"Select">>),
    Accept = button(Footer,<<Action/binary,"   ↵"/utf8>>,accept,"em_accept",Action),
    View = #{window=>Win,entry=>Entry,count=>Count,slots=>Slots,empty=>Empty,
        accept=>Accept,layout=>Layout,
        empty_text=>maps:get(empty,Opts,<<"No items available">>)},
    {render(View,Model),Model}.

priv() ->
    case code:priv_dir(erm) of
        {error,_} -> filename:absname("apps/erm/priv");
        Path -> Path
    end.

%% Install the placement rule before GTK maps the window. Appending a
%% one-shot rule for this exact instance works even with stale WM rules.
%% Reuse the geometry request so there is no extra process on startup.
monitor(Instance) ->
    Args = ["-n","chain",",","rule","once","maxage=5","instance=" ++ binary_to_list(Instance),
            "manage=on","floating=on","floatplacement=center","focus=on",",","monitor_rect",
            ",","echo","|",",","get_attr","monitors.focus.tag"],
    case erm_menu_exec:run("herbstclient",Args,500,65536) of
        {ok,Output} ->
            try
                %% Split just once. The tag may itself contain the delimiter.
                [Rect,Tag] = binary:split(Output,<<"|\n">>),
                [_,_,W,H] = string:lexemes(binary_to_list(Rect)," \t\r\n"),
                {list_to_integer(W),list_to_integer(H),Tag}
            catch _:_ -> {1024,768,undefined} end;
        _ -> {1024,768,undefined}
    end.

plan(W,H,#{layout:=windows}=Opts,Items) ->
    {_,_,Style} = layout(W,H,maps:get(touch,Opts,false)),
    Preferred = erm_window_layout:preferred_height(desktop,Items),
    {Mode,Border,Css} = case Style of
        "em_touch" -> {touch,40,Style};
        _ when Preferred > H-24 -> {compact,32,"em_desktop em_dense"};
        _ -> {desktop,32,Style}
    end,
    Plan = erm_window_layout:plan(Mode,{W-Border,H-24},Items),
    Plan#{style=>Css};
plan(W,H,Opts,Items) ->
    {Width,Size,Style} = layout(W,H,maps:get(touch,Opts,false)),
    Rows = min(Size,max(1,length(Items))),
    Height = case Style of "em_touch" -> 210 + 60*Rows; _ -> 175 + 47*Rows end,
    #{width=>Width,height=>Height,style=>Style,per=>Rows,columns=>1,rows=>Rows}.

layout(W,H,true) when W >= 450, H >= 390 ->
    {min(820,W-40),max(1,min(7,(H-238) div 65)),"em_touch"};
layout(W,H,_) ->
    {max(260,min(690,W-32)),max(1,min(8,(H-200) div 51)),"em_desktop"}.

widget(T,P,Opts) -> {gtkgs_ref,_,_} = gtkgs:create(T,P,Opts).
box(P,O,C) -> widget(frame,P,[{orient,O},{class,C}]).
label(P,L,C) -> widget(label,P,[{label,L},{class,C},{align,start}]).
spacer(P) -> widget(frame,P,[{hexpand,true}]).
button(P,L,Data,C,Hint) ->
    widget(button,P,[{label,L},{class,C},{data,Data},{accessible_label,Hint}]).
set(R,Opts) -> ok = gtkgs:config(R,Opts).

%% Supply the final content at creation. There is no blank first paint
%% or second pass through the renderer to populate a newly opened page.
slot(P,Size,Layout,R) ->
    Divider = erm_window_layout:divider(P,Layout),
    Row = box(P,horizontal,row_class(R)),
    Children = [{K,widget(button,Row,[{class,C}|Props])}
                || {K,C,Props} <- fields(R,Size,Layout)],
    #{row=>Row,divider=>Divider,children=>maps:from_list(Children),icon_size=>Size,last=>R}.

fields({Id,_,#{label:=Text,detail:=Meta}=Item},Size,#{width:=Width}=Layout) ->
    Action = {data,{choose,Id}},
    Hint = {accessible_label,Text},
    Icon = maps:get(icon,Item,<<"go-next-symbolic">>),
    {L,D} = case Layout of
        #{room:=_} -> erm_window_layout:fields(Item,Layout);
        _ ->
            Capacity = (Width-110) div (case Size of 26 -> 11; _ -> 9 end),
            Detail = clip(Meta,max(0,min(Capacity div 2,Capacity-18))),
            {clip(Text,max(8,Capacity-cell_count(Detail))),Detail}
    end,
    [{icon,"em_icon",[Action,Hint,{icon_name,Icon},{icon_size,Size}]},
     {name,"em_name",[Action,Hint,{label,L},{tooltip,Text}]},
     {gap,"em_gap",[Action,Hint,{hexpand,true}]},
     {detail,"em_detail",[Action,{label,D},{tooltip,Meta},{accessible_label,Meta}]}].

row_class({_,true,_}) -> "em_row em_selected";
row_class({_,_,#{urgent:=true}}) -> "em_row em_urgent";
row_class(_) -> "em_row".

show(#{window:=Win,entry:=Entry}) ->
    set(Win,{show,true}),
    set(Entry,{setfocus,true}).

close(#{window:=Win}) ->
    gtkgs:destroy(Win),
    gtkgs:remove_stylesheet(erm_menu).

render(#{slots:=Slots,count:=Count,empty:=Empty,accept:=Btn}=View, Model) ->
    Info = {Pos,N,Total} = info(Model),
    Page = page(Model),
    Old = maps:get(info,View,undefined),
    case Info =:= Old of
        true -> ok;
        false ->
            set(Count,{label,io_lib:format("~B / ~B",[Pos,N])}),
            case Old of
                {_,Prev,_} when (Prev =:= 0) =:= (N =:= 0) -> ok;
                _ ->
                    set(Btn,{enable,N>0}),
                    Message = case Total of
                        0 -> maps:get(empty_text,View);
                        _ -> <<"No matches. Try a shorter search.">>
                    end,
                    set(Empty,[{label,Message},{show,N=:=0}])
            end
    end,
    Padded = Page ++ lists:duplicate(length(Slots)-length(Page),none),
    Divider = erm_window_layout:show_divider([I || {_,_,I} <- Page],Slots,maps:get(divider,View,none)),
    View#{slots=>lists:zipwith(fun(S,R) -> paint(S,R,View) end,Slots,Padded),info=>Info,divider=>Divider}.

paint(#{last:=R} = Slot,R,_) -> Slot;
paint(#{row:=Row} = Slot,none,_) ->
    set(Row,{show,false}), Slot#{last=>none};
paint(#{row:=Row,children:=Refs,icon_size:=Size,last:=Last}=Slot,
      {Id,_,_}=R,#{layout:=Layout}) ->
    case Last of
        {Id,_,_} -> ok;
        _ -> [set(maps:get(Key,Refs),Props) || {Key,_,Props} <- fields(R,Size,Layout)]
    end,
    set(Row,[{show,true},{classes,row_class(R)}]),
    Slot#{last=>R}.

cells(C) when C >= 16#1100; C =:= $W; C =:= $M; C =:= $@ -> 2;
cells(_) -> 1.

cell_count(B) -> lists:sum([cells(C) || <<C/utf8>> <= B]).

clip(_,0) -> <<>>;
clip(B,N) ->
    %% Charge two cells for wide glyphs so a CJK title or long string of
    %% capitals cannot grow the launcher's minimum width past its monitor.
    clip(B,N,[]).

clip(<<>>,_,Acc) -> unicode:characters_to_binary(lists:reverse(Acc));
clip(<<C/utf8,Rest/binary>>,N,Acc) ->
    Cost = cells(C),
    case Cost < N orelse (Cost =:= N andalso Rest =:= <<>>) of
        true -> clip(Rest,N-Cost,[C|Acc]);
        false -> unicode:characters_to_binary(lists:reverse([$…|Acc]))
    end.
