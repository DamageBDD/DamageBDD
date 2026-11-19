%% Apache-2.0. Supervised single-symbol live market maker.
%% Remote I/O is linked/monitored and bounded; OTP calls remain responsive.
-module(damage_mm).
-behaviour(gen_server).
-export([start/0,start_link/1,where/1,stop/1,enable/2,pause/1,status/1,preview/2,
         rebalance/1,setup_ladders/1,set_config/2,quiesce/1]).
-export([get_mid_price/2,fetch_public_book/1,fetch_active_orders/1,print_orderbook/1,
         place_order/4,start_ws_ticker/0,get_all_tickers/0,round_up/2]).
-ifdef(TEST).
-export([preview_with/3]).
-endif.
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).

start() -> damage_mm_sup:ensure_started().
start_link(Args) ->
    S=damage_mm_math:symbol(proplists:get_value(symbol,Args,"DAMAGEUSDT")),
    gen_server:start_link({via,gproc,{n,l,{?MODULE,binary_to_list(S)}}},?MODULE,{S,Args},[]).
where(S0) ->
    S=damage_mm_math:symbol(S0),
    try gproc:whereis_name({n,l,{?MODULE,binary_to_list(S)}}) catch _:_ -> undefined end.
status(S) -> case where(S) of undefined->#{state=>not_running}; P->gen_server:call(P,status,3000) end.
stop(S) -> pause(S).
pause(S) -> damage_mm_control:configure(damage_mm_math:symbol(S),#{enabled=>false}).
quiesce(P) when is_pid(P) -> gen_server:call(P,quiesce,5000).
set_config(P,C) -> gen_server:call(P,{configure,C},5000).
rebalance(S) -> case where(S) of undefined->{error,not_running}; P->gen_server:cast(P,rebalance) end.
setup_ladders(S) -> rebalance(S). %% No timers in the caller's shell!

enable(S0,Patch) when is_map(Patch) ->
    S=damage_mm_math:symbol(S0),
    try
        C=damage_mm_config:load(S),
        #{uid:=Uid}=damage_mm_coinstore:snapshot(damage_mm_coinstore:credentials()),
        case maps:get(expected_uid,C) of
            undefined->ok; Uid->ok; _->error(exchange_account_identity_changed)
        end,
        %% Reject an attempted account override, even though the read is authenticated.
        case maps:get(expected_uid,Patch,Uid) of Uid->ok; _->error(exchange_account_identity_changed) end,
        damage_mm_control:configure(S,Patch#{enabled=>true,expected_uid=>Uid})
    catch _:R -> {error,damage_mm_cycle:safe_reason(R)} end.
preview(S0,Patch) when is_map(Patch) ->
    preview_with(S0,Patch,damage_mm_coinstore).
%% The injection seam is exported only in TEST builds. Production always uses
%% the same credential-scoped Coinstore adapter as the live worker.
preview_with(S0,Patch,A) ->
    S=damage_mm_math:symbol(S0),
    try
        C=damage_mm_coinstore:checked(config,fun() ->
            case damage_mm_config:validate(maps:merge(damage_mm_config:load(S),Patch#{enabled=>false})) of
                {ok,Validated} -> Validated;
                {error,Why} -> error(Why)
            end
        end),
        Creds=damage_mm_coinstore:checked(credentials,fun A:credentials/0),
        Snap=damage_mm_coinstore:checked(balances,fun()->A:snapshot(Creds) end),
        Orders=damage_mm_coinstore:checked(active_orders,fun()->A:active(Creds,S) end),
        M=damage_mm_coinstore:checked(market,fun()->A:market(Creds,S) end),
        J=damage_mm_cycle:journal(damage_mm_disk:path(S,journal),C),
        PS=damage_mm_funding:context(C,Snap,J),
        Plan=damage_mm_coinstore:checked(planning,fun()->damage_mm_plan:quotes(S,M,PS,Orders,C) end),
        {ok,#{uid=>maps:get(uid,Snap),mode=>preview_only,
          reference=>damage_mm_math:fmt(maps:get(reference,Plan)),
          funding=>maps:get(funding,Plan),skipped=>maps:get(skipped,Plan),
          quotes=>[Q#{price=>damage_mm_math:fmt(maps:get(price,Q)),
                      quantity=>damage_mm_math:fmt(maps:get(quantity,Q)),
                      notional_usdt=>damage_mm_math:fmt(damage_mm_math:mul(
                          maps:get(price,Q),maps:get(quantity,Q)))}
                   || Q<-maps:get(quotes,Plan)]}}
    catch Class:R:Stack -> {error,damage_mm_coinstore:safe_exception(Class,R,Stack)} end.

init({S,Args}) ->
    process_flag(trap_exit,true),
    C=proplists:get_value(config,Args,damage_mm_config:load(S)),
    {ok,Safe}=damage_mm_config:validate(C),
    Adapter=proplists:get_value(adapter,Args,damage_mm_coinstore),
    State=#{symbol=>S,config=>Safe,adapter=>Adapter,task=>undefined,timer=>undefined,
            failures=>0,not_before=>erlang:monotonic_time(millisecond),
            last_result=>#{state=>starting},last_success_ms=>undefined},
    {ok,schedule(State,0)}.
handle_call(status,_,S) ->
    Reply=maps:merge(maps:get(last_result,S),
        #{symbol=>maps:get(symbol,S),enabled=>maps:get(enabled,maps:get(config,S)),
          busy=>maps:get(task,S)=/=undefined,failures=>maps:get(failures,S),
          last_success_ms=>maps:get(last_success_ms,S)}),
    {reply,Reply,S};
%% Operator recovery is mutually exclusive with the trading/cleanup task.
%% The task performs reads only. Durable mutation happens in this server.
handle_call({operator_recovery,Action,Request},From,S) ->
    case {maps:get(enabled,maps:get(config,S)),maps:get(task,S)} of
        {true,_} -> {reply,{error,recovery_requires_pause},S};
        {false,undefined} ->
            cancel_timer(S), Parent=self(), Id=make_ref(),
            C=maps:get(config,S), Sym=maps:get(symbol,S), A=maps:get(adapter,S),
            Path=damage_mm_disk:path(Sym,journal),
            {Pid,Mon}=spawn_opt(fun() ->
                Result=try damage_mm_recovery:prepare(Action,C,A,Path,Request,
                                      erlang:system_time(millisecond))
                       catch _:Why when is_atom(Why) -> {error,Why};
                             _:_ -> {error,recovery_read_failed} end,
                Parent!{recovery_result,Id,Result}
            end,[link,monitor]),
            Timer=erlang:send_after(90000,self(),{recovery_timeout,Id}),
            {noreply,S#{timer=>undefined,task=>#{kind=>recovery,id=>Id,pid=>Pid,
                monitor=>Mon,timeout=>Timer,from=>From,action=>Action,path=>Path}}};
        _ -> {reply,{error,recovery_busy_retry},S}
    end;
%% A venue permission denial cannot be cleared by enable/2 or a timer. An
%% explicit shell acknowledgement is serialized with the trading task here.
handle_call({acknowledge_api_resolution,Options},_,S) ->
    C=maps:get(config,S),
    case {maps:get(enabled,C),maps:get(task,S)} of
        {true,_} -> {reply,{error,api_resolution_requires_pause},S};
        {false,undefined} ->
            Sym=maps:get(symbol,S),
            Reply=damage_mm_restriction:acknowledge(Sym,C,damage_mm_disk:path(Sym,journal),Options),
            case Reply of
                {ok,Info} ->
                    Previous=maps:without([api_trading,rejected_submission_count],maps:get(last_result,S)),
                    {reply,Reply,S#{last_result=>maps:merge(Previous,Info)}};
                _ -> {reply,Reply,S}
            end;
        _ -> {reply,{error,api_resolution_busy_retry},S}
    end;
handle_call({authorize,Hash},_,S) ->
    C=maps:get(config,S),
    Allowed=try maps:get(enabled,C) andalso
        Hash=:=crypto:hash(sha256,term_to_binary(C,[deterministic])) andalso
        C=:=damage_mm_config:load(maps:get(symbol,S)) catch _:_ -> false end,
    {reply,case Allowed of true->ok; false->{error,execution_paused_or_config_changed} end,S};
handle_call({configure,C},_,S) ->
    case damage_mm_config:validate(C) of
        {ok,Safe} ->
            case Safe=:=maps:get(config,S) of
                true->{reply,ok,S};
                false->abort_recovery(S,recovery_policy_changed),kill_task(S),
                    New=S#{config=>Safe,task=>undefined,failures=>0,
                            not_before=>erlang:monotonic_time(millisecond)},
                    {reply,ok,schedule(New,0)}
            end;
        Error->{reply,Error,S}
    end;
handle_call(quiesce,_,S) ->
    abort_recovery(S,recovery_policy_changed),kill_task(S), C=maps:get(config,S),
    {reply,ok,schedule(S#{config=>C#{enabled=>false},task=>undefined,
                          not_before=>erlang:monotonic_time(millisecond)},0)};
handle_call(get_rate,_,S) -> {reply,{error,use_price_feed},S};
handle_call({convert,_},_,S) -> {reply,{error,use_price_feed},S};
handle_call(_,_,S) -> {reply,{error,bad_call},S}.
handle_cast(rebalance,S) -> {noreply,launch_if_due(S)};
handle_cast(stop,S) ->
    %% Legacy stop requests are routed to the durable controller outside this server.
    damage_mm_control:disable_async(maps:get(symbol,S)),{noreply,S};
handle_cast(_,S) -> {noreply,S}.
handle_info({timeout,Ref,tick},#{timer:=Ref}=S) -> {noreply,launch_if_due(S#{timer=>undefined})};
handle_info(rebalance,S) -> {noreply,launch_if_due(S)};
handle_info(run_strategy,S) -> {noreply,launch_if_due(S)};
handle_info({recovery_result,Id,Result},#{task:=#{kind:=recovery,id:=Id}}=S) ->
    {noreply,finish_recovery(Result,S)};
handle_info({recovery_timeout,Id},#{task:=#{kind:=recovery,id:=Id}}=S) ->
    {noreply,finish_recovery({error,recovery_timeout_no_journal_change},S)};
handle_info({'DOWN',Ref,process,_,_},#{task:=#{kind:=recovery,monitor:=Ref}}=S) ->
    {noreply,finish_recovery({error,recovery_read_worker_exited},S)};
handle_info({cycle_result,Id,Result},#{task:=#{id:=Id}}=S) -> {noreply,finish(Result,S)};
handle_info({cycle_timeout,Id},#{task:=#{id:=Id}}=S) ->
    kill_task(S),{noreply,finish({error,#{reason=>cycle_timeout,cleanup=>pending}},S)};
handle_info({'DOWN',Ref,process,_,_},#{task:=#{monitor:=Ref}}=S) ->
    {noreply,finish({error,#{reason=>cycle_worker_exited,cleanup=>pending}},S)};
handle_info(_,S) -> {noreply,S}.
terminate(_,S) -> abort_recovery(S,recovery_worker_stopped),cancel_timer(S),kill_task(S),ok.
code_change(_,S,_) when is_map(S) -> {ok,S};
code_change(_,_,_) -> {error,restart_required_for_legacy_market_maker}.

finish_recovery(Result,S) ->
    Task=maps:get(task,S), C=maps:get(config,S), Sym=maps:get(symbol,S),
    kill_task(S),
    Reply=case {maps:get(action,Task),Result} of
        {quarantine,{ok,Plan}} -> damage_mm_recovery:commit(Sym,C,maps:get(path,Task),Plan);
        _ -> Result
    end,
    gen_server:reply(maps:get(from,Task),Reply),
    New=case {maps:get(action,Task),Reply} of
        {quarantine,{ok,Info}} ->
            S#{last_result=>maps:merge(#{state=>paused,active_orders=>0,
                        cleanup=>operator_quarantined},Info),failures=>0};
        _ -> S
    end,
    %% Keep the saved pause; never submit an order as part of recovery.
    schedule(New#{task=>undefined,
        not_before=>erlang:monotonic_time(millisecond)+maps:get(refresh_ms,C)},
        maps:get(refresh_ms,C)).
abort_recovery(#{task:=#{kind:=recovery,from:=From}},Reason) ->
    gen_server:reply(From,{error,Reason});
abort_recovery(_,_) -> ok.

launch_if_due(#{task:=Task}=S) when is_map(Task) -> S;
launch_if_due(S) ->
    Now=erlang:monotonic_time(millisecond),
    case Now<maps:get(not_before,S) of
        true->schedule(S,maps:get(not_before,S)-Now);
        false->launch(S)
    end.
launch(S) ->
    cancel_timer(S), Parent=self(), Id=make_ref(), C=maps:get(config,S),
    Sym=maps:get(symbol,S), A=maps:get(adapter,S), Path=damage_mm_disk:path(Sym,journal),
    Hash=crypto:hash(sha256,term_to_binary(C,[deterministic])),
    {Pid,Mon}=spawn_opt(fun()->
        Guard=fun()->gen_server:call(Parent,{authorize,Hash},5000) end,
        Result=damage_mm_cycle:run(Sym,C,A,Path,Guard),
        Parent!{cycle_result,Id,Result}
    end,[link,monitor]),
    T=erlang:send_after(maps:get(cycle_timeout_ms,C),self(),{cycle_timeout,Id}),
    S#{timer=>undefined,task=>#{id=>Id,pid=>Pid,monitor=>Mon,timeout=>T}}.
finish(Result,S) ->
    log_transition(Result,S),
    kill_task(S), C=maps:get(config,S), Base=maps:get(refresh_ms,C),
    {Failures,Delay,Public,Last}=case Result of
        {ok,Info}->{0,Base,Info,erlang:system_time(millisecond)};
        {error,Info}->
            F=min(20,maps:get(failures,S)+1),
            Cap=maps:get(max_backoff_ms,C),
            D=min(Cap,Base*(1 bsl min(F-1,12))),
            {F,min(Cap,D+(erlang:phash2({self(),F}) rem max(1,D div 10))),
             Info#{state=>blocked},maps:get(last_success_ms,S)}
    end,
    New=S#{task=>undefined,failures=>Failures,last_result=>Public,last_success_ms=>Last,
           not_before=>erlang:monotonic_time(millisecond)+Delay},
    schedule(New,Delay).
log_transition({error, Info}, S) ->
    Previous = maps:get(last_result,S),
    case maps:get(reason,Info,undefined) =:= maps:get(reason,Previous,undefined) of
        true -> ok;
        false -> logger:warning("Live MM ~ts blocked: ~p", [maps:get(symbol,S),Info])
    end;
log_transition({ok, _}, #{failures := F} = S) when F > 0 ->
    logger:info("Live MM ~ts reconciliation recovered", [maps:get(symbol,S)]);
log_transition(_,_) -> ok.

kill_task(#{task:=#{pid:=P,monitor:=M,timeout:=T}}) ->
    erlang:cancel_timer(T),erlang:demonitor(M,[flush]),exit(P,kill),ok;
kill_task(_) -> ok.
cancel_timer(#{timer:=T}) when is_reference(T) -> erlang:cancel_timer(T),ok;
cancel_timer(_) -> ok.
schedule(S,Delay) -> cancel_timer(S),S#{timer=>erlang:start_timer(max(0,Delay),self(),tick)}.

%% Read-only legacy helpers. Financial writes must use the journaled worker.
fetch_public_book(S) ->
    try
        M=damage_mm_coinstore:public_book(damage_mm_math:symbol(S)),
        Scale=damage_mm_math:scale(),
        {ok,#{asks=>[{P/Scale,Q/Scale}||{P,Q}<-maps:get(asks,M)],
              bids=>[{P/Scale,Q/Scale}||{P,Q}<-maps:get(bids,M)]}}
    catch _:R->{error,damage_mm_cycle:safe_reason(R)} end.
get_mid_price(S,_Rules) ->
    case fetch_public_book(S) of
        {ok,#{asks:=As,bids:=Bs}}->
            A=lists:min([P||{P,_}<-As]),B=lists:max([P||{P,_}<-Bs]),
            {ok,#{mid=>(A+B)/2,best_bid=>B,best_ask=>A,symbol=>S,
                  spread_bp=>(A-B)*20000/(A+B)}};
        E->E
    end.
fetch_active_orders(S) ->
    try {ok,damage_mm_coinstore:active(damage_mm_coinstore:credentials(),damage_mm_math:symbol(S))}
    catch _:R->{error,damage_mm_cycle:safe_reason(R)} end.
print_orderbook(S) -> fetch_public_book(S).
place_order(_,_,_,_) -> {error,use_supervised_journaled_market_maker}.
start_ws_ticker() -> {error,rest_polling_in_use}.
get_all_tickers() -> {error,use_public_market_data_adapter}.
round_up(P,N) -> F=math:pow(10,N),erlang:ceil(P*F)/F.
