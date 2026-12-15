%% Supervised, node-local ntfy broker. Persist-before-ack/fanout; bounded admission.
%% Multi-node deployments must pin clients and publishers to the same node.
-module(damage_ntfy).
-license("Apache-2.0").
-behaviour(gen_server).
-export([start_link/0,publish/2,publish/3,subscribe/3,subscribe/4,unsubscribe/1,ack/1,
    emit/3,health/3,status/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
-define(ADMISSION,damage_ntfy_admission).
-define(STORE,damage_ntfy_messages).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
publish(Topic,Input) -> request({publish,Topic,Input}).
%% HTTP requests pin the broker before authentication. A delayed request cannot
%% carry authority from a previous configuration into its replacement broker.
publish(Topic,Input,Broker) when is_pid(Broker) -> request(Broker,{publish,Topic,Input});
publish(_,_,_) -> {error,unavailable}.
subscribe(Topics,Options,Subject) -> request({subscribe,self(),Topics,Options,Subject}).
subscribe(Topics,Options,Subject,Broker) when is_pid(Broker) ->
    request(Broker,{subscribe,self(),Topics,Options,Subject});
subscribe(_,_,_,_) -> {error,unavailable}.
status() -> request(status).
unsubscribe(undefined) -> ok;
unsubscribe(Ref) -> gen_server:cast(?MODULE,{unsubscribe,self(),Ref}).
ack(Ref) -> gen_server:cast(?MODULE,{ack,self(),Ref}).
emit(Topic,Input,DedupeKey) -> enqueue({emit,Topic,Input,DedupeKey}).
health(Category,ID,Status) -> enqueue({health,Category,ID,Status}).

request(Op) -> request(any,Op).
request(Expected,Op) ->
    case reserve() of
        {ok,Pid,Lease} when Expected =:= any; Expected =:= Pid ->
            try gen_server:call(Pid,{request,Lease,Op},15000)
            catch exit:_ -> {error,unavailable} end;
        {ok,_,Lease} ->
            try release(Lease) catch _:_ -> ok end,
            {error,unavailable};
        Error -> Error
    end.
enqueue(Job) ->
    case reserve() of
        {ok,Pid,Lease} -> gen_server:cast(Pid,{admitted,Lease,Job}), ok;
        Error -> Error
    end.
%% Fixed ETS slots avoid a leaked semaphore count when a caller dies between
%% admission and send. Only the broker sweeps expired leases; waiting callers
%% cannot continually recycle slots while a blocked broker's mailbox grows.
reserve() ->
    try
        case damage_ntfy_config:enabled() of
            false -> {error,disabled};
            true ->
                [{server,Pid,Limit}] = ets:lookup(?ADMISSION,server),
                Start = erlang:unique_integer([positive]) rem Limit,
                claim(Pid,Start,Limit,Limit,erlang:monotonic_time(millisecond)+10000)
        end
    catch _:_ -> {error,unavailable} end.
claim(_Pid,_Slot,_Limit,0,_Deadline) ->
    _ = ets:update_counter(?ADMISSION,rejected,{2,1}), {error,overloaded};
claim(Pid,Slot,Limit,Left,Deadline) ->
    Lease = {{slot,Slot},make_ref(),Deadline},
    case ets:insert_new(?ADMISSION,Lease) of
        true -> {ok,Pid,Lease};
        false -> claim(Pid,(Slot+1) rem Limit,Limit,Left-1,Deadline)
    end.
release(Lease = {{slot,_},_Ticket,Deadline}) ->
    Deleted = ets:select_delete(?ADMISSION,[{Lease,[],[true]}]),
    Deleted =:= 1 andalso erlang:monotonic_time(millisecond) =< Deadline.

init([]) ->
    process_flag(trap_exit,true),
    C = damage_ntfy_config:get(),
    case damage_ntfy_config:validate(C) of
        {error,R} -> {stop,R};
        ok ->
            Cache = ets:new(?MODULE,[ordered_set,private]),
            case open_store(maps:get(cache_file,C),Cache) of
                {ok,DB,Seq} ->
                    _ = ets:new(?ADMISSION,[named_table,public,set,{write_concurrency,true}]),
                    true = ets:insert(?ADMISSION,[{rejected,0},{server,self(),maps:get(max_queue,C)}]),
                    Timer = erlang:send_after(60000,self(),expire),
                    Sweep = erlang:send_after(1000,self(),admission_sweep),
                    S = #{c => C,cache => Cache,db => DB,seq => Seq,subs => #{},
                        monitors => #{},dedupe => #{},health => #{},store_ok => true,timer => Timer,sweep => Sweep},
                    {ok,prune(S)};
                {error,R} -> {stop,{ntfy_cache_open_failed,R}}
            end
    end.

open_store(memory,_Cache) -> {ok,memory,0};
open_store(Path0,Cache) ->
    Path = case Path0 of B when is_binary(B) -> binary_to_list(B); L -> L end,
    case filelib:ensure_dir(Path) of
        ok ->
            case dets:open_file(?STORE,[{file,Path},{type,set},{repair,false}]) of
                {ok,DB} ->
                    try
                        ok = file:change_mode(Path,8#600),
                        Seq = dets:foldl(fun
                            ({N,#{id := ID,time := T,topic := Topic,event := <<"message">>}=E},Max)
                                when is_integer(N),N > 0,is_binary(ID),byte_size(ID) =:= 12,is_integer(T) ->
                                true = damage_ntfy_protocol:valid_topic(Topic),
                                _ = jsx:encode(E), true = ets:insert(Cache,{N,E}), max(N,Max);
                            (_,_) -> error(invalid_cache_record)
                        end,0,DB),
                        {ok,DB,Seq}
                    catch _:_ -> _ = dets:close(DB), {error,invalid_cache_records} end;
                {error,R} -> {error,R}
            end;
        {error,R} -> {error,R}
    end.

handle_call({request,Lease,Op},From,S) ->
    case release(Lease) of
        false -> {reply,{error,overloaded},S};
        true -> call(Op,From,S)
    end;
handle_call(_,_,S) -> {reply,{error,bad_call},S}.

call(status,_,S) ->
    {reply,#{ready => maps:get(store_ok,S),messages => ets:info(maps:get(cache,S),size),
        subscribers => map_size(maps:get(subs,S)),
        queued => max(0,ets:info(?ADMISSION,size)-2),
        queue_rejections => ets:lookup_element(?ADMISSION,rejected,2)},S};
call({publish,T,Input},_,S) ->
    {Reply,S1} = publish_message(T,Input,S), {reply,Reply,S1};
call({subscribe,Pid,Topics,Opts,Subject},{Pid,_},S) ->
    C = maps:get(c,S), Subs = maps:get(subs,S),
    Valid = is_binary(Subject) andalso Topics =/= [] andalso
        length(Topics) =< maps:get(max_topics_per_subscription,C) andalso
        lists:all(fun damage_ntfy_protocol:valid_topic/1,Topics),
    case Valid andalso maps:get(store_ok,S) of
        false -> {reply,{error,unavailable},S};
        true ->
            Replay = damage_ntfy_protocol:select(rows(S),Topics,maps:get(since,Opts),
                maps:get(filter,Opts),erlang:system_time(second),maps:get(retention_seconds,C)),
            case maps:get(poll,Opts,false) of
                true -> {reply,{ok,undefined,Replay,self()},S};
                false ->
                    Same = length([ok || #{subject := X} <- maps:values(Subs), X =:= Subject]),
                    case map_size(Subs) < maps:get(max_subscribers,C) andalso
                        Same < maps:get(max_subscribers_per_subject,C) of
                        false -> {reply,{error,too_many_subscribers},S};
                        true ->
                            Ref = make_ref(), Mon = erlang:monitor(process,Pid),
                            Sub = #{pid => Pid,topics => Topics,filter => maps:get(filter,Opts),
                                subject => Subject,monitor => Mon,pending => 0},
                            Mons = maps:get(monitors,S),
                            {reply,{ok,Ref,Replay,self()},S#{subs := Subs#{Ref => Sub},
                                monitors := Mons#{Mon => Ref}}}
                    end
            end
    end;
call(_,_,S) -> {reply,{error,bad_call},S}.

handle_cast({admitted,Lease,Job},S) ->
    case release(Lease) of
        false -> {noreply,S};
        true ->
            %% Hooks cannot crash delivery through malformed data.
            try process_job(Job,S) of S1 -> {noreply,S1}
            catch _:_ -> {noreply,S} end
    end;
handle_cast({ack,Pid,Ref},#{subs := Subs}=S) ->
    case maps:get(Ref,Subs,undefined) of
        #{pid := Pid,pending := N}=Sub ->
            {noreply,S#{subs := Subs#{Ref := Sub#{pending := max(0,N-1)}}}};
        _ -> {noreply,S}
    end;
handle_cast({unsubscribe,Pid,Ref},#{subs := Subs}=S) ->
    case maps:get(Ref,Subs,undefined) of
        #{pid := Pid} -> {noreply,remove_sub(Ref,S)};
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.

process_job({emit,T,Input,Key},S) ->
    Now = erlang:monotonic_time(second), C = maps:get(c,S), D = maps:get(dedupe,S),
    Last = maps:get(Key,D,undefined),
    Suppress = Key =/= undefined andalso Last =/= undefined andalso
        Now-maps:get(at,Last) < maps:get(event_cooldown_seconds,C),
    case Suppress of
        true -> S;
        false ->
            case publish_message(T,Input,S) of
                {{ok,_},S1} when Key =/= undefined ->
                    S1#{dedupe := bounded_put(Key,#{at => Now},D,maps:get(max_event_keys,C))};
                {_,S1} -> S1
            end
    end;
process_job({health,Category,ID,Status},S) when
    (Category =:= llm orelse Category =:= system),is_binary(ID),byte_size(ID) > 0,
    byte_size(ID) =< 128,(Status =:= healthy orelse Status =:= degraded orelse Status =:= down orelse Status =:= unknown) ->
    C = maps:get(c,S), H = maps:get(health,S), Key = {Category,ID},
    Old = maps:get(Key,H,#{candidate => undefined,count => 0,emitted => undefined}),
    Count = case maps:get(candidate,Old) of Status -> maps:get(count,Old)+1; _ -> 1 end,
    Prev = maps:get(emitted,Old),
    Threshold = case Status of healthy -> maps:get(health_recovery_threshold,C);
        _ -> maps:get(health_failure_threshold,C) end,
    Ready = Count >= Threshold,
    Change = Ready andalso Prev =/= Status,
    Entry0 = Old#{candidate => Status,count => min(Count,1000),at => erlang:monotonic_time(second)},
    {Entry,S1} = case {Change,Prev,Status} of
        {true,undefined,healthy} -> {Entry0#{emitted => healthy},S};
        {true,_,_} ->
            T = case Category of llm -> maps:get(llm_topic,C); system -> maps:get(system_topic,C) end,
            Input = damage_ntfy_events:health_message(Category,ID,Status,Prev),
            case publish_message(T,Input,S) of
                {{ok,_},Next} -> {Entry0#{emitted => Status},Next};
                {_,Next} -> {Entry0,Next}
            end;
        _ -> {Entry0,S}
    end,
    S1#{health := bounded_put(Key,Entry,H,maps:get(max_event_keys,C))};
process_job(_,S) -> S.

publish_message(_,_,#{store_ok := false}=S) -> {{error,storage_unavailable},S};
publish_message(T,Input,S) ->
    case damage_ntfy_protocol:message(T,Input,maps:get(c,S)) of
        {error,_}=Error -> {Error,S};
        {ok,Fields,Cache} ->
            ID = unique_id(S), N = maps:get(seq,S)+1,
            E = Fields#{id => ID,time => erlang:system_time(second)},
            case persist(N,E,Cache,S) of
                {ok,S1} -> {{ok,E},fanout(E,S1#{seq := N})};
                {error,S1} -> {{error,storage_unavailable},S1#{store_ok := false}}
            end
    end.
unique_id(S) ->
    ID = damage_ntfy_protocol:id(),
    case lists:any(fun({_,E}) -> maps:get(id,E) =:= ID end,rows(S)) of
        true -> unique_id(S); false -> ID
    end.
rows(S) -> lists:keysort(1,ets:tab2list(maps:get(cache,S))).

persist(_N,_E,false,S) -> {ok,S};
persist(N,E,true,S) ->
    C = maps:get(c,S), DB = maps:get(db,S), Tab = maps:get(cache,S),
    Candidates = rows(S) ++ [{N,E}],
    Now = erlang:system_time(second), TTL = maps:get(retention_seconds,C),
    Fresh = [{I,V} || {I,V} <- Candidates,maps:get(time,V) > Now-TTL],
    Keep = lists:nthtail(max(0,length(Fresh)-maps:get(max_messages,C)),Fresh),
    KeptKeys = maps:from_list([{I,true} || {I,_} <- Keep]),
    Drop = [I || {I,_} <- Candidates,not maps:is_key(I,KeptKeys)],
    case store(DB,{N,E},Drop) of
        ok ->
            true = ets:insert(Tab,{N,E}),
            lists:foreach(fun(I) -> ets:delete(Tab,I) end,Drop), {ok,S};
        _ -> {error,S}
    end.
store(memory,_Row,_Drop) -> ok;
store(DB,Row,Drop) ->
    try
        ok = dets:insert(DB,Row),
        lists:foreach(fun(I) -> ok = dets:delete(DB,I) end,Drop),
        ok = dets:sync(DB), ok
    catch _:_ -> {error,storage_failure} end.

prune(#{store_ok := false}=S) -> S;
prune(S) ->
    C = maps:get(c,S), Now = erlang:system_time(second),
    Rows = rows(S), Fresh = [{I,E} || {I,E} <- Rows,
        maps:get(time,E) > Now-maps:get(retention_seconds,C)],
    Keep = lists:nthtail(max(0,length(Fresh)-maps:get(max_messages,C)),Fresh),
    Keys = maps:from_list([{I,true} || {I,_} <- Keep]),
    Drop = [I || {I,_} <- Rows,not maps:is_key(I,Keys)],
    try
        DB = maps:get(db,S),
        case DB of memory -> ok; _ ->
            lists:foreach(fun(I) -> ok = dets:delete(DB,I) end,Drop),
            case Drop of [] -> ok; _ -> ok = dets:sync(DB) end
        end,
        lists:foreach(fun(I) -> ets:delete(maps:get(cache,S),I) end,Drop), S
    catch _:_ -> S#{store_ok := false} end.

fanout(E,S) ->
    Max = maps:get(max_pending_per_subscriber,maps:get(c,S)),
    lists:foldl(fun({Ref,Sub},Acc) ->
        Match = lists:member(maps:get(topic,E),maps:get(topics,Sub)) andalso
            damage_ntfy_protocol:matches(E,maps:get(filter,Sub)),
        case Match of
            false -> Acc;
            true ->
                Pid = maps:get(pid,Sub), N = maps:get(pending,Sub),
                case N >= Max of
                    true -> Pid ! {ntfy_close,Ref,slow_consumer}, remove_sub(Ref,Acc);
                    false ->
                        Pid ! {ntfy_message,Ref,E}, Subs = maps:get(subs,Acc),
                        Acc#{subs := Subs#{Ref := Sub#{pending := N+1}}}
                end
        end
    end,S,maps:to_list(maps:get(subs,S))).
remove_sub(Ref,#{subs := Subs,monitors := Mons}=S) ->
    case maps:take(Ref,Subs) of
        error -> S;
        {#{monitor := Mon},Rest} ->
            erlang:demonitor(Mon,[flush]),
            S#{subs := Rest,monitors := maps:remove(Mon,Mons)}
    end.
bounded_put(Key,V,M,Max) ->
    case maps:is_key(Key,M) orelse map_size(M) < Max of
        true -> M#{Key => V};
        false ->
            [{_,OldKey}|_] = lists:sort([{maps:get(at,X),K} || {K,X} <- maps:to_list(M)]),
            (maps:remove(OldKey,M))#{Key => V}
    end.
handle_info({'DOWN',Mon,process,_,_},#{monitors := Mons}=S) ->
    case maps:get(Mon,Mons,undefined) of
        undefined -> {noreply,S}; Ref -> {noreply,remove_sub(Ref,S)}
    end;
handle_info(admission_sweep,S) ->
    Now = erlang:monotonic_time(millisecond),
    _ = ets:select_delete(?ADMISSION,[{{{slot,'_'},'_','$1'},[{'<','$1',Now}],[true]}]),
    T = erlang:send_after(1000,self(),admission_sweep),
    {noreply,S#{sweep := T}};
handle_info(expire,S) ->
    Timer = erlang:send_after(60000,self(),expire),
    {noreply,(prune(S))#{timer := Timer}};
handle_info(_,S) -> {noreply,S}.
terminate(_,S) ->
    _ = erlang:cancel_timer(maps:get(timer,S)),
    _ = erlang:cancel_timer(maps:get(sweep,S)),
    case maps:get(db,S) of memory -> ok; DB -> _ = dets:close(DB), ok end.
code_change(_,S,_) -> {ok,S}.
