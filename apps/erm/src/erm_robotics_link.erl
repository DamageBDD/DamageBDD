%% A single short-lived, monitored native port owns each BlueZ transaction.
%% The GTK owner never blocks in D-Bus. No shell, PATH search or remote input.
-module(erm_robotics_link).
-export([start/1, send/2, plan/1, address/1, model/1, supported/1]).

plan(#{saved:=true}) -> {error,saved};
plan(#{transport:=Info}) when Info=/=undefined -> {error,used};
plan(#{phase:=done,plan:=P,result:=R}) when is_map(R) ->
    case erm_robotics_kit:validate(P) of
        ok ->
            Ms=[T || {motor,_,_,_,T} <- P],
            case lists:sum(Ms)=<3000 andalso lists:all(fun(T)->T=:=500 orelse T=:=1000 end,Ms) of
                false -> {error,motors};
                true ->
                    case erm_robotics_kit:simulate(P) of
                        {ok,R} -> {ok,lists:flatten(lists:join(",",[token(B)||B<-P]))};
                        _ -> {error,simulate}
                    end
            end;
        _ -> {error,simulate}
    end;
plan(_) -> {error,simulate}.

token({led,off})->"l0";
token({led,red})->"l1";
token({led,yellow})->"l3";
token({led,green})->"l4";
token({led,blue})->"l6";
token({motor,M,D,V,T})->io_lib:format("m~B~B~B:~B",[M,D,V,T]);
token({wait,T})->["w",integer_to_list(T)];
token(stop)->"s".

address(B) when is_binary(B),byte_size(B)=:=17 ->
    re:run(B,"^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$",[{capture,none}])=:=match;
address(_) -> false.

valid_name(Name) when is_binary(Name),byte_size(Name)>0,byte_size(Name)=<32 ->
    re:run(Name,"^[A-Za-z0-9._-]+\\z",[{capture,none}])=:=match;
valid_name(_) -> false.

%% Advertised product codes are hints, never proof of ownership or firmware.
%% The native helper rechecks the exact selected name, address and GATT paths.
model(Name) ->
    case string:lowercase(Name) of
        <<"apitortj",_/binary>> -> <<"Robot J">>;
        <<"apitortx",_/binary>> -> <<"Robot X">>;
        <<"apitorts",_/binary>> -> <<"Robot S">>;
        <<"apitortq",_/binary>> -> <<"Robot Q">>;
        <<"apitortr",_/binary>> -> <<"Robot R">>;
        <<"apitortw",_/binary>> -> <<"Wheels">>;
        _ -> <<"Unknown">>
    end.

supported({Addr,Name}) ->
    address(Addr) andalso valid_name(Name) andalso model(Name)=:= <<"Robot J">>;
supported(_) -> false.

start(setup) -> spawn_link_job(["setup"],setup);
start(scan) -> spawn_link_job(["scan"],scan);
%% Older helpers must reject this command before connecting to the hub.
start({connect,{Address,Name}=Hub,T}) ->
    case {supported(Hub),plan(T)} of
        {true,{ok,Tokens}} -> spawn_link_job(["supervised",binary_to_list(Address),binary_to_list(Name),Tokens],approval);
        _ -> {error,invalid}
    end.

spawn_link_job(Args,Mode) ->
    case code:priv_dir(erm) of
        {error,_} -> {error,missing};
        D ->
            Exe=filename:join([D,"bin","erm_apitor"]),
            case filelib:is_regular(Exe) of
                false -> {error,missing};
                true ->
                    Owner=self(), Key=make_ref(),
                    {Pid,Mon}=spawn_monitor(fun()->worker(Owner,Key,Exe,Args,Mode) end),
                    {ok,{Pid,Mon,Key}}
            end
    end.

send({Pid,_,Key},Action) -> Pid ! {Key,Action},ok;
send(undefined,_) -> ok.

worker(Owner,Key,Exe,Args,Mode) ->
    process_flag(trap_exit,true),
    Watch=monitor(process,Owner),
    Reply=fun(E)->Owner ! {apitor,Key,E} end,
    Result=try open_port({spawn_executable,Exe},[exit_status,use_stdio,binary,
                                                  {line,160},{args,Args}]) of
        Port ->
            try io_loop(Port,Key,Watch,Reply,Mode,deadline(Mode),none)
            catch _:_ -> stop(Port),{error,<<"protocol">>}
            after close(Port)
            end
    catch error:_ -> {error,<<"missing">>}
    end,
    Reply({finished,Result}).

deadline(setup) -> now_ms()+105000;
deadline(scan) -> now_ms()+20000;
deadline(approval) -> now_ms()+75000;
deadline(link) -> now_ms()+25000;
deadline(ready) -> now_ms()+15000;
deadline(active) -> now_ms()+22000;
deadline(stopping) -> now_ms()+5500.
now_ms() -> erlang:monotonic_time(millisecond).

%% APPROVED, READY and GO are distinct, single-use states. An unexpected line, a
%% missed deadline or a dead owner requests a stop and closes the pipe.
io_loop(Port,Key,Watch,Reply,Mode,Until,Final) ->
    Next=fun(M,T,F)->io_loop(Port,Key,Watch,Reply,M,T,F) end,
    Halt=fun() -> stop(Port),Next(stopping,deadline(stopping),none) end,
    receive
        {'DOWN',Watch,process,_,_} -> stop(Port),{error,<<"owner">>};
        {Key,stop} when Mode=/=stopping -> Halt();
        {Key,go} when Mode=:=ready,Final=:=none ->
            case now_ms()<Until of
                true -> true=port_command(Port,<<"GO\n">>),Next(active,deadline(active),none);
                false -> Halt()
            end;
        {Port,{data,{eol,<<"ERROR ",Why/binary>>}}} ->
            Next(Mode,Until,{error,Why});
        {Port,{data,{eol,<<"SETTING ",Stage/binary>>}}} when Mode=:=setup,Final=:=none ->
            case Stage of
                <<"scan">> -> Reply(scanning),Next(scan,deadline(scan),none);
                <<"service">> -> Reply(service),Next(Mode,Until,none);
                <<"power">> -> Reply(power),Next(Mode,Until,none);
                _ -> Halt()
            end;
        {Port,{data,{eol,<<"APPROVED">>}}} when Mode=:=approval,Final=:=none ->
            Reply(approved),Next(link,deadline(link),none);
        {Port,{data,{eol,<<"DONE">>}}} when Final=:=none,(Mode=:=scan orelse Mode=:=active) ->
            Next(Mode,Until,ok);
        {Port,{data,{eol,<<"DEVICE ",Addr:17/binary," ",Name/binary>>}}} when Mode=:=scan,Final=:=none ->
            true=address(Addr),true=valid_name(Name),
            Reply({device,{Addr,Name}}),Next(Mode,Until,none);
        {Port,{data,{eol,<<"READY">>}}} when Mode=:=link,Final=:=none ->
            End=deadline(ready),Reply({ready,End}),Next(ready,End,none);
        {Port,{data,{eol,<<"STEP ",Number/binary>>}}} when Mode=:=active,Final=:=none ->
            N=binary_to_integer(Number),true=N>=1 andalso N=<16,
            Reply({step,N}),Next(active,Until,none);
        {Key,go} -> Halt();
        {Port,{data,_}} when Mode=:=stopping -> Next(Mode,Until,Final);
        {Port,{data,_}} -> Halt();
        {Port,{exit_status,Exit}} ->
            case {Exit,Final,Mode} of
                {0,ok,_} -> ok;
                {_,{error,_}=Error,_} -> Error;
                {_,_,stopping} -> {error,<<"stopped">>};
                _ -> {error,<<"lost">>}
            end;
        {'EXIT',Port,Reason} when Reason=/=normal -> {error,<<"lost">>}
    after max(0,Until-now_ms()) ->
        case Mode of
            stopping -> {error,<<"stop_failed">>};
            _ -> Reply(timeout),Halt()
        end
    end.

stop(P) -> try port_command(P,<<"STOP\n">>) catch error:_ -> false end.
close(P) -> try port_close(P) catch error:_ -> false end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
done(P) ->
    {ok,R}=erm_robotics_kit:simulate(P),
    #{phase=>done,saved=>false,plan=>P,result=>R}.
identify_test() ->
    A= <<"00:11:22:33:44:55">>,
    ?assert(supported({A,<<"aPiToRtJ-0021">>})),
    ?assertNot(supported({A,<<"ApitorTJ\n">>})),
    ?assertNot(supported({A,<<"ApitorTJ",0>>})),
    ?assertNot(supported({A,<<"ApitorTJ",0:256>>})),
    P=done([{led,red}]),
    lists:foreach(fun({Name,Expected})->
        ?assertEqual(Expected,model(Name)),
        ?assertEqual({error,invalid},start({connect,{A,Name},P}))
    end,[{<<"ApitorTX-1">>,<<"Robot X">>},{<<"apitorts">>,<<"Robot S">>},
         {<<"ApitorTQ">>,<<"Robot Q">>},{<<"APITORTR">>,<<"Robot R">>},
         {<<"ApitorTW">>,<<"Wheels">>},{<<"Unnamed">>,<<"Unknown">>},
         {<<"ApitorTV">>,<<"Unknown">>}]).
encode_test() ->
    P=[{led,off},{led,red},{led,yellow},{led,green},{led,blue},{wait,500},
       {motor,2,1,3,1000},{motor,1,2,1,500},stop],
    ?assertEqual({ok,"l0,l1,l3,l4,l6,w500,m213:1000,m121:500,s"},plan(done(P))),
    ?assert(address(<<"aa:03:00:b4:FE:01">>)),
    ?assertNot(address(<<"AA:BB:CC:DD:EE:FF\n">>)),
    ?assertNot(address(<<"01:02:03:04:05:ZZ">>)).
limits_test() ->
    T=done([{motor,2,1,1,500}]),
    ?assertMatch({error,simulate},plan(T#{phase:=paused})),
    ?assertMatch({error,simulate},plan(T#{plan:=[stop]})),
    ?assertMatch({error,saved},plan(T#{saved:=true})),
    ?assertMatch({error,used},plan(T#{transport=>interrupted})),
    ?assertEqual({error,motors},plan(done([{motor,2,1,1,750}]))),
    ?assertEqual({error,motors},plan(done(lists:duplicate(4,{motor,1,1,1,1000})))).
-endif.
