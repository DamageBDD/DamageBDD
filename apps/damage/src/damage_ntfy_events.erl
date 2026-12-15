%% Small adapter layer for existing hooks. Never serialize execution/auth contexts.
-module(damage_ntfy_events).
-license("Apache-2.0").
-export([account/2,run/2,system/2,llm_health/2,check_llm/2,
    classify/1,health_message/4,run_message/1,bunker_rejected/1]).

account(Identity,Message) ->
    safe(fun() ->
        case account_topic(Identity) of
            undefined -> ok;
            T -> damage_ntfy:emit(T,account_message(Message),undefined)
        end
    end).
account_message(#{ntfy := Explicit}) when is_map(Explicit) ->
    Allowed = [message,title,priority,tags,click,icon,actions,markdown],
    Fields = lists:foldl(fun(K,A) ->
        B = atom_to_binary(K,utf8),
        case maps:find(B,Explicit) of
            {ok,V} -> A#{B => V};
            error -> case maps:find(K,Explicit) of {ok,V2} -> A#{B => V2}; error -> A end
        end
    end,#{},Allowed),
    maps:merge(#{<<"title">> => <<"DamageBDD account notification">>,
        <<"message">> => <<"There is an update to your DamageBDD account.">>},Fields);
account_message(_) ->
    #{title => <<"DamageBDD account notification">>,
      message => <<"There is an update to your DamageBDD account. Open DamageBDD for details.">>,
      priority => 3,tags => [<<"information_source">>,<<"damagebdd">>]}.

run(Config,Context) when is_list(Config),is_map(Context) ->
    safe(fun() ->
        Dry = proplists:get_value(dry_run,Config,false) =:= true orelse
            maps:get(dry_run,Context,false) =:= true,
        Identity = maps:get(public_key,Context,undefined),
        case {Dry,account_topic(Identity)} of
            {true,_} -> ok;
            {_,undefined} -> ok;
            {false,T} ->
                Hash = maps:get(report_hash,Context,undefined),
                Key = case Hash of B when is_binary(B),byte_size(B) > 0 -> {run,Identity,B}; _ -> undefined end,
                damage_ntfy:emit(T,run_message(Context),Key)
        end
    end);
run(_,_) -> ok.
run_message(C) ->
    Failed = not lists:member(maps:get(fail,C,none),[none,undefined,false,0]),
    Base = case Failed of
        true -> #{title => <<"DamageBDD verification failed">>,priority => 4,
            message => <<"A verification run failed. Open the report for details.">>,
            tags => [<<"x">>,<<"damagebdd">>,<<"verification">>]};
        false -> #{title => <<"DamageBDD verification passed">>,priority => 3,
            message => <<"A verification run passed. Open the report for details.">>,
            tags => [<<"white_check_mark">>,<<"damagebdd">>,<<"verification">>]}
    end,
    case report_url(maps:get(report_hash,C,undefined)) of
        undefined -> Base;
        URL -> Base#{click => URL,actions => [#{action => <<"view">>,label => <<"Open report">>,url => URL}]}
    end.
report_url(Hash) when is_binary(Hash) ->
    case re:run(Hash,<<"^[A-Za-z0-9]{16,128}$">>,[{capture,none}]) of
        match ->
            case application:get_env(damage,api_url) of
                {ok,URL} ->
                    B = to_binary(URL), Prefix = string:trim(B,trailing,"/"),
                    <<Prefix/binary,"/reports/",Hash/binary>>;
                _ -> undefined
            end;
        nomatch -> undefined
    end;
report_url(_) -> undefined.
account_topic(Identity) ->
    maps:get(to_binary(Identity),maps:get(account_topics,damage_ntfy_config:get()),undefined).

%% Static catalog: unknown events and arbitrary metadata are not forwarded.
system(Event,Meta) ->
    safe(fun() ->
        {Title,Text,Priority,Tag} = catalog(Event),
        Component = label(maps:get(component,Meta,<<"system">>)),
        Input = #{title => Title,message => <<Text/binary,"\nComponent: ",Component/binary>>,
            priority => Priority,tags => [Tag,<<"damagebdd">>,<<"system">>]},
        T = maps:get(system_topic,damage_ntfy_config:get()),
        damage_ntfy:emit(T,Input,{system,Event,Component})
    end).
bunker_rejected(Reason) when Reason =:= vault_sealed; Reason =:= vault_integrity_failed;
    Reason =:= vault_pubkey_mismatch ->
    system(vault_unavailable,#{component => nsecbunker});
bunker_rejected(_) -> ok.

catalog(notification_service_started) ->
    {<<"DamageBDD notifications started">>,<<"The node-local notification service has started.">>,3,<<"rocket">>};
catalog(supervisor_child_terminated) ->
    {<<"DamageBDD worker terminated">>,<<"A supervised worker terminated unexpectedly. Check server logs.">>,4,<<"warning">>};
catalog(schedule_failed) ->
    {<<"DamageBDD scheduled job failed">>,<<"A scheduled job failed. Check the job report.">>,4,<<"warning">>};
catalog(chain_unavailable) ->
    {<<"DamageBDD chain access unavailable">>,<<"A chain dependency is unavailable. Check node status.">>,4,<<"warning">>};
catalog(lightning_unavailable) ->
    {<<"DamageBDD Lightning unavailable">>,<<"The Lightning backend is unavailable. Check payment service status.">>,4,<<"warning">>};
catalog(invoice_credit_failed) ->
    {<<"DamageBDD invoice credit failed">>,<<"Invoice processing failed. Review the settlement logs before retrying.">>,5,<<"rotating_light">>};
catalog(vault_unavailable) ->
    {<<"DamageBDD vault unavailable">>,<<"A custody operation was blocked by the vault readiness check.">>,5,<<"lock">>}.

llm_health(ID,Result) -> safe(fun() -> damage_ntfy:health(llm,label(ID),classify(Result)) end).
%% Wrap an existing check without changing its return value or exception semantics.
check_llm(ID,Fun) when is_function(Fun,0) ->
    try Fun() of
        Result -> _ = llm_health(ID,Result), Result
    catch Class:Reason:Stack ->
        _ = llm_health(ID,{error,healthcheck_exception}), erlang:raise(Class,Reason,Stack)
    end.
classify(#{status := S}) -> classify(S);
classify(#{<<"status">> := S}) -> classify(S);
classify(#{healthy := B}) when is_boolean(B) -> classify(B);
classify(#{<<"healthy">> := B}) when is_boolean(B) -> classify(B);
classify({ok,R}) -> classify(R);
classify({error,_}) -> down;
classify(S) when S =:= ok; S =:= healthy; S =:= up; S =:= ready; S =:= true -> healthy;
classify(S) when S =:= error; S =:= down; S =:= unhealthy; S =:= failed; S =:= false -> down;
classify(degraded) -> degraded;
classify(<<"ok">>) -> healthy;
classify(<<"healthy">>) -> healthy;
classify(<<"up">>) -> healthy;
classify(<<"ready">>) -> healthy;
classify(<<"error">>) -> down;
classify(<<"down">>) -> down;
classify(<<"unhealthy">>) -> down;
classify(<<"failed">>) -> down;
classify(<<"degraded">>) -> degraded;
classify(_) -> unknown.

health_message(Category,ID0,Status,_Previous) ->
    ID = label(ID0),
    Name = case Category of llm -> <<"LLM">>; system -> <<"service">> end,
    {Suffix,Priority,Tag,Body} = case Status of
        healthy -> {<<"recovered">>,3,<<"white_check_mark">>,<<"Health check reports healthy again.">>};
        degraded -> {<<"degraded">>,4,<<"warning">>,<<"Health check reports degraded service.">>};
        down -> {<<"unavailable">>,4,<<"rotating_light">>,<<"Health check reports service unavailable.">>};
        unknown -> {<<"health unknown">>,4,<<"question">>,<<"The health check did not return a recognized status.">>}
    end,
    #{title => <<"DamageBDD ",Name/binary," ",Suffix/binary>>,
      message => <<ID/binary,": ",Body/binary>>,priority => Priority,
      tags => [Tag,<<"damagebdd">>,Name]}.
label(V) ->
    B = to_binary(V),
    case re:run(B,<<"^[A-Za-z0-9_.:-]{1,96}$">>,[{capture,none}]) of
        match -> B; nomatch -> <<"component">>
    end.
to_binary(B) when is_binary(B) -> B;
to_binary(A) when is_atom(A) -> atom_to_binary(A,utf8);
to_binary(L) when is_list(L) -> unicode:characters_to_binary(L);
to_binary(_) -> <<>>.
safe(Fun) ->
    try
        case damage_ntfy_config:enabled() of true -> Fun(); false -> ok end
    catch _:_ -> {error,notification_not_queued} end.
