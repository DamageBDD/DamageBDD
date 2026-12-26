%% Fixed page of GTKGS widgets. File names are plain text, never markup.
-module(erm_portal_view).
-export([layout/3,open/5,render/2,focus/4,show/2]).

layout({W,H},Method,Opts) ->
    Extra = lists:any(fun(K) -> maps:is_key(K,Opts) end,
                      [<<"filters">>,<<"current_filter">>,<<"choices">>]),
    Width = max(280,min(W-36,790)),
    Dense = H < 550 orelse Width < 550,
    Row = case Dense of true -> 36; false -> 46 end,
    Header = case Dense of true -> 197; false -> 240 end
        + case Extra of true -> 44; false -> 0 end
        + case Method of open -> 0; _ -> 51 end,
    Per = max(1,min(9,(H-Header-40) div Row)),
    #{width=>Width,height=>Header+Per*Row,per=>Per,dense=>Dense}.

open(Instance,App,Title,#{width:=W,height:=H,per:=N,dense:=Dense}=Layout,S) ->
    Priv = case code:priv_dir(erm) of {error,_} -> filename:absname("apps/erm/priv"); P -> P end,
    {ok,Css} = file:read_file(filename:join(Priv,"portal.css")),
    ok = gtkgs:set_themed_stylesheet(erm_portal,Css),
    Style = case Dense of true -> "erm_portal ep_dense"; false -> "erm_portal" end,
    T = case Title of <<>> -> default_label(S); _ -> clip(Title,max(10,(W-115) div 17)) end,
    Win = widget(window,gtkgs:server(),[{title,T},{wm_class,"erm_portal"},
        {wm_instance,Instance},{width,W},{height,H},{show,false},{chat_shortcuts,true},{class,Style}]),
    Root = box(Win,vertical,"ep_sheet"),
    Top = box(Root,horizontal,"ep_top"),
    label(Top,<<"ECAI">>,"ep_brand"),
    label(Top,T,"ep_title"),
    space(Top),
    case W >= 500 of
        true ->
            Source = case App of <<>> -> <<"Local application">>; _ -> App end,
            label(Top,clip(Source,(W-100) div 24),"ep_source");
        false -> ok
    end,
    Nav = box(Root,horizontal,"ep_nav"),
    icon(Nav,"go-home-symbolic",home,"ep_tool",<<"Home   Alt+Home">>),
    icon(Nav,"go-up-symbolic",parent,"ep_tool",<<"Parent folder   Alt+Up">>),
    Path = button(Nav,<<>>,location,"ep_path",<<"Edit location   Ctrl+L">>),
    space(Nav),
    Hidden = icon(Nav,"view-reveal-symbolic",hidden,"ep_tool",<<"Toggle hidden files   Ctrl+H">>),
    Name = file_name(Root,S,W),
    Find = box(Root,horizontal,"ep_search"),
    icon(Find,"system-search-symbolic",search,"ep_glass",<<"Filter this folder">>),
    Search = entry(Find,<<"Filter or enter a path">>,<<>>),
    case Dense of false -> button(Find,<<"Ctrl L">>,location,"ep_key",<<"Edit location">>); true -> ok end,
    Options = options(Root,S),
    List = widget(frame,Root,[{orient,vertical},{class,"ep_list"},{vexpand,true}]),
    Slots = [slot(List) || _ <- lists:seq(1,N)],
    Empty = label(List,<<>>,"ep_empty"),
    Info = box(Root,horizontal,"ep_info"),
    Notice = label(Info,<<>>,"ep_help"),
    space(Info),
    Clear = button(Info,<<>>,clear,"ep_clear",<<"Clear all marks">>),
    Bottom = box(Root,horizontal,"ep_bottom"),
    icon(Bottom,"go-previous-symbolic",page_up,"ep_tool",<<"Previous page   PgUp">>),
    Count = label(Bottom,<<>>,"ep_count"),
    icon(Bottom,"go-next-symbolic",page_down,"ep_tool",<<"Next page   PgDn">>),
    space(Bottom),
    button(Bottom,<<"Cancel">>,cancel,"ep_cancel",<<"Cancel   Esc">>),
    Accept = button(Bottom,<<>>,accept,"ep_accept",<<"Accept   Ctrl+Enter">>),
    render(#{window=>Win,entry=>Search,name=>Name,slots=>Slots,path=>Path,opts=>Options,
             hidden=>Hidden,notice=>Notice,count=>Count,clear=>Clear,accept=>Accept,
             empty=>Empty,layout=>Layout},S).

file_name(Root,#{method:=save,name:=Name},_) ->
    Bar = box(Root,horizontal,"ep_search ep_filename"),
    label(Bar,<<"Name">>,"ep_caption"),
    entry(Bar,<<"File name">>,Name);
file_name(Root,#{method:=save_files,targets:=Names},W) ->
    Text = iolist_to_binary(lists:join(<<", ">>,Names)),
    N = integer_to_binary(length(Names)),
    label(Root,<<N/binary," to save   ",(clip(Text,max(10,(W-190) div 9)))/binary>>,"ep_targets"),
    none;
file_name(_,_,_) -> none.

options(_,#{filters:=[],choices:=[]}) -> {none,none};
options(Root,#{filters:=Fs,choices:=Cs}) ->
    Bar = box(Root,horizontal,"ep_options"),
    Filter = case Fs of
        [] -> none;
        _ -> button(Bar,<<>>,filter,"ep_option",<<"Cycle file types">>)
    end,
    Choice = case Cs of
        [] -> none;
        _ -> button(Bar,<<>>,choice,"ep_option",<<"Change option">>)
    end,
    case length(Cs)>1 of
        true -> icon(Bar,"go-next-symbolic",next_choice,"ep_tool",<<"Next option">>);
        false -> ok
    end,
    {Filter,Choice}.

widget(T,P,Opts) -> {gtkgs_ref,_,_} = gtkgs:create(T,P,Opts).
box(P,O,C) -> widget(frame,P,[{orient,O},{class,C}]).
space(P) -> widget(frame,P,[{hexpand,true}]).
label(P,L,C) -> widget(label,P,[{label,L},{class,C},{align,start}]).
entry(P,Prompt,Text) ->
    widget(entry,P,[{class,"ep_input"},{text,Text},{placeholder,Prompt},{accessible_label,Prompt},
                    {change_events,true},{width_chars,5},{hexpand,true}]).
icon(P,I,A,C,Hint) ->
    widget(button,P,[{icon_name,I},{icon_size,17},{class,C},{data,A},
                     {accessible_label,Hint},{tooltip,Hint}]).
button(P,L,A,C,Hint) ->
    widget(button,P,[{label,L},{class,C},{data,A},{accessible_label,Hint},{tooltip,Hint}]).
set(Ref,Props) -> ok = gtkgs:config(Ref,Props).

slot(List) ->
    Row = box(List,horizontal,"ep_row"),
    Icon = widget(button,Row,[{class,"ep_icon"},{icon_name,"folder-symbolic"},{icon_size,20}]),
    Name = widget(button,Row,[{class,"ep_name"}]),
    Gap = widget(button,Row,[{class,"ep_gap"},{hexpand,true}]),
    Detail = widget(button,Row,[{class,"ep_detail"}]),
    #{row=>Row,icon=>Icon,name=>Name,gap=>Gap,detail=>Detail}.

show(#{window:=Win,entry:=Entry,name:=Name,modal:=Modal},Method) ->
    set(Win,[{modal,Modal},{show,true}]),
    set(case Method of save -> Name; _ -> Entry end,{setfocus,true}).

%% Clicking a file selects it. Only an explicit action can grant access.
focus(_, {query,_},_,_) -> ok;
focus(_, {name,_},_,_) -> ok;
focus(#{entry:=Entry},location,_,#{query:=Q}) -> set(Entry,[{text,Q},{setfocus,true}]);
focus(#{name:=Name},_,#{name:=Old},#{name:=New}) when Old=/=New ->
    set(Name,[{text,New},{setfocus,true}]);
focus(#{entry:=Entry},_,#{query:=Q},#{query:= <<>>}) when Q=/= <<>> ->
    set(Entry,[{text,<<>>},{setfocus,true}]);
focus(#{entry:=Entry},_,_,_) -> set(Entry,{setfocus,true}).

render(#{slots:=Slots,layout:=#{width:=W}}=V,
       #{pos:=Pos,matches:=Rows,per:=Per,marked:=Marks}=S) ->
    N = tuple_size(Rows),
    First = max(0,Pos-1) div Per * Per + 1,
    Visible = [{I,element(I,Rows),I=:=Pos,lists:member(maps:get(path,element(I,Rows)),Marks)}
               || I <- lists:seq(First,min(N,First+Per-1))],
    Page = Visible++lists:duplicate(Per-length(Visible),none),
    Painted = lists:zipwith(fun(R,Data) -> paint(R,Data,W,S) end,Slots,Page),
    %% Moving the cursor need only repaint two rows and the count. Keep
    %% keystrokes in GtkEntry so programmatic updates never move its caret.
    Summary = maps:with([folder,hidden,marked,notice,filters,choices,path],S),
    Current = {N,Summary,action(S)},
    case maps:get(status,V,none) of
        Current -> ok;
        _ -> status(V,S,W,N)
    end,
    set(maps:get(count,V),{label,io_lib:format("~B / ~B",[Pos,N])}),
    V#{slots=>Painted,status=>Current}.

paint(#{last:=D}=R,D,_,_) -> R;
paint(#{row:=Row}=R,none,_,_) -> set(Row,{show,false}), R#{last=>none};
paint(#{row:=Row}=R,{I,#{path:=Path,name:=Name,kind:=Kind,size:=Size}=Item,Selected,Marked}=D,
      W,#{multiple:=Multi,directory:=Dirs}) ->
    case maps:get(last,R,none) of
        {I,Item,_,Marked} -> ok;
        _ ->
            Action = {data,{click,I,Path}},
            CanMark = Multi andalso (Kind=:=dir)=:=Dirs,
            Toggle = case CanMark of true -> {data,{toggle,I,Path}}; false -> Action end,
            Icon = case {Marked,CanMark,Kind} of
                {true,_,_} -> "object-select-symbolic";
                {_,true,_} -> "checkbox-symbolic";
                {_,_,dir} -> "folder-symbolic";
                _ -> file_icon(filename:extension(Name))
            end,
            Detail = case Kind of dir -> <<"Folder   ›"/utf8>>; file -> bytes(Size) end,
            Hint = clip(Name,200),
            set(maps:get(icon,R),[Toggle,{icon_name,Icon},{accessible_label,Hint}]),
            set(maps:get(name,R),[Action,{label,clip(Name,max(7,(W-189) div 10))},{tooltip,Hint},
                                  {accessible_label,Hint}]),
            set(maps:get(gap,R),[Action,{accessible_label,Hint}]),
            set(maps:get(detail,R),[Action,{label,Detail},{accessible_label,Detail}])
    end,
    Class = "ep_row" ++ case Selected of true -> " ep_selected"; false -> "" end
        ++ case Marked of true -> " ep_marked"; false -> "" end
        ++ case Kind of dir -> " ep_folder"; _ -> "" end,
    set(Row,[{show,true},{classes,Class}]), R#{last=>D}.

file_icon(E) when E=:= <<".png">>; E=:= <<".jpg">>; E=:= <<".webp">>; E=:= <<".jpeg">> ->
    "image-x-generic-symbolic";
file_icon(_) -> "text-x-generic-symbolic".

bytes(B) when B<1024 -> <<(integer_to_binary(B))/binary," B">>;
bytes(B) when B<1048576 -> iolist_to_binary(io_lib:format("~.1f KB",[B/1024]));
bytes(B) when B<1073741824 -> iolist_to_binary(io_lib:format("~.1f MB",[B/1048576]));
bytes(B) -> iolist_to_binary(io_lib:format("~.1f GB",[B/1073741824])).

status(V,#{folder:=Folder,marked:=Marks,notice:=Msg,hidden:=Hidden}=S,W,N) ->
    Path = display_path(Folder),
    set(maps:get(path,V),[{label,tail(Path,max(10,(W-200) div 10))},{tooltip,clip(Folder,240)}]),
    set(maps:get(hidden,V),{classes,case Hidden of true -> "ep_tool ep_active"; false -> "ep_tool" end}),
    set(maps:get(empty,V),[{show,N=:=0},{label,empty(S)}]),
    set(maps:get(clear,V),[{show,Marks=/=[]},{label,io_lib:format("Clear ~B selected",[length(Marks)])}]),
    Hint = case {Msg,W} of
        {<<>>,Width} when Width<625 -> <<"↑ ↓   Move     ↵   Choose     Esc   Cancel"/utf8>>;
        {<<>>,_} -> help(S);
        _ -> Msg
    end,
    Style = case Msg of <<>> -> "ep_help"; _ -> "ep_help ep_warning" end,
    Room = case Marks of [] -> W-60; _ -> W-190 end,
    set(maps:get(notice,V),[{label,clip(Hint,max(12,Room div 7))},{classes,Style}]),
    Label = action(S),
    set(maps:get(accept,V),[{label,clip(Label,max(8,min(22,(W-245) div 10)))},{accessible_label,Label}]),
    {Filter,Choice} = maps:get(opts,V),
    Len = max(8,(W-130) div 20),
    case maps:get(filters,S) of
        [] -> ok;
        [{Title,_}|_] -> set(Filter,{label,clip(<<"Type   ",Title/binary>>,Len)})
    end,
    case maps:get(choices,S) of
        [] -> ok;
        [{_,Text,[{_,Val}|_]}|_] -> set(Choice,{label,clip(<<Text/binary,"   ",Val/binary>>,Len)})
    end.

display_path(Folder) ->
    Home = unicode:characters_to_binary(os:getenv("HOME","/")),
    Len = byte_size(Home),
    case Folder of
        Home -> <<"~">>;
        <<Home:Len/binary,"/",Rest/binary>> -> <<"~/",Rest/binary>>;
        _ -> Folder
    end.

empty(#{query:= <<>>}) -> <<"No items to show">>;
empty(#{path:=true}) -> <<"Press Enter to go to this path">>;
empty(_) -> <<"No matches">>.
help(#{multiple:=true}) -> <<"Ctrl+Space   Mark      Ctrl+Enter   Accept      Esc   Cancel">>;
help(#{directory:=true}) -> <<"Enter   Open folder      Ctrl+Enter   Choose this folder">>;
help(#{method:=save_files}) -> <<"Enter   Open folder      Ctrl+Enter   Save here">>;
help(#{method:=save}) -> <<"Ctrl+Enter   Save      Alt+Up   Parent      Esc   Cancel">>;
help(_) -> <<"↑ ↓  Move     Enter  Choose     Alt+↑  Parent     Ctrl+H  Hidden     Esc  Cancel"/utf8>>.

action(#{confirm:=C}) when C=/=none -> <<"Replace">>;
action(#{path:=true,method:=M,directory:=D}) when M=/=open; D -> <<"Go to folder">>;
action(#{method:=open,directory:=false,pos:=I,matches:=Rows,marked:=[]})
        when I>0,map_get(kind,element(I,Rows))=:=dir -> <<"Open folder">>;
action(#{accept:= <<>>}=S) -> default_label(S);
action(#{accept:=Text}) -> binary:replace(Text,<<"_">>,<<>>).
default_label(#{method:=open,directory:=true}) -> <<"Select folder">>;
default_label(#{method:=open}) -> <<"Open">>;
default_label(_) -> <<"Save">>.

%% Keep the current directory in view on a deep path.
tail(Path,N) ->
    Reverse = fun(B) -> unicode:characters_to_binary(string:reverse(B)) end,
    Reverse(clip(Reverse(Path),N)).

%% Bound the GTK minimum size, and neutralise direction overrides and
%% controls without changing the actual file name passed back to the broker.
clip(B,N) -> clip(B,N,[]).
clip(<<>>,_,Acc) -> unicode:characters_to_binary(lists:reverse(Acc));
clip(<<C/utf8,T/binary>>,N,Acc) ->
    Ch = case C of
        _ when C<32; C>=127,C=<159; C>=16#2028,C=<16#202e; C>=16#2066,C=<16#2069 -> 16#fffd;
        _ -> C
    end,
    Cost = case Ch>=16#1100 orelse Ch=:=$W orelse Ch=:=$M of true -> 2; false -> 1 end,
    case Cost=<N of
        true -> clip(T,N-Cost,[Ch|Acc]);
        false -> unicode:characters_to_binary(lists:reverse([$…|Acc]))
    end.
