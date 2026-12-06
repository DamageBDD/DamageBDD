%% Apache-2.0. Read-only settlement monitor; NEVER allocates or broadcasts BTC.
%% One bounded worker at a time. Durable top-up state is recovered on node boot.
-module(damage_mm_topup_monitor).
-behaviour(gen_server).
-export([start_link/0,status/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).

start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
status()->case whereis(?MODULE) of
    undefined->#{running=>false};
    _->try gen_server:call(?MODULE,status,2000) catch _:_ -> #{running=>false} end
end.
init([])->self()!tick,{ok,#{task=>undefined,timer=>undefined,last_check_ms=>0,last_error=>none}}.
handle_call(status,_,S)->{reply,#{running=>true,busy=>maps:get(task,S)=/=undefined,
    last_check_ms=>maps:get(last_check_ms,S),last_error=>maps:get(last_error,S)},S};
handle_call(_,_,S)->{reply,{error,bad_call},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(tick,#{task:=undefined}=S)->
    Parent=self(),Id=make_ref(),
    {Pid,Mon}=spawn_monitor(fun()->
        Result=case damage_mm_topup:status() of
            {ok,#{id:=TopupId,state:=Phase}} when Phase=:=broadcast_pending;
                Phase=:=broadcast_unknown;Phase=:=awaiting_exchange_deposit ->
                damage_mm_topup:refresh(TopupId);
            Other->Other
        end,
        Parent!{topup_checked,Id,Result}
    end),
    Timeout=erlang:send_after(45000,self(),{deadline,Id}),
    {noreply,S#{task=>#{id=>Id,pid=>Pid,monitor=>Mon,deadline=>Timeout},timer=>undefined}};
handle_info(tick,S)->{noreply,S};
handle_info({topup_checked,Id,Result},#{task:=#{id:=Id}=Task}=S)->
    finish_task(Task),
    Error=case Result of {ok,_}->none;{error,Why}->Why;_->invalid_topup_monitor_reply end,
    {noreply,schedule(S#{task=>undefined,last_check_ms=>erlang:system_time(millisecond),last_error=>Error})};
handle_info({deadline,Id},#{task:=#{id:=Id}=Task}=S)->
    %% Killing a read-only refresh cannot authorize another send. Its original
    %% broadcast journal remains the source of truth even on timeout.
    finish_task(Task),exit(maps:get(pid,Task),kill),
    {noreply,schedule(S#{task=>undefined,last_error=>topup_monitor_timeout})};
handle_info({'DOWN',Mon,process,_,_},#{task:=#{monitor:=Mon}=Task}=S)->
    finish_task(Task),
    {noreply,schedule(S#{task=>undefined,last_error=>topup_monitor_worker_failed})};
handle_info(_,S)->{noreply,S}.
terminate(_,S)->
    case maps:get(task,S) of undefined->ok;Task->finish_task(Task),exit(maps:get(pid,Task),kill) end,
    case maps:get(timer,S) of T when is_reference(T)->erlang:cancel_timer(T);_->ok end,ok.
code_change(_,S,_)->{ok,S}.
finish_task(Task)->
    erlang:cancel_timer(maps:get(deadline,Task)),erlang:demonitor(maps:get(monitor,Task),[flush]),ok.
schedule(S)->S#{timer=>erlang:send_after(60000,self(),tick)}.
