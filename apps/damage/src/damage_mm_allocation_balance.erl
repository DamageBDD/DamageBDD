%% Apache-2.0. Node-admin dashboard read model. No trading/wallet mutations.
%% A single supervised, deadline-limited reader caches only normalized funds.
%% Browser requests never run RPC inline, expose UTXOs, or authorize allocation.
-module(damage_mm_allocation_balance).
-behaviour(gen_server).
-export([start_link/0,snapshot/0,snapshot/1,limits/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
-ifdef(TEST).
-export([summarize/2,public/2]).
-endif.
-define(POLL_MS,30000).
-define(FRESH_MS,60000).
-define(TIMEOUT_MS,12000).
-define(MAX_SATS,2100000000000000).

start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
snapshot()->snapshot(#{}).
snapshot(Options)->
    P=limits(Options),
    try gen_server:call(?MODULE,{snapshot,P},2000)
    catch exit:_ -> #{state=>unavailable,reason=>balance_monitor_unavailable,
                     wallet=>cln_onchain,allocation_eligible=>false} end.
limits(P) when is_map(P)->
    need(maps:keys(maps:without([reserve_sats,max_fee_sats,minconf],P))=:=[],invalid_balance_option),
    V=maps:merge(#{reserve_sats=>100000,max_fee_sats=>1000,minconf=>1},P),
    lists:foreach(fun({K,Lo,Hi})->N=maps:get(K,V),
        need(is_integer(N) andalso N>=Lo andalso N=<Hi,invalid_balance_limit)
    end,[{reserve_sats,0,?MAX_SATS},{max_fee_sats,1,10000000},{minconf,1,10000}]),V;
limits(_)->error(invalid_balance_options).
init([])->
    self()!tick,
    {ok,#{task=>undefined,timer=>undefined,wallet=>undefined,
          observed_ms=>undefined,observed_mono=>undefined,last_error=>none}}.
handle_call({snapshot,P},_,S)->{reply,public(S,P),S};
handle_call(_,_,S)->{reply,{error,bad_call},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(tick,#{task:=undefined}=S)->
    Parent=self(),Id=make_ref(),Wall=erlang:system_time(millisecond),
    Mono=erlang:monotonic_time(millisecond),
    {Pid,Mon}=spawn_monitor(fun()->
        R=try
            W=damage_mm_topup_wallet:balance_info(),
            _=summarize(W,limits(#{})),
            {ok,W}
        catch _:_ -> {error,node_balance_read_failed} end,
        Parent!{balance_read,Id,R}
    end),
    Deadline=erlang:send_after(?TIMEOUT_MS,self(),{deadline,Id}),
    {noreply,S#{task=>#{id=>Id,pid=>Pid,monitor=>Mon,deadline=>Deadline,
                       wall=>Wall,mono=>Mono},timer=>undefined}};
handle_info(tick,S)->{noreply,S};
handle_info({balance_read,Id,Result},#{task:=#{id:=Id}=Task}=S)->
    finish(Task),
    N=case Result of
        {ok,W}->S#{wallet=>W,observed_ms=>maps:get(wall,Task),
                    observed_mono=>maps:get(mono,Task),last_error=>none};
        {error,E}->S#{last_error=>E}
    end,
    {noreply,schedule(N#{task=>undefined})};
handle_info({deadline,Id},#{task:=#{id:=Id}=Task}=S)->
    finish(Task),exit(maps:get(pid,Task),kill),
    {noreply,schedule(S#{task=>undefined,last_error=>node_balance_timeout})};
handle_info({'DOWN',Mon,process,_,_},#{task:=#{monitor:=Mon}=Task}=S)->
    finish(Task),
    {noreply,schedule(S#{task=>undefined,last_error=>node_balance_reader_failed})};
handle_info(_,S)->{noreply,S}.
terminate(_,S)->
    case maps:get(task,S) of undefined->ok;Task->finish(Task),exit(maps:get(pid,Task),kill) end,
    case maps:get(timer,S) of T when is_reference(T)->erlang:cancel_timer(T);_->ok end,ok.
code_change(_,S,_)->{ok,S}.
finish(T)->erlang:cancel_timer(maps:get(deadline,T)),
           erlang:demonitor(maps:get(monitor,T),[flush]),ok.
schedule(S)->S#{timer=>erlang:send_after(?POLL_MS,self(),tick)}.

public(#{wallet:=undefined}=S,_)->
    #{state=>case maps:get(last_error,S) of none->loading;_->unavailable end,
      wallet=>cln_onchain,reason=>maps:get(last_error,S),allocation_eligible=>false};
public(S,P)->
    Age=max(0,erlang:monotonic_time(millisecond)-maps:get(observed_mono,S)),
    Fresh=Age=< ?FRESH_MS andalso maps:get(last_error,S)=:=none,
    (summarize(maps:get(wallet,S),P))#{state=>case Fresh of true->ready;false->stale end,
        observed_ms=>maps:get(observed_ms,S),age_ms=>Age,max_age_ms=>?FRESH_MS,
        reason=>maps:get(last_error,S),refreshing=>maps:get(task,S)=/=undefined,
        allocation_eligible=>Fresh}.

summarize(#{network:=<<"bitcoin">>,outputs:=Outputs}=W,P0)
        when is_list(Outputs),length(Outputs)=<10000 ->
    P=limits(P0), Min=maps:get(minconf,P),
    lists:foreach(fun validate_output/1,Outputs),
    %% Exclude spent outputs even if a future wallet wrapper requests them.
    U=[O||O<-Outputs,maps:get(status,O,undefined)=/= <<"spent">>],
    Free=[O||O<-U,confirmed(O,Min),maps:get(reserved,O)=:=false],
    Reserved=[O||O<-U,confirmed(O,Min),maps:get(reserved,O)=:=true],
    Pending=[O||O<-U,not confirmed(O,Min)],
    Total=sum(U),need(Total=< ?MAX_SATS,invalid_wallet_amount),
    C=damage_mm_allocation:capacity(U,maps:get(reserve_sats,P),Min),
    Capacity=maps:get(input_capacity_sats,C),Fee=maps:get(max_fee_sats,P),
    Base=max(0,Capacity-Fee),
    Why=case {sum(Free),Capacity,Base} of
        {0,_,_}->no_confirmed_unreserved_outputs;
        {_,0,_}->reserve_or_output_layout;
        {_,_,0}->fee_allowance_exceeds_capacity;
        _->none
    end,
    #{wallet=>cln_onchain,network=><<"bitcoin">>,height=>maps:get(height,W,undefined),
      onchain=>#{total_sats=>text(Total),confirmed_unreserved_sats=>text(sum(Free)),
        confirmed_reserved_sats=>text(sum(Reserved)),pending_sats=>text(sum(Pending)),
        reserved_sats=>text(sum([O||O<-U,maps:get(reserved,O)=:=true])),
        output_count=>length(U),confirmed_unreserved_output_count=>length(Free),
        pending_includes_immature_and_below_minconf=>true},
      lightning=>maps:get(lightning,W,#{state=>unavailable,allocation_eligible=>false}),
      capacity=>#{input_capacity_sats=>text(Capacity),percentage_base_sats=>text(Base),
        confirmed_native_segwit_sats=>text(maps:get(confirmed_native_segwit_sats,C)),
        retained_confirmed_sats=>text(sum(Free)-Capacity),
        reserve_sats=>text(maps:get(reserve_sats,P)),max_fee_sats=>text(Fee),
        reason=>Why,excluded_channel_funds=>true,
        basis=>spendable_inputs_after_untouched_reserve_and_max_fee,
        note=>read_only_estimate_revalidated_before_preparation},limits=>P};
summarize(_,_) -> error(invalid_node_wallet_snapshot).
confirmed(O,N)->maps:get(confirmations,O)>=N.
validate_output(O) when is_map(O)->
    S=maps:get(sats,O),C=maps:get(confirmations,O),
    need(is_integer(S) andalso S>=0 andalso S=< ?MAX_SATS,invalid_wallet_amount),
    need(is_integer(C) andalso C>=0,invalid_wallet_confirmations),
    need(is_boolean(maps:get(reserved,O)),invalid_wallet_reservation),
    need(is_boolean(maps:get(native_segwit,O)),invalid_wallet_script),
    need(is_binary(maps:get(outpoint,O)),invalid_wallet_outpoint);
validate_output(_)->error(invalid_wallet_output).
sum(Os)->lists:sum([maps:get(sats,O)||O<-Os]).
text(N)->integer_to_binary(N).
need(true,_)->ok;
need(false,R)->error(R).
