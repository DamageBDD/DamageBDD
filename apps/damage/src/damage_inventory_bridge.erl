%% Native Erlang/OTP inventory service. No port program and no Node runtime.
%% One serial writer, with a durable per-account action/budget record.
-module(damage_inventory_bridge).
-license("Apache-2.0").
-behaviour(gen_server).
-export([start_link/0,ensure_started/0,request/3,retry_worker/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,
         code_change/3,format_status/1]).
-import(damage_inventory_util,[need/2,g/2]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
ensure_started() ->
    case {application:get_env(damage,inventory_enabled,false),
          application:get_env(damage,inventory_writer_node,undefined)} of
        {true,N} when N =:= node() -> start_child();
        _ -> {error,disabled_or_not_writer}
    end.
start_child() ->
    case whereis(?MODULE) of
        P when is_pid(P) -> ok;
        undefined ->
            Spec = #{id => ?MODULE,start => {?MODULE,start_link,[]},restart => permanent,
                     shutdown => 30000,type => worker,modules => [?MODULE]},
            case catch supervisor:start_child(damage_sup,Spec) of
                {ok,_} -> ok; {ok,_,_} -> ok; {error,{already_started,_}} -> ok;
                _ -> {error,inventory_unavailable}
            end
    end.
request(Owner,Operation,Body) when is_binary(Owner),is_binary(Operation),is_map(Body) ->
    case ensure_started() of
        ok ->
            case process_info(whereis(?MODULE),message_queue_len) of
                {message_queue_len,N} when N < 16 ->
                    try gen_server:call(?MODULE,{request,Owner,Operation,Body},180000)
                    catch _:_ -> {error,execution_state_unknown} end;
                _ -> {error,inventory_busy}
            end;
        Error -> Error
    end.
retry_worker() -> {error,native_controller_has_no_external_worker}.

init([]) ->
    process_flag(trap_exit,true),process_flag(sensitive,true),
    need(application:get_env(damage,inventory_enabled,false) =:= true,inventory_disabled),
    need(application:get_env(damage,inventory_writer_node,undefined) =:= node(),not_inventory_writer),
    %% Never silently start a new financial journal over a previous SQLite setup.
    need(application:get_env(damage,inventory_native_fresh_start,false) =:= true,native_journal_review_required),
    need(application:get_env(damage,inventory_database) =:= undefined,legacy_inventory_configuration_present),
    {ok,Journal} = application:get_env(damage,inventory_journal),
    {ok,Key} = application:get_env(damage,inventory_key_file),
    {ok,ConfigFile} = application:get_env(damage,inventory_config_file),
    {ok,Raw} = file:read_file(ConfigFile),
    need(byte_size(Raw) =< 2000000,invalid_operator_config),
    Config = damage_inventory_policy:validate_config(jsx:decode(Raw,[return_maps])),
    {module,damage_inventory_controller} = code:ensure_loaded(damage_inventory_controller),
    Store = damage_inventory_store:open(to_list(Journal),to_list(Key)),
    try
        Accounts = maps:map(fun(Owner,A) ->
            Recovered = damage_inventory_controller:recover(A),
            damage_inventory_store:put(Store,Owner,Recovered),Recovered
        end,damage_inventory_store:all(Store)),
        Timer = erlang:send_after(1000,self(),poll),
        {ok,#{store => Store,config => Config,accounts => Accounts,last_poll => #{},timer => Timer}}
    catch C:R:S -> damage_inventory_store:close(Store),erlang:raise(C,R,S) end.

handle_call({request,Owner,Op,Input},_From,S) ->
    try
        _ = damage_inventory_util:owner(Owner),
        Accounts = maps:get(accounts,S),Config = maps:get(config,S),
        need(maps:is_key(Owner,Accounts) orelse map_size(Accounts) < g(maxAccounts,Config),account_capacity),
        A = maps:get(Owner,Accounts,damage_inventory_controller:new_account(Owner)),
        {Result,A1} = damage_inventory_controller:command(Op,Input,A,S),
        ok = damage_inventory_store:put(maps:get(store,S),Owner,A1),
        {reply,{ok,#{<<"ok">> => true,<<"result">> => Result}},S#{accounts := Accounts#{Owner => A1}}}
    catch
        throw:{inventory,Code} -> failure(Code,S);
        error:_ -> failure(inventory_operation_failed,S)
        %% exit: journal failures deliberately terminate the writer. No rollback.
    end;
handle_call(_,_,S) -> {reply,{error,bad_call},S}.
failure(Code,S) ->
    %% A pre-submit checkpoint may already be durable. Never return to old state.
    Accounts = damage_inventory_store:all(maps:get(store,S)),
    {reply,{ok,#{<<"ok">> => false,<<"error">> => atom_to_binary(Code,utf8)}},S#{accounts := Accounts}}.
handle_cast(_,S) -> {noreply,S}.
handle_info(poll,S) ->
    %% A single timer, no overlapping poll rounds; due owners selected fairly.
    Now = erlang:monotonic_time(millisecond),Last = maps:get(last_poll,S),
    Period = g(pollMs,maps:get(config,S)),
    Candidates = [{maps:get(O,Last,Now-Period),O} || {O,A} <- maps:to_list(maps:get(accounts,S)),
                   maps:get(credentials,A) =/= null,Now-maps:get(O,Last,Now-Period) >= Period],
    S1 = case lists:sort(Candidates) of
        [] -> S;
        [{_,Owner}|_] -> poll_account(Owner,S#{last_poll := Last#{Owner => Now}})
    end,
    Timer = erlang:send_after(1000,self(),poll),{noreply,S1#{timer := Timer}};
handle_info(_,S) -> {noreply,S}.
poll_account(Owner,S) ->
    Accounts = maps:get(accounts,S),A = maps:get(Owner,Accounts),
    try damage_inventory_controller:tick(A,S) of
        A1 -> ok = damage_inventory_store:put(maps:get(store,S),Owner,A1),S#{accounts := Accounts#{Owner => A1}}
    catch
        throw:{inventory,Code} -> poll_failure(Owner,Code,S);
        error:_ -> poll_failure(Owner,inventory_poll_failed,S)
    end.
poll_failure(Owner,Code,S) ->
    Accounts = damage_inventory_store:all(maps:get(store,S)),
    A = maps:get(Owner,Accounts),
    Entry = #{ts => damage_inventory_util:ms(),event => poll_blocked,code => atom_to_binary(Code,utf8)},
    A1 = A#{audit := lists:sublist([Entry|maps:get(audit,A)],100)},
    ok = damage_inventory_store:put(maps:get(store,S),Owner,A1),
    S#{accounts := Accounts#{Owner := A1}}.
terminate(_,S) ->
    case maps:find(timer,S) of {ok,T}->erlang:cancel_timer(T);error->ok end,
    case maps:find(store,S) of {ok,Store}->damage_inventory_store:close(Store);error->ok end,ok.
code_change(_,S,_) -> {ok,S}.
format_status(Status) ->
    maps:map(fun(log,_) -> [];
                (state,_) -> redacted;
                (message,_) -> redacted;
                (reason,_) -> redacted;
                (_,V) -> V
             end,Status).
to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.
