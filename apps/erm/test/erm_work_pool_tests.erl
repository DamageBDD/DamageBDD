-module(erm_work_pool_tests).
-include_lib("eunit/include/eunit.hrl").
-define(GIB, (1 bsl 30)).

policy() -> #{max_workers=>4,host_max_workers=>4,schedulers=>8,
              reserve_gib=>12,worker_gib=>8,thermal_c=>80}.
resources() -> #{cpus=>64,total_bytes=>64*?GIB,available_bytes=>34*?GIB,
                 temperature_c=>70,load1=>11.0}.
plan(P,R,L,S,H) -> erm_work_pool:plan(P,R,L,S,H).

admission_test() ->
    P=policy(),R=resources(),
    ?assertMatch(#{slots:=2,schedulers:=8,reason:=<<"ready">>},plan(P,R,0,0,0)),
    ?assertMatch(#{slots:=1},plan(P,R,1,8,1)),
    ?assertMatch(#{slots:=0,reason:=<<"temperature">>},plan(P,R#{temperature_c:=86},0,0,0)),
    ?assertMatch(#{slots:=0,reason:=<<"cpu_load">>},plan(P,R#{load1:=63.0},0,0,0)),
    ?assertMatch(#{slots:=0,reason:=<<"memory">>},plan(P,R#{available_bytes:=15*?GIB},0,0,0)),
    ?assertMatch(#{slots:=0,reason:=<<"concurrency_limit">>},plan(P,R,0,32,4)),
    ?assertMatch(#{slots:=0,reason:=<<"cpu_budget">>},plan(P,R,0,60,2)),
    %% Reducing target does not signal or cancel active jobs.
    ?assertMatch(#{slots:=0,reason:=<<"concurrency_limit">>},plan(P#{max_workers:=1},R,2,16,2)),
    ?assertMatch(#{schedulers:=3},plan(P,R#{cpus:=3,load1:=0.0},0,0,0)).

scheduler_scope_test() ->
    ?assertEqual("+S 4:4",erm_work_pool:scheduler_flags()),
    Parent=self(),
    P=spawn(fun()->erm_work_pool:with_schedulers(8,fun()->
        Parent!{self(),erm_work_pool:scheduler_flags()}
    end) end),
    receive {P,Flags}->?assertEqual("+S 8:8",Flags) after 1000->error(timeout) end,
    ?assertEqual("+S 4:4",erm_work_pool:scheduler_flags()),
    ?assertThrow(test,erm_work_pool:with_schedulers(6,fun()->throw(test) end)),
    ?assertEqual("+S 4:4",erm_work_pool:scheduler_flags()).
