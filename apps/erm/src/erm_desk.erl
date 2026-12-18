%% ERM Desk runs in its own clean VM. Only the primary renderer sends "ready".
%% A WM reload or a settings shortcut therefore never launches a second poller.
-module(erm_desk).
-export([main/0]).
-ifdef(TEST).
-export([prefs/1, location/1, remaining/2, save/2, load/1, may_focus_desktop/1]).
-endif.

main() ->
    process_flag(trap_exit, true),
    Status = try
        [Mode] = init:get_plain_arguments(),
        true = lists:member(Mode, ["start","preview","settings","stop"]),
        Script = filename:join([code:priv_dir(erm),"desk","main.py"]),
        Env = [{K,false} || K <- ["ROOTDIR","BINDIR","EMU","PROGNAME","ERL_EPMD_ADDRESS",
                                  "ERL_CRASH_DUMP","ERM_DESK_PATH","ERM_DESKTOP_RELEASE"]],
        Path = os:getenv("ERM_DESK_PATH", os:getenv("PATH","/usr/bin:/bin")),
        Port = open_port({spawn_executable,"/usr/bin/python3"},
                         [binary, exit_status, {line,32768}, {args,["-B",Script,Mode]},
                          {env,[{"PATH",Path},{"GDK_BACKEND","x11"}|Env]}]),
        loop(#{port=>Port, path=>config(), preview=>Mode =:= "preview",
               jobs=>#{}, timer=>{paused,1500}, tick=>undefined, update=>undefined})
    catch
        _:Reason ->
            io:format(standard_error, "ERM Desk could not start or communicate with GTK (~p).~n",
                      [case is_atom(Reason) of true -> Reason; false -> failed end]),
            1
    end,
    halt(Status).

loop(#{port:=P,jobs:=Jobs,tick:=Tick,update:=Update}=S) ->
    receive
        {P,{exit_status,Code}} -> Code;
        {'EXIT',P,normal} -> 0;
        {'EXIT',P,_} -> 1;
        {P,{data,{eol,Line}}} ->
            Msg = try json:decode(Line) catch error:_ -> invalid end,
            loop(action(Msg,S));
        {P,{data,{noeol,_}}} -> 1;
        {timeout,Tick,focus} -> loop(focus(S));
        {timeout,Update,weather} -> loop(refresh(S));
        {'DOWN',Ref,process,_,Reason} when is_map_key(Ref,Jobs) ->
            {Kind,Target} = maps:get(Ref,Jobs),
            Result = case Reason of {reply,{ok,V}} -> V; _ -> null end,
            loop(complete(Kind,Target,Result,S#{jobs:=maps:remove(Ref,Jobs)}));
        _ -> loop(S)
    end.

emit(#{port:=P},Msg) ->
    port_command(P,[json:encode(Msg),$\n]).

action(#{<<"op">> := <<"ready">>},#{path:=Path}=S) when not is_map_key(prefs,S) ->
    Prefs = load(Path),
    emit(S,#{prefs=>Prefs}),
    refresh(S#{prefs=>Prefs});
action(#{<<"op">> := <<"set">>,<<"values">> := Patch},#{prefs:=Old}=S) when is_map(Patch) ->
    New = prefs(maps:merge(Old,Patch)),
    case maps:get(preview,S) orelse save(maps:get(path,S),New) =:= ok of
        false ->
            emit(S,#{prefs=>Old,error=><<"Could not save desktop settings.">>}), S;
        true ->
            emit(S,#{prefs=>New}),
            S1 = S#{prefs:=New},
            S2 = case maps:get(<<"focus">>,New) of
                false -> focus(S1#{timer:={paused,1500}});
                true -> S1
            end,
            case location(Old) =:= location(New) andalso
                 maps:get(<<"city">>,Old) =:= maps:get(<<"city">>,New) of
                true -> S2;
                false -> refresh(S2)
            end
    end;
action(#{<<"op">> := <<"search">>,<<"city">> := Query},S) when is_binary(Query) ->
    worker(search,Query,fun() -> erm_desk_weather:search(Query) end,S);
action(#{<<"op">> := <<"refresh">>},S) -> refresh(S);
action(#{<<"op">> := <<"focus">>,<<"xid">> := Id,<<"time">> := Time},S)
  when is_integer(Id), Id > 0, Id < 1 bsl 32, is_integer(Time), Time >= 0, Time < 1 bsl 32 ->
    worker(focus,Id,fun() -> keyboard_focus(Id,Time) end,S);
action(#{<<"op">> := <<"reset">>},S) -> focus(S#{timer:={paused,1500}});
action(#{<<"op">> := <<"toggle">>},#{timer:=Timer}=S) ->
    Now = erlang:monotonic_time(millisecond),
    Next = case Timer of
        {paused,N} -> {running,Now+N*1000};
        {running,_} -> {paused,max(1,remaining(Timer,Now))}
    end,
    focus(S#{timer:=Next});
action(_,S) -> S.

%% herbstluftwm leaves DESKTOP windows unmanaged. Taking focus from an active
%% client here would leave the WM believing that client still owns the keyboard.
keyboard_focus(Id,Time) ->
    try
        #{root:=Root} = C = erm_panel_x11_wire:open(),
        try
            Atom = erm_panel_x11_wire:intern(C,<<"_NET_ACTIVE_WINDOW">>),
            Reply = erm_panel_x11_wire:ask(C,get_property,0,
                       <<Root:32/native,Atom:32/native,33:32/native,0:32,1:32/native>>),
            case may_focus_desktop(Reply) of
                false -> ok;
                true ->
                    %% X11 rejects clicks older than the last focus transition.
                    erm_panel_x11_wire:send(C,set_input_focus,1,<<Id:32/native,Time:32/native>>),
                    _ = erm_panel_x11_wire:ask(C,get_input_focus,0,<<>>),
                    ok
            end
        after erm_panel_x11_wire:close(C) end
    catch _:_ -> unavailable end.

%% Before the first client the property is absent. On an empty tag the WM
%% reports a single WINDOW (XA_WINDOW = 33) with ID None. Ignore malformed replies.
may_focus_desktop(<<1,0,_:16,0:128,_:96>>) -> true;
may_focus_desktop(<<1,32,_:16,1:32/native,33:32/native,0:32,1:32/native,_:96,0:32>>) -> true;
may_focus_desktop(_) -> false.

remaining({paused,N},_) -> N;
remaining({running,End},Now) -> max(0,(End-Now+999) div 1000).

focus(#{timer:=Timer,tick:=Tick}=S) ->
    cancel(Tick),
    N = remaining(Timer,erlang:monotonic_time(millisecond)),
    case Timer of
        {running,_} when N =:= 0 ->
            emit(S,#{done=>true}), focus(S#{timer:={paused,1500},tick:=undefined});
        {running,_} ->
            emit(S,#{seconds=>N,running=>true}),
            S#{tick:=erlang:start_timer(1000,self(),focus)};
        _ ->
            emit(S,#{seconds=>N,running=>false}), S#{tick:=undefined}
    end.

cancel(undefined) -> ok;
cancel(T) -> erlang:cancel_timer(T).

location(#{<<"weather">>:=true,<<"city">>:=#{<<"lat">>:=Lat,<<"lon">>:=Lon}}) -> {Lat,Lon};
location(_) -> none.

refresh(#{prefs:=Prefs,update:=Old}=S) ->
    cancel(Old),
    case location(Prefs) of
        none -> S#{update:=undefined};
        {Lat,Lon}=Target ->
            Next = erlang:start_timer(1800000,self(),weather),
            worker(weather,Target,fun() -> erm_desk_weather:fetch(Lat,Lon) end,S#{update:=Next})
    end.

%% A single bounded request per kind. Coalesce location changes, never
%% attribute an old response to a new city.
worker(Kind,Target,F,#{jobs:=Jobs}=S) ->
    case lists:keymember(Kind,1,maps:values(Jobs)) of
        true when Kind =:= search ->
            emit(S,#{results=>null,query=>Target}), S;
        true -> S;
        false ->
            {_,Ref} = spawn_monitor(fun() -> exit({reply,F()}) end),
            S#{jobs:=Jobs#{Ref=>{Kind,Target}}}
    end.

complete(focus,_,_,S) -> S;
complete(weather,Target,Result,#{prefs:=Prefs}=S) ->
    case location(Prefs) of
        Target -> emit(S,#{weather=>Result}), S;
        none -> S;
        _ -> refresh(S)
    end;
complete(search,Query,Result,S) -> emit(S,#{results=>Result,query=>Query}), S.

config() ->
    Root = os:getenv("XDG_CONFIG_HOME",""),
    Base = case filename:pathtype(Root) of
        absolute -> Root;
        _ -> filename:join(os:getenv("HOME"),".config")
    end,
    filename:join([Base,"erm","desk.json"]).

load(Path) ->
    try
        {ok,F} = file:open(Path,[raw,binary,read]),
        {ok,B} = try file:read(F,65537) after file:close(F) end,
        true = byte_size(B) =< 65536,
        prefs(json:decode(B))
    catch _:_ ->
        Legacy = filename:join(os:getenv("HOME"),".wallpaper"),
        case filelib:is_regular(Legacy) of
            true -> prefs(#{<<"image">>=>unicode:characters_to_binary(Legacy)});
            false -> prefs(#{})
        end
    end.

save(Path,Data) ->
    Temp = Path ++ "." ++ os:getpid() ++ ".tmp",
    try
        ok = filelib:ensure_dir(Path),
        {ok,F} = file:open(Temp,[raw,binary,write,exclusive]),
        try
            try
                ok = file:change_mode(Temp,8#600),
                ok = file:write(F,[json:encode(Data),$\n]),
                ok = file:sync(F)
            after file:close(F) end,
            ok = file:rename(Temp,Path)
        after file:delete(Temp) end
    catch _:_ -> error end.

%% Never convert external IDs or setting keys into atoms.
prefs(Data) ->
    Flags = #{<<"icons">>=>true,<<"hidden">>=>false,<<"clock">>=>true,
              <<"hour12">>=>false,<<"weather">>=>true,<<"focus">>=>true,
              <<"cat">>=>true,<<"single">>=>false,<<"fit">>=>false},
    Base = maps:map(fun(K,Default) ->
        case maps:get(K,Data,Default) of B when is_boolean(B) -> B; _ -> Default end
    end,Flags),
    Theme = case maps:get(<<"theme">>,Data,none) of
        <<"night">> -> <<"night">>;
        <<"dawn">> -> <<"dawn">>;
        _ -> <<"dusk">>
    end,
    City = case maps:get(<<"city">>,Data,null) of
        #{<<"lat">>:=X,<<"lon">>:=Y,<<"name">>:=CityName}
          when is_number(X), abs(X) =< 90, is_number(Y), abs(Y) =< 180,
               is_binary(CityName), byte_size(CityName) > 0, byte_size(CityName) =< 400 ->
            #{<<"lat">>=>X,<<"lon">>=>Y,<<"name">>=>CityName};
        _ -> null
    end,
    Image = case maps:get(<<"image">>,Data,null) of
        <<"/",_/binary>>=I when byte_size(I) =< 4096 -> I;
        _ -> null
    end,
    Pins = case maps:get(<<"pins">>,Data,[]) of
        L when is_list(L) ->
            lists:sublist(lists:uniq([K || K <- L, is_binary(K), byte_size(K) =< 255,
                              binary:match(K,[<<"/">>,<<0>>]) =:= nomatch,
                              filename:extension(K) =:= <<".desktop">>]),48);
        _ -> []
    end,
    Base#{<<"theme">>=>Theme,<<"city">>=>City,<<"image">>=>Image,<<"pins">>=>Pins}.
