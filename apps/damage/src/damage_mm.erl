%% Apache-2.0. Supervised single-symbol live market maker.
%% Remote I/O is linked/monitored and bounded; OTP calls remain responsive.
-module(damage_mm).
-export([optimize/0,optimize/1,advise/1,advise/2]).
-export([live_preview/0,live_preview/1,live_confirm/2,live_status/0,live_stop/0]).
-export([cleanup_review/1,cleanup_resolve/2]).
-export([bootstrap/0,bootstrap/1,bootstrap_watch/2]).
-export([trade_window/0,native_profile/4,native_check/0,native_check/1,native_report/0,reference_status/1]).
-export([depth/1,inventory/1,external_orders/1,takeover_status/1,
         cleanup_preview/1,cleanup_preview/2,cleanup_confirm/2,cleanup_reconcile/1]).
-behaviour(gen_server).
-export([start/0,start_link/1,where/1,stop/1,enable/2,pause/1,status/1,preview/2,
         rebalance/1,setup_ladders/1,set_config/2,quiesce/1]).
-export([get_mid_price/2,fetch_public_book/1,fetch_active_orders/1,print_orderbook/1,
         place_order/4,start_ws_ticker/0,get_all_tickers/0,round_up/2]).
-ifdef(TEST).
-export([optimize_with/2,bootstrap_with/2,preview_with/3,native_check_with/2,native_activation/5]).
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
pause(S) ->
    Sym=damage_mm_math:symbol(S),
    case Sym of <<"DAMAGEUSDT">> -> _=live_stop(); _ -> ok end,
    damage_mm_control:configure(Sym,#{enabled=>false}).

%% One live pair is separate from the persistent, recurring enable/2 policy.
live_preview() -> preview_pair(trial).
live_preview(Opts) when is_map(Opts) -> preview_pair(Opts);
live_preview(_) -> {error,invalid_hold_options}.

preview_pair(Opts) ->
    Sym= <<"DAMAGEUSDT">>,
    try
        C=damage_mm_config:load(Sym), P=damage_mm_disk:path(Sym,journal),
        case Opts of
            trial -> damage_mm_trial:prepare(C,damage_mm_coinstore,P);
            _ -> damage_mm_trial:prepare(C,damage_mm_coinstore,P,Opts)
        end
    catch _:Why -> {error,damage_mm_cycle:safe_reason(Why)} end.
live_confirm(Review,Decision) ->
    case damage_mm_trial:decision(Review,Decision) of
        true -> live_call({live_pair,Review,Decision});
        false -> {error,explicit_confirmation_required}
    end.
live_stop() -> live_call(live_stop).
live_status() -> live_call(live_status).
live_call(Request) ->
    case where(<<"DAMAGEUSDT">>) of
        undefined -> {error,not_running};
        P -> try gen_server:call(P,Request,5000)
             catch exit:_ -> {error,check_live_status} end
    end.
quiesce(P) when is_pid(P) -> gen_server:call(P,quiesce,5000).
set_config(P,C) -> gen_server:call(P,{configure,C},5000).
rebalance(S) -> case where(S) of undefined->{error,not_running}; P->gen_server:cast(P,rebalance) end.
setup_ladders(S) -> rebalance(S). %% No timers in the caller's shell!

enable(S0,Patch) when is_map(Patch) ->
    S=damage_mm_math:symbol(S0),
    try
        C=damage_mm_config:load(S),
        Creds=damage_mm_coinstore:credentials(),
        #{uid:=Uid}=Snap=damage_mm_coinstore:snapshot(Creds),
        case maps:get(expected_uid,C) of
            undefined->ok; Uid->ok; _->error(exchange_account_identity_changed)
        end,
        %% Reject an attempted account override, even though the read is authenticated.
        case maps:get(expected_uid,Patch,Uid) of Uid->ok; _->error(exchange_account_identity_changed) end,
        Changes=Patch#{enabled=>true,expected_uid=>Uid},
        Merged=maps:merge(C,Changes),
        ok=damage_mm_risk:activation(S,Merged),
        case {maps:get(enabled,C),maps:get(native_policy,Merged,off)} of
            {false,N} when is_map(N) ->
                {ok,Validated}=damage_mm_config:validate(Merged),
                ok=native_activation(S,Validated,damage_mm_coinstore,Creds,Snap);
            _ -> ok
        end,
        damage_mm_control:configure(S,Changes)
    catch _:R -> {error,damage_mm_cycle:safe_reason(R)} end.
%% Do not arm a paused native worker to start trading later if its book,
%% inventory or reference checks already fail. No write or test order.
native_activation(<<"DAMAGEUSDT">>=S,C,A,Creds,#{uid:=Uid}=Snap) ->
    ok=damage_mm_takeover:ensure_clear(S),
    J=damage_mm_cycle:journal(damage_mm_disk:path(S,journal),C),
    case maps:get(uid,J)=:=Uid andalso maps:get(expected_uid,C)=:=Uid of
        true -> ok; false -> error(exchange_account_identity_changed)
    end,
    case map_size(maps:get(orders,J)) of
        0 -> ok; _ -> error(awaiting_terminal_order_confirmation)
    end,
    Raw=A:active(Creds,S), ok=damage_mm_risk:account(C,Raw,J),
    Report=damage_mm_cycle:depth_preview(S,C,A:market(Creds,S),Snap,Raw,J),
    case Report of
        #{trading_denied:=true} -> error(exchange_api_trading_disabled);
        #{blocked:=Why} -> error(Why);
        #{depth_check:=ok} -> ok;
        #{depth_check:=Why} -> error(Why)
    end;
native_activation(_,_,_,_,_) -> error(unsupported_market_maker_symbol).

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
    Public=case maps:get(task,S) of
        #{kind:=trial} -> (maps:without([cleanup,active_orders,reason],Reply))#{state=>live_pair_running};
        _ -> Reply
    end,
    {reply,Public,S};
handle_call(live_status,_,S) ->
    {reply,trial_status(S),S};
handle_call(live_stop,_,S) ->
    {reply,ok,request_trial_stop(S)};
handle_call({live_pair,R,D},_,
            #{symbol:= <<"DAMAGEUSDT">>,config:=#{enabled:=false},task:=undefined}=S) ->
    case damage_mm_trial:decision(R,D) of
        true -> {reply,{ok,#{state=>checking_live_pair}},start_trial(R,D,S)};
        false -> {reply,{error,explicit_confirmation_required},S}
    end;
handle_call({live_pair,_,_},_,S) -> {reply,{error,live_pair_requires_idle_paused_worker},S};
handle_call({trial_authorize,Token,C},{Pid,_},
            #{symbol:=Sym,config:=C,task:=#{kind:=trial,id:=Token,pid:=Pid,stop:=false}}=S) ->
    Valid=try not maps:get(enabled,C) andalso C=:=damage_mm_config:load(Sym)
          catch _:_ -> false end,
    case Valid of
        true -> {reply,ok,trial_heartbeat(S)};
        false -> {reply,denied,S}
    end;
handle_call({trial_authorize,_,_},_,S) -> {reply,denied,S};
%% Operator recovery is mutually exclusive with the trading/cleanup task.
%% Takeover uses a separate pending file. Native recovery commits in this server.
handle_call({takeover_authorize,C,A},{Pid,_},
            #{config:=C,adapter:=A,task:=#{action:=takeover,pid:=Pid}}=S) ->
    {reply,case maps:get(enabled,C) of false->ok; true->denied end,S};
handle_call({operator_recovery,Action,Request},From,S) ->
    case {maps:get(enabled,maps:get(config,S)),maps:get(task,S)} of
        {true,_} -> {reply,{error,recovery_requires_pause},S};
        {false,undefined} ->
            cancel_timer(S), Parent=self(), Id=make_ref(),
            C=maps:get(config,S), Sym=maps:get(symbol,S), A=maps:get(adapter,S),
            Path=damage_mm_disk:path(Sym,journal),
            {Pid,Mon}=spawn_opt(fun() ->
                Result=try
                    case Action of
                        takeover when Sym=:= <<"DAMAGEUSDT">> ->
                            damage_mm_takeover:worker(Parent,Request,C,A);
                        _ -> damage_mm_recovery:prepare(Action,C,A,Path,Request,
                                      erlang:system_time(millisecond))
                    end
                       catch _:Why when is_atom(Why) -> {error,Why};
                             _:_ -> {error,recovery_read_failed} end,
                Parent!{recovery_result,Id,Result}
            end,[link,monitor]),
            Timeout=case Action of takeover->310000; _->90000 end,
            Timer=erlang:send_after(Timeout,self(),{recovery_timeout,Id}),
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
handle_call({configure,C},_,#{task:=#{kind:=trial},config:=Old}=S) when C=/=Old ->
    {reply,{error,live_pair_busy},request_trial_stop(S)};
handle_call(quiesce,_,#{task:=#{kind:=trial}}=S) ->
    {reply,ok,request_trial_stop(S)};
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
    damage_mm_control:disable_async(maps:get(symbol,S)),{noreply,request_trial_stop(S)};
handle_cast(_,S) -> {noreply,S}.
handle_info({timeout,Ref,tick},#{timer:=Ref}=S) -> {noreply,launch_if_due(S#{timer=>undefined})};
handle_info(rebalance,S) -> {noreply,launch_if_due(S)};
handle_info(run_strategy,S) -> {noreply,launch_if_due(S)};
handle_info({recovery_result,Id,Result},#{task:=#{kind:=recovery,id:=Id}}=S) ->
    {noreply,finish_recovery(Result,S)};
handle_info({recovery_timeout,Id},#{task:=#{action:=takeover,id:=Id}}=S) ->
    {noreply,finish_recovery({error,check_takeover_receipts},S)};
handle_info({recovery_timeout,Id},#{task:=#{kind:=recovery,id:=Id}}=S) ->
    {noreply,finish_recovery({error,recovery_timeout_no_journal_change},S)};
handle_info({'DOWN',Ref,process,_,_},#{task:=#{kind:=recovery,monitor:=Ref}}=S) ->
    {noreply,finish_recovery({error,recovery_read_worker_exited},S)};
handle_info({trial_result,Id,Result},#{task:=#{kind:=trial,id:=Id}}=S) ->
    {noreply,finish_trial(Result,S)};
handle_info({timeout,Ref,{trial_timeout,Id}},#{task:=#{kind:=trial,id:=Id,timeout:=Ref}}=S) ->
    {noreply,finish_trial({error,#{reason=>trial_timeout,cleanup=>pending}},S)};
handle_info({'DOWN',Ref,process,_,_},#{task:=#{kind:=trial,monitor:=Ref}}=S) ->
    {noreply,finish_trial({error,#{reason=>trial_worker_exited,cleanup=>pending}},S)};
handle_info({cycle_result,Id,Result},#{task:=#{id:=Id}}=S) -> {noreply,finish(Result,S)};
handle_info({cycle_timeout,Id},#{task:=#{id:=Id}}=S) ->
    kill_task(S),{noreply,finish({error,#{reason=>cycle_timeout,cleanup=>pending}},S)};
handle_info({'DOWN',Ref,process,_,_},#{task:=#{monitor:=Ref}}=S) ->
    {noreply,finish({error,#{reason=>cycle_worker_exited,cleanup=>pending}},S)};
handle_info(_,S) -> {noreply,S}.
terminate(_,S) -> abort_recovery(S,recovery_worker_stopped),cancel_timer(S),kill_task(S),ok.
code_change(_,S,_) when is_map(S) -> {ok,S};
code_change(_,_,_) -> {error,restart_required_for_legacy_market_maker}.

start_trial(Review,Decision,#{config:=C,symbol:=Sym,adapter:=A}=S) ->
    cancel_timer(S), Parent=self(), Id=make_ref(), Path=damage_mm_disk:path(Sym,journal),
    {Pid,Mon}=spawn_opt(fun() ->
        Result=damage_mm_cycle:live_trial(Parent,Id,C,A,Path,Review,Decision),
        Parent!{trial_result,Id,Result}
    end,[link,monitor]),
    %% Progress can extend the watchdog only to this absolute deadline.
    Limit=erlang:monotonic_time(millisecond)+max(60000,maps:get(lifetime_ms,Review))+90000,
    T=erlang:start_timer(150000,self(),{trial_timeout,Id}),
    S#{timer=>undefined,last_trial_result=>checking_live_pair,
       task=>#{kind=>trial,pid=>Pid,id=>Id,monitor=>Mon,timeout=>T,stop=>false,
               ticket=>maps:get(confirmation,Review),deadline=>Limit}}.

%% The monitor calls back before every poll. A hung exchange task keeps
%% the 150-second watchdog even when a much longer hold was approved.
trial_heartbeat(#{task:=#{deadline:=Limit,timeout:=T,id:=Id}=Task}=S) ->
    Left=Limit-erlang:monotonic_time(millisecond),
    case erlang:read_timer(T) of
        Ms when is_integer(Ms),Ms<90000,Left>Ms ->
            erlang:cancel_timer(T),
            Next=erlang:start_timer(min(150000,Left),self(),{trial_timeout,Id}),
            S#{task=>Task#{timeout=>Next}};
        _ -> S
    end.

request_trial_stop(#{task:=#{kind:=trial,pid:=Pid}=T}=S) ->
    Pid!stop_pair,S#{task=>T#{stop=>true}};
request_trial_stop(S) -> S.

trial_status(#{config:=C,symbol:=Sym,task:=Task}=S) ->
    try
        J=damage_mm_cycle:journal(damage_mm_disk:path(Sym,journal),C),
        %% During revalidation the journal may still describe the preceding
        %% pair. Never show old prices or visibility as evidence of a new run.
        {Phase,Shown}=trial_phase(Task,J),
        (damage_mm_trial:status(Shown))#{symbol=>Sym,enabled=>maps:get(enabled,C),
            trial_phase=>Phase,trial_running=>case Task of #{kind:=trial}->true; _->false end,
            last_trial_result=>maps:get(last_trial_result,S,none)}
    catch _:Why -> {error,damage_mm_cycle:safe_reason(Why)} end.

trial_phase(#{kind:=trial,stop:=true},J) -> {stopping,J};
trial_phase(#{kind:=trial,ticket:=H},#{trial_ticket_hash:=H,trial_open:=true}=J) ->
    Open=maps:values(maps:get(orders,J)),
    Phase=case {maps:get(pair_verified_ms,J,undefined),Open} of
        {_,[]} when map_size(map_get(trial_orders,J))>0 -> reconciling;
        {undefined,_} -> placing;
        {_,[#{status:= <<"SUBMITTED">>,phase:=P},#{status:= <<"SUBMITTED">>,phase:=Q}]}
            when P=/=cancel_pending,Q=/=cancel_pending -> monitoring;
        _ -> reconciling
    end,
    {Phase,J};
trial_phase(_,#{trial_open:=true}=J) -> {cleanup_pending,J};
trial_phase(#{kind:=trial},_) -> {checking,#{}};
trial_phase(_,#{trial_ticket_hash:=_}=J) -> {closed,J};
trial_phase(_,J) -> {idle,J}.

finish_trial({_,Info}=Result,S) ->
    kill_task(S),
    %% Retry only unresolved cleanup through the existing paused cycle.
    Delay=case maps:get(cleanup,Info) of pending->1000; _->0 end,
    State=case maps:get(cleanup,Info) of pending->blocked; _->paused end,
    schedule(S#{task=>undefined,last_trial_result=>Result,last_result=>Info#{state=>State},
                not_before=>erlang:monotonic_time(millisecond)+Delay},Delay).

finish_recovery(Result,S) ->
    Task=maps:get(task,S), C=maps:get(config,S), Sym=maps:get(symbol,S),
    kill_task(S),
    Reply=case {maps:get(action,Task),Result} of
        {resolve_1101,{ok,Plan}} -> damage_mm_recovery:commit(Sym,C,maps:get(path,Task),Plan);
        {quarantine,{ok,Plan}} -> damage_mm_recovery:commit(Sym,C,maps:get(path,Task),Plan);
        _ -> Result
    end,
    gen_server:reply(maps:get(from,Task),Reply),
    New=case {maps:get(action,Task),Reply} of
        {resolve_1101,{ok,Info}} ->
            S#{last_result=>Info,failures=>0};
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

%% Unpersisted and read-only. Nothing in these entry points starts a worker.
bootstrap() -> bootstrap(#{}).
bootstrap(Opts) -> bootstrap_with(Opts,damage_mm_coinstore).
bootstrap_with(Opts,A) ->
    case damage_mm_bootstrap:options(Opts) of
        {ok,Settings} ->
            read_snapshot(#{},A,fun(S,C,M,Snap,Raw,J) ->
                History=try damage_mm_reference:history(A:public_trades(S),
                             maps:get(min_trade_usdt,Settings),maps:get(history_days,Settings)*86400000)
                        catch _:Why -> #{status=>unavailable,reason=>damage_mm_cycle:safe_reason(Why)} end,
                damage_mm_bootstrap:report(Settings,C,M,Snap,Raw,J,catch_pending(S),History)
            end);
        Error -> Error
    end.
bootstrap_watch(Opts,Samples) ->
    damage_mm_bootstrap:watch(Opts,Samples).

native_profile(Path,Sources,Floor,Ceiling) ->
    damage_mm_risk:profile(Path,Sources,Floor,Ceiling).

reference_status(#{native_policy:=#{reference:=R}}) ->
    try {ok,damage_mm_risk:public_reference(damage_mm_reference:read(R))}
    catch _:Why -> {error,damage_mm_cycle:safe_reason(Why)} end;
reference_status(_) -> {error,invalid_reference_config}.

native_report() ->
    S= <<"DAMAGEUSDT">>,
    try
        C=damage_mm_config:load(S),
        J=damage_mm_cycle:journal(damage_mm_disk:path(S,journal),C),
        {ok,(damage_mm_cycle:native_summary(C,J))#{mode=>journal_only,
            gross_budget=>damage_mm_budget:report(J),
            enabled=>maps:get(enabled,C),configured=>maps:is_key(native_policy,C),
            history=>damage_mm_monitor:history(J)}}
    catch _:Why -> {error,damage_mm_cycle:safe_reason(Why)} end.

trade_window() ->
    try {ok,window(damage_mm_coinstore)}
    catch _:Why -> {error,damage_mm_cycle:safe_reason(Why)} end.
window(A) ->
    damage_mm_reference:trade_window(A:public_trades(<<"DAMAGEUSDT">>)).

%% No mutation, model or exchange writes. Advice requires a separate call.
optimize() -> optimize(#{}).
optimize(Patch) -> optimize_with(Patch,damage_mm_coinstore).
optimize_with(Patch,A) when is_map(Patch) ->
    read_snapshot(Patch,A,fun(S,C,M,Snap,Raw,J) ->
        damage_mm_strategy:report(C,M,Snap,Raw,J,catch_pending(S),price_feed:billing_status())
    end);
optimize_with(_,_) -> {error,invalid_market_maker_config}.

advise(Report) ->
    checked_advice(Report,fun damage_mm_advisor:explain/1).

%% An explicit pin applies to one reviewed report only, without changing
%% shared application state or enabling inference on any worker.
advise(Report,Pin) when is_map(Pin) ->
    checked_advice(Report,fun(Brief)->damage_mm_advisor:explain(Brief,Pin) end);
advise(_,_) -> {error,invalid_local_config}.

checked_advice(#{mode:=read_only,symbol:= <<"DAMAGEUSDT">>,brief:=Brief,evidence:=E}=Report,F) ->
    case damage_mm_strategy:evidence(maps:remove(evidence,Report))=:=E of
        true -> F(Brief);
        false -> {error,changed_report}
    end;
checked_advice(_,_) -> {error,invalid_optimizer_report}.

%% 201 is the operator's diagnostic target per side. It never sets a budget.
native_check() -> native_check(201).
native_check(Target) -> native_check_with(Target,damage_mm_coinstore).
native_check_with(Target,A) ->
    read_snapshot(#{},A,fun(S,C,M,Snap,Raw,J) ->
        Book=damage_mm_depth:book(M),
        Guard=min(500,maps:get(max_spread_bps,C)),
        Funds=damage_mm_capacity:report(C,M,Snap,Target,damage_mm_cycle:roll_day(J)),
        Checks=[{worker_enabled,maps:get(enabled,C)},
                {api_denied,damage_mm_restriction:denied(J)},
                {cleanup_pending,catch_pending(S)},
                {journal_orders_present,map_size(maps:get(orders,J))>0},
                {account_orders_present,Raw=/=[]},
                {public_spread_limit,maps:get(spread_bps_ceiling,Book)>Guard},
                {independent_reference_required,not maps:is_key(native_policy,C)},
                {depth_policy_off,maps:get(depth_policy,C,off)=:=off},
                {capacity_shortfall,maps:get(status,Funds)=:=blocked}],
        %% Keep the diagnostic usable if the optional public trades endpoint
        %% is down. The public sample cannot feed the order planner.
        Window=try window(A) catch _:Why -> #{status=>unavailable,
                         reason=>damage_mm_cycle:safe_reason(Why)} end,
        Base=#{symbol=>S,mode=>read_only,enabled=>maps:get(enabled,C),trade_window=>Window,
               account_order_count=>length(Raw),public_mid_band=>Book,capacity=>Funds,
               spread_guard_bps=>Guard,external_activity=>unverified,
               trading_permission=>unverified,blockers=>[K||{K,true}<-Checks]},
        case maps:is_key(native_policy,C) of
            true ->
                Preview=damage_mm_cycle:depth_preview(S,C,M,Snap,Raw,J),
                Extra=case Preview of
                    #{blocked:=Failure} -> [Failure];
                    #{depth_check:=ok} -> [];
                    #{depth_check:=Failure} -> [Failure]
                end,
                Base#{policy_preview=>Preview,blockers=>lists:usort(maps:get(blockers,Base)++Extra)};
            false -> Base
        end
    end).
catch_pending(S) ->
    try ok=damage_mm_takeover:ensure_clear(S),false catch _:_ -> true end.

depth(Patch) when is_map(Patch) ->
    read_snapshot(Patch,damage_mm_coinstore,fun damage_mm_cycle:depth_preview/6).

read_snapshot(Patch,A,Report) ->
    S= <<"DAMAGEUSDT">>,
    try
        Old=damage_mm_config:load(S),
        false=maps:is_key(expected_uid,Patch) orelse maps:is_key(enabled,Patch),
        {ok,C}=damage_mm_config:validate(maps:merge(Old,Patch)),
        Creds=A:credentials(), Snap=A:snapshot(Creds),
        J=damage_mm_cycle:journal(damage_mm_disk:path(S,journal),C),
        U=maps:get(uid,Snap),
        lists:foreach(fun(undefined)->ok; (V) when V=:=U->ok;
                         (_)->error(exchange_account_identity_changed) end,
                      [maps:get(expected_uid,C),maps:get(uid,J)]),
        Raw=A:active(Creds,S), M=A:market(Creds,S),
        {ok,Report(S,C,M,Snap,Raw,J)}
    catch Class:R:Stack -> {error,damage_mm_coinstore:safe_exception(Class,R,Stack)} end.

inventory(S) -> damage_mm_takeover:read(S,inventory).
external_orders(S) -> damage_mm_takeover:read(S,external).
takeover_status(S) -> damage_mm_takeover:read(S,status).
cleanup_preview(S) -> cleanup_preview(S,major).
cleanup_preview(S,Sel) -> damage_mm_takeover:read(S,{preview,Sel}).
cleanup_confirm(#{symbol:=S}=P,Decision) -> takeover_call(S,{execute,P,Decision}).
cleanup_reconcile(S) -> takeover_call(S,reconcile).
takeover_call(S,Action) ->
    try
        <<"DAMAGEUSDT">>=damage_mm_math:symbol(S),
        case where(S) of
            undefined -> {error,not_running};
            P -> gen_server:call(P,{operator_recovery,takeover,Action},320000)
        end
    catch _:_ -> {error,check_takeover_receipts} end.

cleanup_review(S) -> damage_mm_takeover:read(S,review_pending).
cleanup_resolve(#{symbol:=S}=Review,{confirmed_canceled,Id,Hash}) ->
    takeover_call(S,{resolve_pending,Review,Id,Hash});
cleanup_resolve(_,_) -> {error,explicit_confirmation_required}.
