%% Operator/persisted configuration is a tuple proplist, including nested values.
%% Maps are private runtime state and JSON transport, not Erlang config syntax.
-module(damage_ntfy_config).
-license("Apache-2.0").
-export([get/0, enabled/0, desired/0, defaults/0, from_term/1, to_proplist/1,
    validate/1, public/1, effective_public_url/1, change/2, valid_public_url/1, activate/1, deactivate/0]).
-compile({no_auto_import,[get/0]}).
-define(ACTIVE, {?MODULE, active}).

defaults() ->
    [{enabled, false}, {public_url, <<>>}, {cache_file, "data/ntfy/messages.dets"},
     {retention_seconds, 86400}, {max_messages, 2000},
     {max_subscribers, 256}, {max_subscribers_per_subject, 8},
     {max_topics_per_subscription, 32}, {max_pending_per_subscriber, 128},
     {max_queue, 512}, {keepalive_ms, 30000},
     {max_body_bytes, 16384}, {max_message_bytes, 4096},
     {system_topic, <<"damage-system">>}, {llm_topic, <<"damage-llm">>},
     {tokens, []}, {account_topics, []}, {account_publish, false},
     {rate_limiter, {throttle, check, [damage_api_rate]}},
     {event_cooldown_seconds, 300}, {max_event_keys, 2048},
     {health_failure_threshold, 2}, {health_recovery_threshold, 2},
     {monitor_interval_ms, 10000}, {startup_grace_ms, 60000},
     {watched_processes, [damage_schedule, identity_server, cln_ws_mgr]},
     {health_probes, []}, {supervisor_notifications, true}].

%% A stable generation prevents new ACLs being combined with an old broker.
%% Standalone broker tests keep using application env when no controller runs.
get() ->
    case persistent_term:get(?ACTIVE, undefined) of
        {Pid, C} when is_pid(Pid) ->
            case is_process_alive(Pid) of
                true -> C;
                %% Never combine a newly saved ACL with the old broker while
                %% rest_for_one is still shutting down a failed generation.
                false -> C#{enabled := false}
            end;
        _ -> desired()
    end.

desired() ->
    case from_term(application:get_env(damage, ntfy, [])) of
        {ok, C} -> C;
        {error, Why} -> error(Why)
    end.

enabled() -> maps:get(enabled, get()) =:= true.
activate(C) -> ok = validate(C), persistent_term:put(?ACTIVE, {self(), C}).
deactivate() ->
    case persistent_term:get(?ACTIVE, undefined) of
        {Pid, _} when Pid =:= self() -> persistent_term:erase(?ACTIVE), ok;
        _ -> ok
    end.

%% Read old map deployments for migration only. All new writes are proplists.
%% Reject duplicate keys instead of silently choosing conflicting credentials.
from_term(Raw) ->
    try
        D = maps:from_list(defaults()),
        M = maps:merge(D, object(Raw, maps:keys(D))),
        Tokens = [object(T, [sha256, subject, read, write, expires])
                  || T <- maps:get(tokens, M)],
        Probes = [object(P, [id, category, mfa, timeout_ms, interval_ms])
                  || P <- maps:get(health_probes, M)],
        Accounts = pairs(maps:get(account_topics, M)),
        C = M#{tokens := Tokens, health_probes := Probes, account_topics := Accounts},
        ok = validate(C),
        {ok, C}
    catch _:_ -> {error, invalid_ntfy_configuration} end.

object(Raw, Keys) ->
    M = pairs(Raw),
    true = lists:all(fun(K) -> lists:member(K, Keys) end, maps:keys(M)), M.
pairs(M) when is_map(M) -> M;
pairs(L) when is_list(L) ->
    true = lists:all(fun(E) -> is_tuple(E) andalso tuple_size(E) =:= 2 end, L),
    M = maps:from_list(L), true = map_size(M) =:= length(L), M.

to_proplist(Raw) ->
    {ok, C} = from_term(Raw),
    lists:sort([{K, config_value(K,V)} || {K,V} <- maps:to_list(C)]).
config_value(tokens, L) -> [lists:sort(maps:to_list(T)) || T <- L];
config_value(health_probes, L) -> [lists:sort(maps:to_list(P)) || P <- L];
config_value(account_topics, M) -> lists:sort(maps:to_list(M));
config_value(_, V) -> V.

%% MFAs and process names remain operator-only. The dashboard cannot create
%% atoms or execute arbitrary code through a health probe or a rate callback.
editable_keys() ->
    [enabled, public_url, cache_file, retention_seconds, max_messages,
     max_subscribers, max_subscribers_per_subject, max_topics_per_subscription,
     max_pending_per_subscriber, max_queue, keepalive_ms, max_body_bytes,
     max_message_bytes, system_topic, llm_topic, account_publish,
     event_cooldown_seconds, max_event_keys, health_failure_threshold,
     health_recovery_threshold, monitor_interval_ms, startup_grace_ms,
     supervisor_notifications, account_topics].

public(Raw) ->
    {ok, C} = from_term(Raw),
    Values = maps:from_list([{atom_to_binary(K,utf8), json_value(K,maps:get(K,C))}
                            || K <- editable_keys()]),
    Devices = [#{id => maps:get(sha256,T), subject => maps:get(subject,T),
        read => maps:get(read,T,[]), write => maps:get(write,T,[]),
        expires => maps:get(expires,T,0)} || T <- maps:get(tokens,C)],
    %% Preview contains hashes, never plaintext device tokens or probe args.
    Preview = [{K,config_value(K,maps:get(K,C))} || K <- editable_keys() ++ [tokens]],
    #{values => Values, devices => Devices,
      default_public_url => effective_public_url(#{public_url => <<>>}),
      effective_public_url => effective_public_url(C),
      operator_probe_count => length(maps:get(health_probes,C)),
      config_preview => unicode:characters_to_binary(io_lib:format("{ntfy, ~tp}.", [Preview]))}.
json_value(account_topics, M) ->
    [#{account => K, topic => V} || {K,V} <- lists:sort(maps:to_list(M))];
json_value(cache_file, memory) -> <<"memory">>;
json_value(cache_file, V) when is_list(V) -> unicode:characters_to_binary(V);
json_value(_, V) -> V.

%% Called *inside* the versioned Settings transaction, using its checked
%% effective snapshot, not a browser-supplied base or a stale app-env copy.
change(#{<<"action">> := Action} = J, Base) ->
    try
        {ok,C} = from_term(Base),
        {Next, Extra} = change0(Action,J,C),
        ok = validate(Next),
        {ok,to_proplist(Next),Extra}
    catch _:_ -> {error, invalid_ntfy_change} end;
change(_,_) -> {error, invalid_ntfy_change}.

change0(<<"save">>, J, C) ->
    exact(J,[<<"action">>,<<"changes">>]),
    Changes = maps:get(<<"changes">>,J), true = is_map(Changes),
    Keys = [{atom_to_binary(K,utf8),K} || K <- editable_keys()],
    Next = lists:foldl(fun({Name,V},Acc) ->
        {Name,K} = lists:keyfind(Name,1,Keys),
        Acc#{K := input(K,V)}
    end,C,maps:to_list(Changes)), {Next,#{}};
change0(<<"apply">>, J, C) -> exact(J,[<<"action">>]), {C,#{}};
change0(<<"create_device">>, J, C) ->
    exact(J,[<<"action">>,<<"subject">>,<<"read">>,<<"write">>,<<"expires">>]),
    #{token := Token, sha256 := Hash} = damage_ntfy_auth:new_token(),
    Reads = maps:get(<<"read">>,J), true = is_list(Reads) andalso Reads =/= [],
    Writes = maps:get(<<"write">>,J,[]),
    Reserved = [maps:get(system_topic,C),maps:get(llm_topic,C)],
    true = is_list(Writes),
    false = lists:any(fun(T) -> lists:member(T,Reserved) end,Writes),
    Exp = maps:get(<<"expires">>,J,0),
    true = is_integer(Exp) andalso (Exp =:= 0 orelse Exp > erlang:system_time(second)),
    T = #{sha256 => Hash, subject => maps:get(<<"subject">>,J),
          read => Reads, write => Writes, expires => Exp},
    {C#{tokens := maps:get(tokens,C) ++ [T]},#{device_token => Token,device_id => Hash}};
change0(<<"revoke_device">>, J, C) ->
    exact(J,[<<"action">>,<<"id">>]),
    ID = maps:get(<<"id">>,J), true = is_binary(ID),
    Old = maps:get(tokens,C), New = [T || T <- Old, maps:get(sha256,T) =/= ID],
    true = length(New) =:= length(Old)-1,
    {C#{tokens := New},#{}}.

exact(M,Allowed) ->
    true = lists:all(fun(K) -> lists:member(K,Allowed) end,maps:keys(M)), ok.
input(cache_file, <<"memory">>) -> memory;
input(cache_file, B) when is_binary(B), byte_size(B)>0, byte_size(B)=<512 ->
    L = unicode:characters_to_list(B), true = is_list(L),
    false = lists:member(0,L), L;
input(account_topics, Rows) when is_list(Rows),length(Rows)=<10000 ->
    Pairs = [begin
        exact(Row,[<<"account">>,<<"topic">>]),
        {maps:get(<<"account">>,Row),maps:get(<<"topic">>,Row)}
    end || Row <- Rows], pairs(Pairs);
input(_, V) -> V.

%% Keep the empty override in durable configuration. Resolve the inherited
%% URL only for presentation, so saving a device never freezes the node URL.
effective_public_url(C) ->
    case maps:get(public_url,C,<<>>) of
        <<>> ->
            try
                {ok, Api} = application:get_env(damage,api_url),
                Base = string:trim(unicode:characters_to_binary(Api),trailing,"/"),
                URL = <<Base/binary,"/ntfy">>,
                true = valid_public_url(URL),
                URL
            catch _:_ -> <<>> end;
        URL -> URL
    end.

valid_public_url(<<>>) -> true;
valid_public_url(B) when is_binary(B),byte_size(B)=<512 ->
    try
        #{scheme := Scheme,host := Host,path := <<"/ntfy">>} = P = uri_string:parse(B),
        true = byte_size(Host)>0,
        false = lists:any(fun(K) -> maps:is_key(K,P) end,[userinfo,query,fragment]),
        true = Scheme =:= <<"https">> orelse
            (Scheme =:= <<"http">> andalso lists:member(Host,[<<"localhost">>,<<"127.0.0.1">>,<<"::1">>])),
        Port = maps:get(port,P,443), true = is_integer(Port) andalso Port>0 andalso Port=<65535,
        true = lists:all(fun(Ch) -> Ch>32 andalso Ch<127 andalso Ch=/=$\\ end,binary_to_list(B)),
        true
    catch _:_ -> false end;
valid_public_url(_) -> false.

validate(L) when is_list(L) ->
    case from_term(L) of {ok,_} -> ok; Error -> Error end;
validate(C) ->
    try
        true = is_boolean(maps:get(enabled, C)),
        true = valid_public_url(maps:get(public_url, C, <<>>)),
        File = maps:get(cache_file,C),
        true = File =:= memory orelse valid_text(File,512),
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
            true = is_binary(K) andalso valid_text(K,512),
            true = damage_ntfy_protocol:valid_topic(T),
            false = lists:member(T, [maps:get(system_topic,C),maps:get(llm_topic,C)])
        end, maps:to_list(AT)),
        Ts = maps:get(tokens,C), true = is_list(Ts) andalso length(Ts) =< 1024,
        lists:foreach(fun token/1, Ts),
        Hashes = [maps:get(sha256,T) || T <- Ts],
        true = length(Hashes) =:= length(lists:usort(Hashes)),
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
    true = is_binary(S) andalso valid_text(S,128),
    lists:foreach(fun(K) ->
        L = maps:get(K,T,[]), true = is_list(L) andalso length(L) =< 64,
        true = lists:all(fun damage_ntfy_protocol:valid_topic/1,L)
    end,[read,write]),
    E = maps:get(expires,T,0), true = is_integer(E) andalso E >= 0.

probe(#{id := ID, mfa := {M,F,A}} = P) ->
    true = is_binary(ID) andalso valid_text(ID,128),
    true = is_atom(M) andalso is_atom(F) andalso is_list(A),
    true = lists:member(maps:get(category,P,llm),[llm,system]),
    T = maps:get(timeout_ms,P,5000), true = is_integer(T) andalso T >= 100 andalso T =< 30000,
    I = maps:get(interval_ms,P,60000), true = is_integer(I) andalso I >= 1000 andalso I =< 3600000.

valid_text(V,Max) ->
    try
        B = unicode:characters_to_binary(V),
        true = is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)=<Max,
        Chars = unicode:characters_to_list(B),
        lists:all(fun(C) -> C >= 32 andalso C =/= 127 end,Chars)
    catch _:_ -> false end.
