%% Each repository has a lease holder and its own supervision tree inside
%% the ERM node. Poller restarts must never cancel a running verification.
-module(erm_work_service).
-behaviour(supervisor).
-export([start_link/3,init/1,lease/3,hold/4,start_job/6,active/1,active_jobs/1,job/5,run_job/5]).

start_link(Repo,Home,Default) ->
    supervisor:start_link(?MODULE,{Repo,Home,Default}).

%% Publish the whole tree to OTP tools. Losing the lease must tear down
%% this repository only. The discovery loop can then elect a new holder.
init({Repo,Home,Default}) ->
    Lease = #{id=>lease,start=>{?MODULE,lease,[Repo,Home,Default]},
              restart=>temporary,significant=>true,shutdown=>3000,type=>worker},
    {ok,{#{strategy=>one_for_one,auto_shutdown=>any_significant,
           intensity=>5,period=>30},[Lease]}}.

lease(Repo,Home,Default) ->
    proc_lib:start_link(?MODULE,hold,[self(),Repo,Home,Default]).

hold(Sup,Repo,Home,Default) ->
    process_flag(sensitive,true),
    proc_lib:init_ack(Sup,{ok,self()}),
    try
        erm_work_os:lock(erm_work_worker:path(Home,<<"lock">>),fun() ->
            Home = erm_work_worker:home(Repo),
            {ok,Owner} = erm_work_worker:owner(Home),
            case erm_work_control:configured(Home,Default) of
                off -> ok;
                Profile ->
                    Config = #{supervisor=>Sup,parent=>self(),repo=>Repo,profile=>Profile,
                               home=>Home,owner=>Owner},
                    Poller = #{id=>poller,start=>{erm_work_poller,start_link,[Config]},
                               restart=>permanent,shutdown=>3000,type=>worker,
                               modules=>[erm_work_poller]},
                    case supervisor:start_child(Sup,Poller) of
                        {ok,_} ->
                            case Profile of
                                <<"eunit">> ->
                                    Pilot=#{id=>pilot,start=>{erm_work_pilot_worker,start_link,[Config]},
                                            restart=>permanent,shutdown=>3000,type=>worker},
                                    {ok,_}=supervisor:start_child(Sup,Pilot);
                                _ -> ok
                            end,
                            receive {drained,Owner} -> ok end;
                        {error,_} -> ok
                    end
            end
        end)
    catch
        %% Discovery will retry. A competing node or a revoked checkout
        %% cannot take the desktop down.
        throw:{work_error,_} -> ok
    end.

active(Sup) ->
    case active_jobs(Sup) of [{_,Pid,_}|_] -> Pid; [] -> undefined end.

active_jobs(Sup) ->
    try [{Id,Pid,S} || {{verification,Id,S},Pid,worker,_} <- supervisor:which_children(Sup),
                        is_pid(Pid),is_process_alive(Pid)]
    catch exit:_ -> [] end.

start_job(Sup,Repo,Profile,Owner,Id,Schedulers) ->
    %% One supervisor child for each item. The admission manager serializes
    %% decisions across all repository supervisors in this desktop node.
    Spec = #{id=>{verification,Id,Schedulers},
             start=>{?MODULE,job,[Repo,Profile,Owner,Id,Schedulers]},
             restart=>temporary,shutdown=>3000,type=>worker,modules=>[?MODULE]},
    case supervisor:start_child(Sup,Spec) of
        {ok,Pid} -> Pid;
        {error,{already_started,Pid}} -> Pid;
        {error,already_present} -> undefined;
        {error,_} -> undefined
    end.

job(Repo,Profile,Owner,Id,Schedulers) ->
    proc_lib:start_link(?MODULE,run_job,[Repo,Profile,Owner,Id,Schedulers]).

run_job(Repo,Profile,Owner,Id,Schedulers) ->
    process_flag(sensitive,true),
    proc_lib:init_ack({ok,self()}),
    try erm_work_pool:with_schedulers(Schedulers,fun() ->
        erm_work_auto:one_id(Repo,Profile,Owner,Id)
    end) catch throw:{work_error,_} -> ok end.
