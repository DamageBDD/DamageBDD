%% Reusable one-shot GTKGS picker for the ERM X11 desktop. Only the fixed
%% command-line entry point starts a renderer. Embedded callers own theirs.
-module(erm_menu).
-export([pick/2, open/2, main/0]).
-ifdef(TEST).
-export([parse/2, loop/5, touch/2]).
-endif.

-type item() :: binary() | #{label := binary(), value := term(), detail => binary(),
                             icon => binary(), keywords => binary(), urgent => boolean()}.
-type result() :: {ok,term()} | cancel | {error,atom()}.

-spec pick([item()],map()) -> result().
pick(Items,Opts) ->
    Ref = open(Items,Opts),
    receive {erm_menu,Ref,Result} -> Result end.

%% The picker owns all GTKGS objects and dies when its caller exits. Keep
%% input and X11 messages out of the embedding application's mailbox.
-spec open([item()],map()) -> reference().
open(Items,Opts) ->
    Owner = self(),
    Ref = make_ref(),
    spawn(fun() ->
        process_flag(sensitive,true),
        process_flag(trap_exit,true),
        Caller = monitor(process,Owner),
        Result = case claim() of
            true ->
                try choose(Items,Opts,Caller)
                catch _:_ -> {error,unavailable}
                after unregister(?MODULE) end;
            false -> cancel
        end,
        Owner ! {erm_menu,Ref,Result}
    end),
    Ref.

claim() ->
    try register(?MODULE,self()) catch error:badarg -> false end.

choose(Items,Opts,Caller) ->
    true = is_pid(whereis(gtkgs)),
    Backend = monitor(process,gtkgs:server()),
    C = erm_panel_x11_wire:open(),
    try
        Suffix = integer_to_list(erlang:unique_integer([positive])),
        Id = iolist_to_binary(["erm-menu-",os:getpid(),"-",Suffix]),
        {View,Model} = erm_menu_view:open(Items,Opts,Id),
        try
            case erm_menu_x11:bind(C,Id) of
                busy -> cancel;
                Keys ->
                    erm_menu_view:show(View),
                    loop(View,Model,Keys,{Caller,Backend},false)
            end
        after erm_menu_view:close(View) end
    after erm_panel_x11_wire:close(C) end.

%% Coalesce bursts of edits. Activation always uses the entry's current
%% text, even if Enter arrives before the next paint.
loop(#{window:=Win,entry:=Entry}=V,M,#{socket:=Socket}=X,{Caller,Backend}=Watch,Dirty) ->
    receive
        {'DOWN',Caller,process,_,_} -> cancel;
        {'DOWN',Backend,process,_,_} -> {error,renderer_down};
        {x11_closed,Socket,_} -> {error,display_closed};
        {'EXIT',Pid,_} when is_pid(Pid) -> {error,display_closed};
        {gtkgs,Win,E,_,_} when E=:=destroy; E=:=hidden -> cancel;
        {gtkgs,Win,keypress,_,[escape|_]} -> cancel;
        {gtkgs,Entry,change,_,[#{text:=Text}]} ->
            update(V,erm_menu_model:query(M,latest(Entry,Text)),X,Watch,Dirty);
        {gtkgs,Entry,keypress,_,['Return',Text]} ->
            Next = erm_menu_model:query(M,Text),
            finish(erm_menu_model:selection(Next),V,Next,X,Watch,Dirty);
        {gtkgs,_,click,cancel,_} -> cancel;
        {gtkgs,_,click,{choose,Id},_} ->
            finish(erm_menu_model:choose(M,Id),V,M,X,Watch,Dirty);
        {gtkgs,_,click,accept,_} ->
            finish(erm_menu_model:selection(M),V,M,X,Watch,Dirty);
        {gtkgs,_,click,Dir,_} when Dir=:=page_up; Dir=:=page_down ->
            %% Leave the keyboard closed when paging by touch.
            navigate(Dir,V,M,X,Watch,Dirty);
        {gtkgs,_,click,Action,_} ->
            ok = gtkgs:config(Entry,{setfocus,true}),
            navigate(Action,V,M,X,Watch,Dirty);
        {x11_event,Socket,Packet} ->
            navigate(erm_menu_x11:event(X,Packet),V,M,X,Watch,Dirty);
        paint -> loop(erm_menu_view:render(V,M),M,X,Watch,false)
    end.

navigate(cancel,_,_,_,_,_) -> cancel;
navigate(Action,V,M,X,Watch,Dirty) when Action=:=ignore; Action=:=focus ->
    loop(V,M,X,Watch,Dirty);
navigate(Dir,V,M,X,Watch,Dirty) ->
    %% GDK and the passive navigation keys arrive on separate connections.
    %% Resolve the edit already in GTK before moving, even for fast typing.
    Entry = maps:get(entry,V),
    Text = gtkgs:read(Entry,text),
    Current = erm_menu_model:query(M,latest(Entry,Text)),
    update(V,erm_menu_model:move(Current,Dir),X,Watch,Dirty).

latest(Entry,Text) ->
    receive {gtkgs,Entry,change,_,[#{text:=New}]} -> latest(Entry,New)
    after 0 -> Text end.

update(V,M,X,Watch,false) ->
    erlang:send_after(12,self(),paint), loop(V,M,X,Watch,true);
update(V,M,X,Watch,true) -> loop(V,M,X,Watch,true).

finish(none,V,M,X,Watch,Dirty) -> loop(V,M,X,Watch,Dirty);
finish({ok,_}=Result,_,_,_,_,_) -> Result.

%% The interactive CLI and the warm WM session both own a private renderer.
%% Neither uses the panel or the main ERM runtime for input or history.
main() ->
    process_flag(sensitive,true),
    ok = logger:set_primary_config(level,none),
    ok = application:set_env(erm,log_to_file,false),
    Exit = try
        [Mode] = init:get_plain_arguments(),
        Config = erm_panel_sup:renderer(erm_menu),
        restore_path(),
        {ok,Sup} = gtknode4_sup:start_link(Config#{gs=>#{event_log_limit=>0}}),
        unlink(Sup),
        case Mode of
            "serve" ->
                ok = gtknode4:await_ready(6000),
                try erm_menu_session:run(fun launch/2)
                after gen_server:stop(Sup,shutdown,5000) end;
            _ ->
                %% Discover rows during the native renderer handshake.
                Provider = source(Mode),
                ok = gtknode4:await_ready(6000),
                Result = select(Provider),
                gen_server:stop(Sup,shutdown,5000),
                complete(Result)
        end
    catch _:_ -> unavailable() end,
    halt(Exit).

launch(Mode,Index) when Mode =:= "windows"; Mode =:= "tabs" ->
    erm_menu_session:window_index(Mode,Index,fun(Data) ->
        {_,Result} = select({input_options(Mode),parse(Mode,Data),print}),
        Result
    end);
launch(Mode,_) ->
    complete(select(source(Mode))).

select({Opts,Rows,Action}) ->
    Mode = touch(os:getenv("ERM_LAYOUT_PROFILE"),os:getenv("ERM_MENU_TOUCH")),
    {Action,pick(Rows,Opts#{touch=>Mode})}.

touch("pinephone",_) -> phone;
touch(_,Flag) -> Flag=:="1".

complete({Action,{ok,Value}}) -> perform(Action,Value);
complete({_,cancel}) -> 1;
complete({_,{error,_}}) -> unavailable().

restore_path() ->
    case os:getenv("ERM_MENU_DESKTOP_PATH") of
        false -> ok;
        Path -> os:putenv("PATH",Path), os:unsetenv("ERM_MENU_DESKTOP_PATH")
    end.

unavailable() ->
    io:put_chars(standard_error,"ERM menu could not open. Check DISPLAY, GTKGS and the desktop release.\n"),
    69.

perform(print,Text) ->
    ok = io:setopts(standard_io,[{encoding,unicode}]),
    ok = io:put_chars([Text,"\n"]), 0;
perform(Action,Value) ->
    case Action(Value) of
        ok -> 0;
        {error,Message} ->
            io:put_chars(standard_error,[Message,"\n"]),
            erm_menu_exec:status("notify-send",["--","ERM menu",Message],2000),
            1
    end.

source("apps") ->
    provider(#{title=><<"Applications">>,prompt=><<"Search applications…"/utf8>>,
               action=><<"Open">>,empty=><<"No desktop entries found">>},
             erm_appmenu:items(),fun erm_appmenu:activate/1);
source("clipmenu") ->
    provider(#{title=><<"Clipboard">>,prompt=><<"Search clipboard history…"/utf8>>,
               action=><<"Restore">>,rank=>false,empty=><<"Clipboard history is empty">>},
             erm_clipmenu:items(),fun erm_clipmenu:activate/1);
source("passmenu") -> passwords(type,<<"Type">>,erm_passmenu:target());
source("passcopy") -> passwords(copy,<<"Copy">>,{ok,undefined});
source(Mode) ->
    ok = io:setopts(standard_io,[binary,{encoding,unicode}]),
    {input_options(Mode),parse(Mode,read_input(<<>>)),print}.

input_options(Mode) ->
    case Mode of
        "windows" -> #{layout=>windows,title=><<"Windows & tabs">>,rank=>false,action=><<"Switch">>,
                       empty=><<"No open windows or connected tabs">>};
        "tabs" -> #{layout=>windows,title=><<"Browser tabs">>,rank=>false,action=><<"Switch">>,
                    empty=><<"No tabs connected. Check the ERM browser extension.">>};
        "session" -> #{title=><<"Session">>,rank=>false,action=><<"Choose">>};
        _ -> #{title=><<"Choose an item">>}
    end.

passwords(How,Action,Target) ->
    Opts = #{title=><<"Passwords">>,action=>Action,
             prompt=><<"Search password store…"/utf8>>,empty=><<"No password entries found">>},
    case Target of
        {ok,Window} ->
            provider(Opts,erm_passmenu:items(),fun(Value) ->
                erm_passmenu:activate(Value,How,Window)
            end);
        Error -> provider(Opts,Error,undefined)
    end.

provider(Opts,{ok,Rows},Action) -> {Opts,Rows,Action};
provider(Opts,{error,Message},_) -> {Opts#{empty=>Message},[],undefined}.

read_input(Acc) when byte_size(Acc) =< 33554432 ->
    case io:get_chars(standard_io,"",65536) of
        eof -> Acc;
        {error,_} -> error(invalid_input);
        B when is_binary(B) -> read_input(<<Acc/binary,B/binary>>)
    end;
read_input(_) -> error(input_too_large).

parse(_,<<>>) -> [];
parse(Mode,Input) ->
    Input = unicode:characters_to_binary(Input),
    N = byte_size(Input) - 1,
    Data = case Input of <<Prefix:N/binary,10>> -> Prefix; _ -> Input end,
    Lines = binary:split(Data,<<"\n">>,[global]),
    true = length(Lines) =< 50000,
    [line(Mode,string:trim(Line,trailing,[13]),integer_to_binary(I))
     || {I,Line} <- lists:enumerate(0,Lines)].

line("dmenu",Text,_) -> #{label=>Text,value=>Text};
line("index",Text,Id) -> #{label=>Text,value=>Id};
line("session",Text,Id) ->
    Detail = case Text of
        <<"Cancel">> -> <<"Stay here">>;
        <<"Restart ERM">> -> <<"Keep desktop open">>;
        <<"Quit session">> -> <<"Close all apps and log out">>;
        _ -> <<"Lock and keep apps running">>
    end,
    #{label=>Text,detail=>Detail,icon=><<"system-users-symbolic">>,value=>Id};
line(Mode,Text,Id) when Mode=:="windows"; Mode=:="tabs" ->
    [Label,Flags] = binary:split(Text,<<0>>),
    Fields = menu_fields(binary:split(Flags,<<31>>,[global]),#{}),
    {Name,Detail} = case maps:find(<<"detail">>,Fields) of
        {ok,D} -> {Label,D};
        error ->
            %% Older window indexes send one combined label.
            [Left|Right] = binary:split(Label,<<" — "/utf8>>),
            {Left,iolist_to_binary(Right)}
    end,
    IsTab = Mode =:= "tabs" orelse maps:get(<<"kind">>,Fields,undefined) =:= <<"tab">>,
    #{label=>Name,detail=>Detail,keywords=>maps:get(<<"meta">>,Fields,<<>>),
      tag=>maps:get(<<"tag">>,Fields,undefined),
      urgent=>maps:get(<<"urgent">>,Fields,undefined) =:= <<"true">>,value=>Id,
      icon=>case IsTab of true -> <<"web-browser-symbolic">>; false -> <<"focus-windows-symbolic">> end}.

menu_fields([Key,Value|More],Acc) -> menu_fields(More,Acc#{Key=>Value});
menu_fields([],Acc) -> Acc.
