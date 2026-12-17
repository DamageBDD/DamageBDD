%% One short-lived owner per request. The backend can always service Close,
%% including during directory I/O. GTKGS reaps this owner's tree on exit.
-module(erm_portal_dialog).
-export([run/5]).
-ifdef(TEST).
-export([new/3,step/2]).
-endif.
-import(erm_portal_files,[resolve/2]).

run(Method,App,Parent,Title,Opts) ->
    Renderer = monitor(process,gtkgs:server()),
    C = erm_panel_x11_wire:open(),
    try
        Instance = <<"erm-portal-",(binary:encode_hex(crypto:strong_rand_bytes(12)))/binary>>,
        Bounds = erm_portal_x11:bounds(C,Instance),
        Layout = erm_portal_view:layout(Bounds,Method,Opts),
        S = new(Method,Opts,maps:get(per,Layout)),
        View = erm_portal_view:open(Instance,App,Title,Layout,S),
        try
            X = erm_portal_x11:bind(C,Instance,Parent,option(Opts,<<"modal">>,<<"b">>,true)),
            erm_portal_view:show(View#{modal=>maps:get(modal,X)},Method),
            loop(View,S,X,Renderer)
        after gtkgs:destroy(maps:get(window,View)) end
    after erm_panel_x11_wire:close(C) end.

loop(#{window:=Win,entry:=Search,name:=Name}=V,S,#{socket:=Socket}=X,Renderer) ->
    receive
        {'DOWN',Renderer,process,_,_} -> {2,#{}};
        {x11_closed,Socket,_} -> {2,#{}};
        {gtkgs,Win,E,_,_} when E=:=destroy; E=:=hidden -> {1,#{}};
        {gtkgs,Win,keypress,_,[escape|_]} -> {1,#{}};
        {gtkgs,Search,change,_,[#{text:=Text}]} ->
            update({query,latest(Search,Text)},V,S,X,Renderer);
        {gtkgs,Search,keypress,_,['Return',Text]} ->
            update(enter,V,step({query,Text},S),X,Renderer);
        {gtkgs,Name,change,_,[#{text:=Text}]} ->
            update({name,latest(Name,Text)},V,S,X,Renderer);
        {gtkgs,Name,keypress,_,['Return',Text]} ->
            update(accept,V,step({name,Text},S),X,Renderer);
        {gtkgs,_,click,Action,_} ->
            update(Action,V,S,X,Renderer);
        {x11_event,Socket,Packet} ->
            case erm_portal_x11:event(X,Packet) of
                ignore -> loop(V,S,X,Renderer);
                cancel -> {1,#{}};
                A ->
                    %% GTK and the X11 grabs use separate connections.
                    S1 = step({query,latest(Search,gtkgs:read(Search,text))},S),
                    S2 = case Name of
                        none -> S1;
                        _ -> step({name,latest(Name,gtkgs:read(Name,text))},S1)
                    end,
                    update(A,V,S2,X,Renderer)
            end;
        _ -> loop(V,S,X,Renderer)
    end.

latest(Entry,Text) ->
    receive {gtkgs,Entry,change,_,[#{text:=Next}]} -> latest(Entry,Next)
    after 0 -> Text end.

update(A,V,S,X,Renderer) ->
    case step(A,S) of
        {_,_}=Result -> Result;
        Next ->
            View = erm_portal_view:render(V,Next),
            erm_portal_view:focus(View,A,S,Next),
            loop(View,Next,X,Renderer)
    end.

option(Opts,K,T,Default) ->
    case maps:get(K,Opts,none) of {T,V} -> V; _ -> Default end.

new(Method,Opts,Per) ->
    {Folder,Name} = erm_portal_files:initial(Method,Opts),
    Dirs = Method=:=open andalso option(Opts,<<"directory">>,<<"b">>,false),
    Multiple = Method=:=open andalso option(Opts,<<"multiple">>,<<"b">>,false),
    Filters = option(Opts,<<"filters">>,<<"a(sa(us))">>,[]),
    Current = option(Opts,<<"current_filter">>,<<"(sa(us))">>,none),
    Fs = case {Filters,Current} of
        {_,none} -> Filters;
        {[],_} -> [Current];
        _ ->
            case lists:member(Current,Filters) of
                true -> [Current|lists:delete(Current,Filters)];
                false -> Filters
            end
    end,
    Choices = [choice(C) || C <- option(Opts,<<"choices">>,<<"a(ssa(ss)s)">>,[])],
    Label = option(Opts,<<"accept_label">>,<<"s">>,<<>>),
    Targets = case Method of
        save_files ->
            {ok,Paths} = erm_portal_files:targets(Folder,Opts),
            [filename:basename(P) || P <- Paths];
        _ -> []
    end,
    S = #{method=>Method,directory=>Dirs,multiple=>Multiple,accept=>Label,
          filters=>Fs,choices=>Choices,targets=>Targets,folder=>Folder,name=>Name,
          per=>Per,hidden=>false,query=><<>>,path=>false,marked=>[],notice=><<>>,confirm=>none,
          items=>[],matches=>{},pos=>0},
    load(S,Folder).

choice({Id,Label,[],Value}) ->
    choice({Id,Label,[{<<"false">>,<<"Off">>},{<<"true">>,<<"On">>}],Value});
choice({Id,Label,[_|_]=Values,Value}) ->
    case lists:keytake(Value,1,Values) of
        false -> {Id,Label,Values};
        {value,Selected,Rest} -> {Id,Label,[Selected|Rest]}
    end.

rotate([H|T]) -> T++[H].
filter(#{filters:=[]}) -> none;
filter(#{filters:=[F|_]}) -> F.

load(S,Folder) ->
    case erm_portal_files:list(Folder,maps:get(hidden,S),filter(S)) of
        {error,_} -> warning(S,<<"Cannot read this folder">>);
        {ok,Rows} ->
            OnlyDirs = maps:get(directory,S) orelse maps:get(method,S)=:=save_files,
            Items = [R#{key=>string:casefold(maps:get(name,R))} || R <- Rows,
                     not OnlyDirs orelse maps:get(kind,R)=:=dir],
            search(S#{folder=>Folder,items=>Items,marked=>[]},<<>>)
    end.

search(#{items:=Items}=S,Text) ->
    Key = string:casefold(Text),
    Path = is_path(Text),
    Rows = case {Path,Key} of
        {true,_} -> [];
        {_,<<>>} -> Items;
        _ ->
            Pattern = binary:compile_pattern(Key),
            [R || #{key:=K}=R <- Items, binary:match(K,Pattern)=/=nomatch]
    end,
    reset(S#{matches=>list_to_tuple(Rows),pos=>min(1,length(Rows)),query=>Text,path=>Path}).

reset(S) -> S#{confirm=>none,notice=><<>>}.
warning(S,Text) -> S#{confirm=>none,notice=>Text}.

step(cancel,_) -> {1,#{}};
step({query,Text},#{query:=Text}=S) -> S;
step({query,Text},S) -> search(S,Text);
step({name,Text},#{name:=Text}=S) -> S;
step({name,Text},S) -> reset(S#{name=>Text});
step(parent,#{folder:=F}=S) -> load(S,filename:dirname(F));
step(home,S) -> load(S,resolve(<<"/">>,<<"~">>));
step(location,#{folder:=F}=S) ->
    search(S,case F of <<"/">> -> F; _ -> <<F/binary,"/">> end);
step(hidden,#{hidden:=H}=S) -> refresh(S,S#{hidden=>not H});
step(filter,#{filters:=[_,_|_]=Fs}=S) -> refresh(S,S#{filters=>rotate(Fs)});
step(choice,#{choices:=[{Id,Label,Vs}|Rest]}=S) ->
    reset(S#{choices=>[{Id,Label,rotate(Vs)}|Rest]});
step(next_choice,#{choices:=Cs}=S) -> reset(S#{choices=>rotate(Cs)});
step(previous,S) -> move(S,-1);
step(next,S) -> move(S,1);
step(page_up,#{per:=N}=S) -> move(S,-N);
step(page_down,#{per:=N}=S) -> move(S,N);
step({click,I,Path},#{matches:=Rows}=S) when I>0,I=<tuple_size(Rows) ->
    case element(I,Rows) of
        #{path:=Path,kind:=dir} -> load(S,Path);
        #{path:=Path,name:=Name} ->
            case S of
                #{method:=save} -> reset(S#{pos=>I,name=>Name});
                #{multiple:=true} -> mark(S#{pos=>I},Path);
                _ -> reset(S#{pos=>I})
            end;
        _ -> S
    end;
step({toggle,I,Path},#{multiple:=true,matches:=Rows}=S) when I>0,I=<tuple_size(Rows) ->
    case element(I,Rows) of #{path:=Path} -> mark(S#{pos=>I},Path); _ -> S end;
step(mark,#{multiple:=true,directory:=D}=S) ->
    case selected(S) of
        #{kind:=Kind,path:=Path} when (Kind=:=dir)=:=D -> mark(S,Path);
        _ -> S
    end;
step(clear,S) -> reset(S#{marked=>[]});
step(A,#{path:=true,query:=Q,folder:=F}=S) when A=:=enter; A=:=accept ->
    visit(S,resolve(F,Q));
step(enter,S) ->
    case selected(S) of
        #{kind:=dir,path:=Dir} -> load(S,Dir);
        #{kind:=file,name:=Name} when map_get(method,S)=:=save -> reset(S#{name=>Name});
        _ -> accept(S)
    end;
step(accept,S) -> accept(S);
step(_,S) -> S.

refresh(#{folder:=F,query:=Q}=S,Next) ->
    case load(Next,F) of
        #{notice:= <<>>}=Fresh -> search(Fresh,Q);
        #{notice:=Error} -> warning(S,Error)
    end.

accept(#{method:=save,name:=Name,folder:=F}=S) ->
    case Name of
        <<>> -> warning(S,<<"Enter a file name">>);
        _ -> validate(S,[resolve(F,Name)])
    end;
accept(#{method:=save_files,folder:=F,targets:=Names}=S) ->
    validate(S,[filename:join(F,N) || N <- Names]);
accept(#{marked:=[_|_]=Marks}=S) -> validate(S,lists:reverse(Marks));
accept(#{directory:=true,folder:=F}=S) -> validate(S,[F]);
accept(S) ->
    case selected(S) of
        #{path:=Path,kind:=file} -> validate(S,[Path]);
        #{path:=Dir,kind:=dir} -> load(S,Dir);
        _ -> warning(S,<<"Choose a file to continue">>)
    end.

is_path(Q) ->
    Q=:= <<"~">> orelse Q=:= <<".">> orelse Q=:= <<"..">> orelse binary:match(Q,<<"/">>)=/=nomatch.

visit(#{marked:=[_|_]}=S,_) ->
    warning(S,<<"Clear marks before opening another path">>);
visit(S,Path) ->
    case filelib:is_dir(Path) of
        true -> load(S,Path);
        false ->
            case S of
                #{method:=open,directory:=false} -> validate(S,[Path]);
                _ -> warning(S,<<"Folder not found">>)
            end
    end.

move(#{matches:=Rows,pos:=Pos}=S,Delta) ->
    reset(S#{pos=>min(tuple_size(Rows),max(1,Pos+Delta))}).
selected(#{pos:=0}) -> none;
selected(#{matches:=Rows,pos:=I}) -> element(I,Rows).

mark(#{marked:=Marks}=S,Path) ->
    Next = case lists:member(Path,Marks) of
        true -> lists:delete(Path,Marks);
        false -> [Path|Marks]
    end,
    reset(S#{marked=>Next}).

validate(#{method:=Method,directory:=Dir,confirm:=Confirm}=S,Paths) ->
    case erm_portal_files:validate(Method,Dir,Paths) of
        {confirm,URIs} when URIs=/=Confirm ->
            Msg = case Paths of
                [_] -> <<"File exists. Replace it?">>;
                _ -> <<"One or more files exist. Replace them?">>
            end,
            S#{confirm=>URIs,notice=>Msg};
        {error,not_readable} -> warning(S,<<"Selection is no longer readable">>);
        {error,not_writable} -> warning(S,<<"Cannot write to this destination">>);
        {error,_} -> warning(S,<<"Invalid file or folder">>);
        {_,URIs} ->
            Results = #{<<"uris">>=>{<<"as">>,URIs}},
            WithFilter = case filter(S) of
                none -> Results;
                F -> Results#{<<"current_filter">>=>{<<"(sa(us))">>,F}}
            end,
            case maps:get(choices,S) of
                [] -> {0,WithFilter};
                Cs ->
                    Values = [{Id,V} || {Id,_,[{V,_}|_]} <- Cs],
                    {0,WithFilter#{<<"choices">>=>{<<"a(ss)">>,Values}}}
            end
    end.
