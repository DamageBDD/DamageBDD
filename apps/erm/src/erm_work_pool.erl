%% Local admission only. No candidate input and no changes to a running
%% process's BEAM flags. A slot's scheduler allocation is immutable.
-module(erm_work_pool).
-include_lib("kernel/include/file.hrl").
-export([settings/1, configure/3, configure/4, configure/5, configure/6, verification_mode/1, verification_strategy/1, with_verification_mode/2, resources/0, plan/5, admit/6, status/2,
         scheduler_flags/0, with_schedulers/2, scheduler_count/0]).
-import(erm_work_os,[require/2]).
-define(GIB, (1 bsl 30)).

defaults() ->
    Env = application:get_env(erm,work_verification,#{}),
    Pool = maps:get(pool,Env,#{}),
    Default=#{max_workers=>1,schedulers=>4,host_max_workers=>4,
              reserve_gib=>12,worker_gib=>8,thermal_c=>80,verification_mode=><<"fail_fast">>,
              verification_strategy=><<"candidate_first">>,lock_timeout_ms=>30000},
    require(is_map(Pool),"Invalid verifier pool settings"),
    validate(maps:merge(Default,maps:with(maps:keys(Default),Pool))).

validate(P) ->
    lists:foreach(fun({K,Min,Max}) ->
        V = maps:get(K,P), require(is_integer(V) andalso V>=Min andalso V=<Max,
                                  ["Invalid verifier pool setting ",atom_to_binary(K)])
    end,[{max_workers,1,16},{host_max_workers,1,32},{schedulers,1,32},
         {reserve_gib,1,256},{worker_gib,1,256},{thermal_c,50,95},{lock_timeout_ms,100,300000}]),
    require(lists:member(maps:get(verification_mode,P),[<<"fail_fast">>,<<"collect_all">>]),
            "Invalid verification mode (fail_fast or collect_all)"),
    require(lists:member(maps:get(verification_strategy,P),[<<"candidate_first">>,<<"merge_first">>]),
            "Invalid verification strategy (candidate_first or merge_first)"),
    P.

settings(Home) ->
    D = defaults(), Path = erm_work_worker:path(Home,<<"pool.json">>),
    case file:read_link_info(Path) of
        {error,enoent} -> D;
        {ok,#file_info{type=regular,mode=M,uid=U,size=N,links=1}}
          when M band 8#077 =:= 0, N =< 1024 ->
            require(U =:= erm_work_os:uid(),"Wrong verifier pool settings owner"),
            try
                {ok,B} = file:read_file(Path),
                #{<<"max_workers">>:=W,<<"schedulers">>:=S}=Stored=json:decode(B),
                Mode=maps:get(<<"verification_mode">>,Stored,maps:get(verification_mode,D)),
                Strategy=maps:get(<<"verification_strategy">>,Stored,maps:get(verification_strategy,D)),
                Timeout=maps:get(<<"lock_timeout_ms">>,Stored,maps:get(lock_timeout_ms,D)),
                validate(D#{max_workers:=W,schedulers:=S,verification_mode:=Mode,verification_strategy:=Strategy,lock_timeout_ms:=Timeout})
            catch _:_ -> throw({work_error,<<"Invalid verifier pool settings">>}) end;
        _ -> throw({work_error,<<"Unsafe verifier pool settings file">>})
    end.

configure(Repo,Workers,Schedulers) ->
    configure(Repo,Workers,Schedulers,undefined).

configure(Repo,Workers,Schedulers,Requested) ->
    configure(Repo,Workers,Schedulers,Requested,undefined).

configure(Repo,Workers,Schedulers,Requested,RequestedStrategy) ->
    configure(Repo,Workers,Schedulers,Requested,RequestedStrategy,undefined).

configure(Repo,Workers,Schedulers,Requested,RequestedStrategy,RequestedTimeout) ->
    require(erm_work_sup:allowed(),"Use the unprivileged desktop account"),
    Home = erm_work_worker:home(Repo),
    erm_work_os:lock(erm_work_worker:path(Home,<<"pool.lock">>),fun() ->
        Current=settings(Home),
        Mode=case Requested of undefined -> maps:get(verification_mode,Current); _ -> Requested end,
        Strategy=case RequestedStrategy of undefined -> maps:get(verification_strategy,Current); _ -> RequestedStrategy end,
        Timeout=case RequestedTimeout of undefined -> maps:get(lock_timeout_ms,Current); _ -> RequestedTimeout end,
        P=validate(Current#{max_workers:=Workers,schedulers:=Schedulers,verification_mode:=Mode,verification_strategy:=Strategy,lock_timeout_ms:=Timeout}),
        erm_work_os:checkpoint(),
        ok=erm_work_os:atomic_write(erm_work_worker:path(Home,<<"pool.json">>),
            json:encode(#{max_workers=>Workers,schedulers=>Schedulers,verification_mode=>Mode,verification_strategy=>Strategy,lock_timeout_ms=>Timeout})),
        public(P)
    end).

%% Manual CLI verification may run from an unsaved checkout. Read the same
%% private common-directory policy as the desktop without altering trust.
verification_mode(Repo) ->
    case get({?MODULE,verification_mode}) of
        undefined ->
            Home=filename:join(erm_work_git:common(Repo),<<"erm-work">>),
            maps:get(verification_mode,settings(Home));
        Mode -> Mode
    end.

verification_strategy(Repo) ->
    Home=filename:join(erm_work_git:common(Repo),<<"erm-work">>),
    maps:get(verification_strategy,settings(Home)).

%% Candidate and merged-preview verification are one attempt. Never apply
%% another mode to its second check, even if the user changes the setting.
with_verification_mode(Mode,Fun) when Mode=:=<<"fail_fast">>; Mode=:=<<"collect_all">> ->
    Previous=put({?MODULE,verification_mode},Mode),
    try Fun() after
        case Previous of undefined -> erase({?MODULE,verification_mode}); _ -> put({?MODULE,verification_mode},Previous) end
    end.

public(P) -> maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(P)]).

%% Linux's MemAvailable includes reclaimable page cache. Scale the baseline
%% reserve on small machines. Cgroup v2 limits, where readable, also apply.
resources() ->
    {ok,Mem} = file:read_file("/proc/meminfo"),
    Total = mem(Mem,"MemTotal"), Available = mem(Mem,"MemAvailable"),
    Cpu0 = case erlang:system_info(logical_processors_available) of
        N when is_integer(N),N>0 -> N; _ -> erlang:system_info(schedulers_online)
    end,
    {Cpu,MT,MA} = cgroup(Cpu0,Total,Available),
    #{cpus=>Cpu, total_bytes=>MT, available_bytes=>MA, temperature_c=>temperature(),
      load1=>load()}.

mem(B,Key) ->
    {match,[N]} = re:run(B,Key ++ ":\\s+(\\d+) kB",[{capture,[1],binary}]),
    binary_to_integer(N)*1024.

cgroup(C,T,A) ->
    try
        {ok,B} = file:read_file("/proc/self/cgroup"),
        {match,[Rel]} = re:run(B,<<"^0::(/[^\\n]*)">>,[multiline,{capture,[1],binary}]),
        true = binary:match(Rel,<<"..">>) =:= nomatch,
        Root = case Rel of <<"/">> -> <<"/sys/fs/cgroup">>; _ -> <<"/sys/fs/cgroup",Rel/binary>> end,
        Parents = parents(Root,[]),
        lists:foldl(fun(P,{Cpu,Total,Avail}) ->
            {C1,T1,A1}=cgroup_at(P,Cpu,Total,Avail), {C1,T1,A1}
        end,{C,T,A},Parents)
    catch _:_ -> {C,T,A} end.

parents(<<"/sys/fs/cgroup">>=P,Acc) -> [P|Acc];
parents(<<"/sys/fs/cgroup/",_/binary>>=P,Acc) -> parents(filename:dirname(P),[P|Acc]);
parents(_,_) -> error(invalid_cgroup).
cgroup_at(P,C,T,A) ->
    Cpu = case read_words(filename:join(P,<<"cpu.max">>)) of
        [<<"max">>,_] -> C;
        [Q,Period] -> try min(C,max(1,binary_to_integer(Q) div binary_to_integer(Period))) catch _:_ -> C end;
        _ -> C
    end,
    case {read_words(filename:join(P,<<"memory.max">>)),read_words(filename:join(P,<<"memory.current">>))} of
        {[<<"max">>],_} -> {Cpu,T,A};
        {[Limit],[Used]} ->
            try L=binary_to_integer(Limit), U=binary_to_integer(Used),
                {Cpu,min(T,L),min(A,max(0,L-U))}
            catch _:_ -> {Cpu,T,A} end;
        _ -> {Cpu,T,A}
    end.

read_words(Path) ->
    case file:read_file(Path) of
        {ok,B} -> string:lexemes(B," \t\n\r");
        _ -> []
    end.

load() ->
    case read_words("/proc/loadavg") of
        [L|_] -> try binary_to_float(L) catch _:_ -> null end;
        _ -> null
    end.

%% k10temp/zenpower/coretemp expose actual CPU sensors; ignore GPU and disks.
temperature() ->
    Values = lists:append([case read_words(filename:join(D,"name")) of
        [Name] when Name=:=<<"k10temp">>; Name=:=<<"zenpower">>; Name=:=<<"coretemp">> ->
            [N/1000 || F <- filelib:wildcard(filename:join(D,"temp*_input")),
                       [V] <- [read_words(F)], N <- [try binary_to_integer(V) catch _:_ -> 0 end],
                       N>0,N<150000];
        _ -> []
    end || D <- filelib:wildcard("/sys/class/hwmon/hwmon*")]),
    case Values of [] -> null; _ -> lists:max(Values) end.

%% Reserve both existing slots (which may still be staging) and newly
%% admitted slots. This is deliberately conservative, not a hard RAM cap.
plan(P,R,Local,HostSchedulers,HostWorkers) ->
    Cpu=maps:get(cpus,R), Total=maps:get(total_bytes,R), Avail=maps:get(available_bytes,R),
    Temp=maps:get(temperature_c,R), Load=maps:get(load1,R),
    Reserve=min(maps:get(reserve_gib,P)*?GIB,Total div 4),
    Per=min(maps:get(worker_gib,P)*?GIB,max(1,Total div 2)),
    Budget=max(1,Cpu-min(2,Cpu div 4)),
    S=min(maps:get(schedulers,P),Budget),
    Slots=min(maps:get(max_workers,P)-Local,maps:get(host_max_workers,P)-HostWorkers),
    CPU=(max(0,Budget-HostSchedulers)) div S,
    RAM=max(0,((Avail-Reserve) div Per)-HostWorkers),
    {N,Reason}=case true of
        _ when is_number(Temp),Temp>=map_get(thermal_c,P) -> {0,<<"temperature">>};
        _ when is_number(Load),Load>=Cpu*0.95 -> {0,<<"cpu_load">>};
        _ when Slots=<0 -> {0,<<"concurrency_limit">>};
        _ when CPU=:=0 -> {0,<<"cpu_budget">>};
        _ when RAM=:=0 -> {0,<<"memory">>};
        true -> {min(Slots,min(CPU,RAM)),<<"ready">>}
    end,
    #{slots=>N,schedulers=>S,reason=>Reason}.

%% Manual ticks and the temporary repositories of isolated test supervisors
%% exercise the real planner without depending on the build host's load.
-ifdef(TEST).
admission_resources(Repo,Owner) ->
    Options = application:get_env(erm,work_verification,#{}),
    case Owner =:= fixture orelse lists:member(Repo,maps:get(fixture_repos,Options,[])) of
        true -> #{cpus=>8,total_bytes=>32*?GIB,available_bytes=>24*?GIB,
                  temperature_c=>40,load1=>0.0};
        false -> resources()
    end.
-else.
admission_resources(_,_) -> resources().
-endif.

%% Serialized by erm_work_control across repositories in the desktop VM.
admit(Sup,Repo,Profile,Owner,Queue,All) ->
    Home=erm_work_worker:home(Repo), P=settings(Home), R=admission_resources(Repo,Owner),
    Active=erm_work_service:active_jobs(Sup),
    Hosts=lists:usort([Sup|All]),
    Jobs=lists:append([erm_work_service:active_jobs(S) || S<-Hosts]),
    Schedulers=lists:sum([S || {_,_,S}<-Jobs]),
    Plan=plan(P,R,length(Active),Schedulers,length(Jobs)),
    Candidates=[Id || #{<<"id">>:=Id}<-Queue,not lists:keymember(Id,1,Active)],
    lists:foreach(fun(Id) ->
        _=erm_work_service:start_job(Sup,Repo,Profile,Owner,Id,maps:get(schedulers,Plan))
    end,lists:sublist(Candidates,maps:get(slots,Plan))),
    New=erm_work_service:active_jobs(Sup),
    {New,report(P,R,Plan,New)}.

report(P,R,Plan,Active) ->
    (public(P))#{<<"active">>=>length(Active),<<"active_ids">>=>[Id || {Id,_,_}<-Active],
                 <<"allocated_schedulers">>=>lists:sum([S || {_,_,S}<-Active]),
                 <<"resources">>=>public(R),<<"admission">>=>maps:get(reason,Plan),
                 <<"effective_schedulers">>=>maps:get(schedulers,Plan)}.

status(Home,Published) ->
    P=public(settings(Home)),
    Current=maps:get(<<"pool">>,Published,#{}),
    case file:read_link_info(erm_work_worker:path(Home,<<"pool.json">>)) of
        {error,enoent} -> maps:merge(maps:merge(P,Current),maps:with([<<"verification_mode">>,<<"verification_strategy">>,<<"lock_timeout_ms">>],P));
        _ -> maps:merge(maps:merge(P,Current),maps:with([<<"max_workers">>,<<"schedulers">>,<<"verification_mode">>,<<"verification_strategy">>,<<"lock_timeout_ms">>],P))
    end.

with_schedulers(N,Fun) when is_integer(N),N>=1,N=<32 ->
    Previous=put({?MODULE,schedulers},N),
    try Fun() after
        case Previous of undefined -> erase({?MODULE,schedulers}); _ -> put({?MODULE,schedulers},Previous) end
    end.
scheduler_count() -> case get({?MODULE,schedulers}) of undefined -> 4; V -> V end.
scheduler_flags() ->
    N=scheduler_count(),
    "+S "++integer_to_list(N)++":"++integer_to_list(N).
