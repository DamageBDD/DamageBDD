%% Node-local ntfy configuration. Secrets are not stored in messages.
-module(damage_ntfy_config).
-license("Apache-2.0").
-export([get/0, enabled/0, validate/1]).
-compile({no_auto_import,[get/0]}).

get() ->
    Defaults = #{enabled => false, cache_file => "data/ntfy/messages.dets",
        retention_seconds => 86400, max_messages => 2000,
        max_subscribers => 256, max_subscribers_per_subject => 8,
        max_topics_per_subscription => 32, max_pending_per_subscriber => 128,
        max_queue => 512, keepalive_ms => 30000,
        max_body_bytes => 16384, max_message_bytes => 4096,
        system_topic => <<"damage-system">>, llm_topic => <<"damage-llm">>,
        tokens => [], account_topics => #{}, account_publish => false,
        rate_limiter => {throttle, check, [damage_api_rate]},
        event_cooldown_seconds => 300, max_event_keys => 2048,
        health_failure_threshold => 2, health_recovery_threshold => 2,
        monitor_interval_ms => 10000, startup_grace_ms => 60000,
        watched_processes => [damage_schedule, identity_server, cln_ws_mgr],
        health_probes => [], supervisor_notifications => true},
    maps:merge(Defaults, application:get_env(damage, ntfy, #{})).

enabled() -> maps:get(enabled, get()) =:= true.

validate(C) ->
    try
        true = is_boolean(maps:get(enabled, C)),
        File = maps:get(cache_file,C),
        true = File =:= memory orelse is_binary(File) orelse is_list(File),
        true = is_boolean(maps:get(account_publish, C)),
        true = is_boolean(maps:get(supervisor_notifications, C)),
        lists:foreach(fun({K, Min, Max}) ->
            V = maps:get(K, C), true = is_integer(V) andalso V >= Min andalso V =< Max
        end, [{retention_seconds,1,2592000}, {max_messages,1,10000},
            {max_subscribers,1,10000}, {max_subscribers_per_subject,1,100},
            {max_topics_per_subscription,1,64}, {max_pending_per_subscriber,1,1024},
            {max_queue,1,10000}, {keepalive_ms,1000,60000},
            {max_body_bytes,1024,65536},
            {max_message_bytes,1,8192}, {event_cooldown_seconds,0,86400},
            {max_event_keys,1,10000}, {health_failure_threshold,1,100},
            {health_recovery_threshold,1,100}, {monitor_interval_ms,1000,3600000},
            {startup_grace_ms,0,3600000}]),
        true = damage_ntfy_protocol:valid_topic(maps:get(system_topic,C)),
        true = damage_ntfy_protocol:valid_topic(maps:get(llm_topic,C)),
        true = maps:get(system_topic,C) =/= maps:get(llm_topic,C),
        AT = maps:get(account_topics,C), true = is_map(AT),
        true = map_size(AT) =< 10000,
        lists:foreach(fun({K,T}) ->
            true = is_binary(K) andalso byte_size(K) > 0,
            true = damage_ntfy_protocol:valid_topic(T),
            false = lists:member(T, [maps:get(system_topic,C),maps:get(llm_topic,C)])
        end, maps:to_list(AT)),
        Ts = maps:get(tokens,C), true = is_list(Ts) andalso length(Ts) =< 1024,
        lists:foreach(fun token/1, Ts),
        {RM,RF,RA} = maps:get(rate_limiter,C),
        true = is_atom(RM) andalso is_atom(RF) andalso is_list(RA),
        Ps = maps:get(health_probes,C), true = is_list(Ps) andalso length(Ps) =< 32,
        lists:foreach(fun probe/1, Ps),
        IDs = [maps:get(id,P) || P <- Ps],
        true = length(IDs) =:= length(lists:usort(IDs)),
        Ws = maps:get(watched_processes,C),
        true = is_list(Ws) andalso length(Ws) =< 128,
        true = lists:all(fun is_atom/1, Ws),
        ok
    catch _:_ -> {error, invalid_ntfy_configuration} end.

token(#{sha256 := H, subject := S} = T) ->
    true = is_binary(H) andalso byte_size(H) =:= 64,
    match = re:run(H, <<"^[0-9a-f]{64}$">>, [{capture,none}]),
    true = is_binary(S) andalso byte_size(S) > 0 andalso byte_size(S) =< 128,
    lists:foreach(fun(K) ->
        L = maps:get(K,T,[]), true = is_list(L) andalso length(L) =< 64,
        true = lists:all(fun damage_ntfy_protocol:valid_topic/1,L)
    end,[read,write]),
    E = maps:get(expires,T,0), true = is_integer(E) andalso E >= 0.

probe(#{id := ID, mfa := {M,F,A}} = P) ->
    true = is_binary(ID) andalso byte_size(ID) > 0 andalso byte_size(ID) =< 128,
    true = is_atom(M) andalso is_atom(F) andalso is_list(A),
    true = lists:member(maps:get(category,P,llm),[llm,system]),
    T = maps:get(timeout_ms,P,5000), true = is_integer(T) andalso T >= 100 andalso T =< 30000,
    I = maps:get(interval_ms,P,60000), true = is_integer(I) andalso I >= 1000 andalso I =< 3600000.
