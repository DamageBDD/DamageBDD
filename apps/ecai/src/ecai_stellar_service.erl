%% One bounded, monitored experiment at a time; no durable or account state.
-module(ecai_stellar_service).
-behaviour(gen_server).
-export([start_link/0,child_specs/0,run/2,verify/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
-define(TIMEOUT,25000).
start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
child_specs()->case application:get_env(ecai,stellar_demo_enabled,true) of
    true->[#{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>permanent,shutdown=>5000,type=>worker,modules=>[?MODULE]}];_->[] end.
run(Peer,M)->call({run,Peer,M}).
verify(Peer,M)->call({verify,Peer,M}).
call(M)->try gen_server:call(?MODULE,M,?TIMEOUT+5000) catch exit:_->{error,stellar_service_unavailable} end.
init([])->{ok,#{active=>none,epoch=>epoch(),total=>0,peers=>#{}}}.
handle_call({Action,Peer,M},From,#{active:=none}=S0) when Action=:=run;Action=:=verify ->
    case admit(Peer,S0) of {error,S}->{reply,{error,rate_limited},S};{ok,S}->
        Parent=self(), Token=make_ref(),
        {Pid,Monitor}=spawn_opt(fun()->
            Result=try case Action of run->ecai_stellar_lab:run(M);verify->ecai_stellar_lab:verify(M) end
                   catch _:_->{error,stellar_evaluation_failed} end,
            Parent!{stellar_result,Token,Result}
        end,[monitor,{max_heap_size,#{size=>16000000,kill=>true,error_logger=>false}}]),
        Timer=erlang:send_after(?TIMEOUT,self(),{stellar_timeout,Token}),
        {noreply,S#{active=>{Token,Pid,Monitor,Timer,From}}}
    end;
handle_call({Action,_,_},_,S) when Action=:=run;Action=:=verify->{reply,{error,stellar_busy},S};
handle_call(_,_,S)->{reply,{error,bad_request},S}.
handle_cast(_,S)->{noreply,S}.
handle_info({stellar_result,Token,R},#{active:={Token,_,Mon,Timer,From}}=S)->
    erlang:cancel_timer(Timer),erlang:demonitor(Mon,[flush]),gen_server:reply(From,R),{noreply,S#{active=>none}};
handle_info({stellar_timeout,Token},#{active:={Token,Pid,Mon,_Timer,From}}=S)->
    %% Keep the slot until DOWN confirms the worker is dead (including NIF cleanup).
    exit(Pid,kill),gen_server:reply(From,{error,stellar_timeout}),{noreply,S#{active=>{timed_out,Pid,Mon}}};
handle_info({'DOWN',Mon,process,Pid,_},#{active:={timed_out,Pid,Mon}}=S)->{noreply,S#{active=>none}};
handle_info({'DOWN',Mon,process,Pid,_},#{active:={_,Pid,Mon,Timer,From}}=S)->
    erlang:cancel_timer(Timer),gen_server:reply(From,{error,stellar_evaluation_failed}),{noreply,S#{active=>none}};
handle_info(_,S)->{noreply,S}.
terminate(_,#{active:={_,Pid,_,_,_}})->exit(Pid,kill),ok;
terminate(_,#{active:={timed_out,Pid,_}})->exit(Pid,kill),ok;
terminate(_,_)->ok.
code_change(_,S,_)->{ok,S}.
epoch()->erlang:monotonic_time(second) div 60.
admit(Peer,S0)->
    Now=epoch(),S=case maps:get(epoch,S0)=:=Now of true->S0;false->S0#{epoch=>Now,total=>0,peers=>#{}} end,
    Ps=maps:get(peers,S),N=maps:get(Peer,Ps,0),Total=maps:get(total,S),
    case N<12 andalso Total<30 of
        true->{ok,S#{total=>Total+1,peers=>Ps#{Peer=>N+1}}};false->{error,S} end.
