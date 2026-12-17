%% The test owns the GTKGS reference so it can withhold individual replies
%% without suspending a real user's renderer or requiring a display.
-module(erm_panel_render_tests).
-include_lib("eunit/include/eunit.hrl").

blocked_render_test() ->
    Owner = self(),
    Cpu = {gtkgs_ref,Owner,1},
    Bar = #{width=>640,cpu=>Cpu,memory=>unused,net=>unused},
    Panel = proc_lib:spawn_link(fun() ->
        process_flag(trap_exit,true),
        gen_server:enter_loop(erm_panel,[],#{bars=>[Bar],popup=>none,history=>[],
                              sampler=>Owner,items=>[],count=>0})
    end),
    try
        Panel ! reading(1),
        {From,<<"CPU 1%">>} = config(Cpu),
        %% The panel must handle every input while the first GTK call is
        %% blocked. Thousands of ticks should result in one further write.
        lists:foreach(fun(N) -> Panel ! reading(N) end,lists:seq(2,2205)),
        Panel ! {gtkgs,0,click,close,[]},
        ?assertMatch(#{painting:=true,repaint:=true,samples:=60},
                     gen_server:call(Panel,status,1000)),
        #{hover:=blocked,history:=History,painter:=First} = sys:get_state(Panel),
        ?assertEqual(lists:seq(2205,2146,-1),[N || #{seq:=N} <- History]),
        ?assertEqual(First,element(1,From)),
        gen_server:reply(From,ok),
        {Latest,<<"CPU 5%">>} = config(Cpu),
        %% A stop must also retire a writer waiting forever on the backend.
        Ref = monitor(process,element(1,Latest)),
        ok = gen_server:stop(Panel,normal,1000),
        receive {'DOWN',Ref,process,_,shutdown} -> ok after 1000 -> error(writer_leaked) end
    after
        case is_process_alive(Panel) of true -> gen_server:stop(Panel); false -> ok end
    end.

reading(N) ->
    {samples,self(),[#{seq=>N,cpu=>N rem 100,memory=>0,rx=>0,tx=>0,battery=>undefined}]}.

config(Ref) ->
    receive
        {'$gen_call',From,{config,_,Ref,Options}} -> {From,proplists:get_value(label,Options)}
    after 1000 -> error(no_update)
    end.
