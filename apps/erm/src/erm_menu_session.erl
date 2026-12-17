%% A renderer owned by this WM login. Only five fixed actions travel over
%% hooks. The window index keeps its private snapshot until selection.
-module(erm_menu_session).
-export([run/1, window_index/3]).
-ifdef(TEST).
-export([request/2]).
-endif.

run(Handle) ->
    Pid = os:getpid(),
    Epoch = os:getenv("ERM_MENU_EPOCH"),
    "starting-" ++ _ = Epoch,
    os:unsetenv("ERM_MENU_EPOCH"),
    MenuBin = os:getenv("ERM_MENU_BIN",os:getenv("HLWM_BIN","")),
    os:unsetenv("ERM_MENU_BIN"),
    Index = case filename:pathtype(MenuBin) =:= absolute andalso
                 filelib:is_regular(filename:join(MenuBin,"window-index")) of
        true -> filename:join(MenuBin,"window-index");
        false -> filename:join([code:priv_dir(erm),"herbstluftwm","bin","window-index"])
    end,
    monitor(process,gtkgs:server()),
    Path = os:find_executable("herbstclient"),
    Args = ["--idle","--print0","^(erm_menu|reload)$"],
    %% setpriv prevents the listener outliving a killed VM on Linux.
    {Executable,Argv} = case os:find_executable("setpriv") of
        false -> {Path,Args};
        Guard -> {Guard,["--pdeathsig","KILL","--",Path|Args]}
    end,
    Port = open_port({spawn_executable,Executable},[binary,in,exit_status,stderr_to_stdout,{args,Argv}]),
    try
        %% Older herbstclient versions have no --hook-ready-text. Prove
        %% subscription with a round trip before publishing the live PID.
        ready(Port,Pid,Epoch,20),
        {ok,_} = hc(["and",",","compare","my_erm_menu","=",Epoch,
                    ",","set_attr","my_erm_menu",Pid]),
        serve(Port,list_to_binary(Pid),fun(Mode) -> Handle(Mode,Index) end,undefined,<<>>)
    after
        _ = hc(["and",",","compare","my_erm_menu","=",Pid,
                ",","set_attr","my_erm_menu","off"]),
        erm_dm_ops:stop_port(Port)
    end.

hc(Args) -> erm_menu_exec:run("herbstclient",Args,500,256).

ready(_,_,_,0) -> error(listener_unavailable);
ready(Port,Pid,Epoch,Attempts) ->
    {ok,_} = hc(["emit_hook","erm_menu",Pid,Epoch]),
    Marker = iolist_to_binary(["erm_menu\t",Pid,"\t",Epoch,0]),
    receive
        {Port,{data,Data}} ->
            case binary:match(Data,Marker) of
                nomatch -> ready(Port,Pid,Epoch,Attempts-1);
                _ -> ok
            end;
        {Port,{exit_status,_}} -> error(listener_unavailable)
    after 50 -> ready(Port,Pid,Epoch,Attempts-1)
    end.

serve(Port,Pid,Handle,Worker,Buffer) ->
    receive
        {Port,{data,Bytes}} ->
            {Frames,Rest} = erm_panel_hlwm:frames(Bytes,Buffer),
            Actions = [request(F,Pid) || F <- Frames],
            case lists:member(stop,Actions) of
                true -> stop(Worker);
                false ->
                    Next = dispatch([M || M <- Actions, M =/= ignore],Handle,Worker),
                    serve(Port,Pid,Handle,Next,Rest)
            end;
        {'DOWN',Ref,process,Owner,_} when Worker =:= {Owner,Ref} ->
            serve(Port,Pid,Handle,undefined,Buffer);
        {'DOWN',_,process,_,_} -> stop(Worker);
        {Port,{exit_status,_}} -> stop(Worker)
    end.

%% Close the request first, so a reload cannot report renderer failure
%% to an active picker or accept another selection during shutdown.
stop(undefined) -> 0;
stop({Owner,Ref}) ->
    exit(Owner,shutdown),
    receive {'DOWN',Ref,process,Owner,_} -> 0 after 500 -> 0 end.

request(<<"reload">>,_) -> stop;
request(<<"erm_menu\tstop">>,_) -> stop;
request(Line,Pid) ->
    case binary:split(Line,<<"\t">>,[global]) of
        [<<"erm_menu">>,Pid,Mode] ->
            case lists:member(Mode,[<<"apps">>,<<"passmenu">>,<<"clipmenu">>,
                                    <<"windows">>,<<"tabs">>]) of
                true -> binary_to_list(Mode);
                false -> ignore
            end;
        _ -> ignore
    end.

%% Never queue a second popup or password action behind an active one.
dispatch([Mode|_],Handle,undefined) ->
    spawn_monitor(fun() -> process_flag(sensitive,true), Handle(Mode) end);
dispatch(_,_,Worker) -> Worker.

window_index(Mode,Path,Pick) ->
    Extra = case Mode of "tabs" -> ["--browser-only"]; "windows" -> [] end,
    Port = open_port({spawn_executable,Path},
                     [binary,{packet,4},exit_status,{args,["menu","--picker-pipe"|Extra]}]),
    try
        receive
            {Port,{data,Data}} when byte_size(Data) =< 33554432 ->
                case Pick(Data) of
                    {ok,Index} ->
                        true = port_command(Port,Index),
                        receive {Port,{exit_status,Status}} -> Status
                        after 8000 -> error(activation_timeout) end;
                    cancel -> 1;
                    {error,_} -> 69
                end;
            {Port,_} -> 69
        after 8000 -> error(snapshot_timeout)
        end
    after
        %% EOF is cancellation. Never forward a guessed or default index.
        try port_close(Port) catch error:badarg -> ok end
    end.
