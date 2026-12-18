%% Apache-2.0. Durable configuration + bounded worker recovery, independent of ECAI health.
-module(damage_mm_control).
-behaviour(gen_server).
-export([start_link/0,configure/2,disable_async/1,sync/0,status/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
configure(S,P)->gen_server:call(?MODULE,{configure,S,P},15000).
disable_async(S)->gen_server:cast(?MODULE,{disable,S}).
sync()->gen_server:call(?MODULE,sync,15000).
status()->gen_server:call(?MODULE,status,3000).
init([])->self()!tick,{ok,#{results=>#{},timer=>undefined}}.
handle_call(status,_,S)->{reply,maps:get(results,S),S};
handle_call(sync,_,S)->New=refresh(S),{reply,maps:get(results,New),New};
handle_call({configure,Sym0,Patch},_,S)->
    Reply=try
        Sym=damage_mm_math:symbol(Sym0),
        Old=damage_mm_config:load(Sym),
        Merged=maps:merge(Old,Patch),
        {ok,Safe}=damage_mm_config:validate(Merged),
        ok=damage_mm_risk:activation(Sym,Safe),
        case maps:get(depth_policy,Safe,off) of
            off -> ok;
            _ -> <<"DAMAGEUSDT">>=Sym,
                 case maps:get(enabled,Safe) of
                     true ->
                         ok=damage_mm_depth:check_time(Safe),
                         case maps:get(native_policy,Safe,off) of
                             off -> ok;
                             #{reference:=RConfig} -> _=damage_mm_reference:read(RConfig),ok
                         end;
                     false -> ok
                 end
        end,
        case maps:get(enabled,Safe) of
            true->ok=damage_mm_takeover:ensure_clear(Sym);
            false->ok
        end,
        ok=damage_mm_funding:transition(Sym,Old,Safe),
        %% Identity cannot be changed by an ordinary policy update.
        case maps:get(expected_uid,Old) of
            undefined->ok;
            U->true=maps:get(expected_uid,Safe)=:=U
        end,
        ok=damage_mm_config:save(Sym,Safe),
        {ok,#{symbol=>Sym,enabled=>maps:get(enabled,Safe),persisted=>true}}
    catch _:R->{error,damage_mm_cycle:safe_reason(R)} end,
    New=refresh(S),{reply,Reply,New};
handle_call(_,_,S)->{reply,{error,bad_call},S}.
handle_cast({disable,Sym},S)->
    _=try C=damage_mm_config:load(Sym),damage_mm_config:save(Sym,C#{enabled=>false})
      catch _:_ -> error end,
    {noreply,refresh(S)};
handle_cast(_,S)->{noreply,S}.
handle_info(tick,S)->
    New=refresh(S),T=erlang:send_after(15000,self(),tick),{noreply,New#{timer=>T}};
handle_info(_,S)->{noreply,S}.
terminate(_,S)->case maps:get(timer,S) of T when is_reference(T)->erlang:cancel_timer(T); _->ok end,ok.
code_change(_,S,_)->{ok,S}.
refresh(S)->
    Results=maps:from_list([{Sym,reconcile(Sym)}||Sym<-damage_mm_config:symbols()]),
    S#{results=>Results}.
reconcile(Sym)->
    try
        C=damage_mm_config:load(Sym),
        Exists=filelib:is_regular(damage_mm_disk:path(Sym,journal)),
        case {damage_mm:where(Sym),maps:get(enabled,C) orelse Exists} of
            {undefined,false}->disabled;
            {undefined,true}->
                case supervisor:start_child(damage_mm_sup,damage_mm_sup:worker_spec(Sym,C)) of
                    {ok,_}->starting;
                    {ok,_,_}->starting;
                    {error,{already_started,_}}->running;
                    {error,already_present}->
                        case supervisor:restart_child(damage_mm_sup,{damage_mm,Sym}) of
                            {ok,_}->starting; _->{error,restart_failed}
                        end;
                    _->{error,start_failed}
                end;
            {P,_}->ok=damage_mm:set_config(P,C),running
        end
    catch _:_ ->
        %% Corrupt/missing policy must not leave an old live policy running.
        case damage_mm:where(Sym) of
            Pid when is_pid(Pid)->catch damage_mm:quiesce(Pid);
            _->ok
        end,
        {error,invalid_configuration_or_worker_unavailable}
    end.
