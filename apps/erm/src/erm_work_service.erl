%% Each repository has a lease holder and its own supervision tree inside
%% the ERM node. Poller restarts must never cancel a running verification.
-module(erm_work_service).
-behaviour(supervisor).
-export([start_link/3,init/1,lease/3,hold/4,start_job/4,active/1,job/3,run_job/3]).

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
                        {ok,_} -> receive {drained,Owner} -> ok end;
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
    case lists:keyfind(verification,1,supervisor:which_children(Sup)) of
        {verification,Pid,worker,_} when is_pid(Pid) -> Pid;
        _ -> undefined
    end.

start_job(Sup,Repo,Profile,Owner) ->
    Spec = #{id=>verification,start=>{?MODULE,job,[Repo,Profile,Owner]},
             restart=>temporary,shutdown=>3000,type=>worker,modules=>[?MODULE]},
    case supervisor:start_child(Sup,Spec) of
        {ok,Pid} -> Pid;
        {error,{already_started,Pid}} -> Pid;
        {error,already_present} -> active(Sup)
    end.

job(Repo,Profile,Owner) -> proc_lib:start_link(?MODULE,run_job,[Repo,Profile,Owner]).

run_job(Repo,Profile,Owner) ->
    process_flag(sensitive,true),
    proc_lib:init_ack({ok,self()}),
    %% Only after the exclusive verifier lock is available may the next
    %% poll recover a job interrupted by a crash.
    try erm_work_auto:one(Repo,Profile,Owner)
    catch throw:{work_error,_} -> ok end.
