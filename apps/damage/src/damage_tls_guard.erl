%% One supervised assessment per node, plus a durable cross-VM filesystem lease.
-module(damage_tls_guard).
-behaviour(gen_server).
-license("Apache-2.0").
-export([start_link/0, run/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-define(DEADLINE_MS, 60000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
run(Target, Settings) -> gen_server:call(?MODULE, {run, Target, Settings}, infinity).
init([]) -> process_flag(trap_exit, true), {ok, #{active => undefined}}.

handle_call({run, _, _}, _From, #{active := Active} = State) when Active =/= undefined ->
    {reply, {error, tls_assessment_busy}, State};
handle_call({run, Target, Settings}, {Caller, _} = From, State) ->
    case damage_tls_budget:acquire(proplists:get_value(lock_dir, Settings)) of
        {error, _} = Error -> {reply, Error, State};
        {ok, Lease} ->
            Guard = self(), Ref = make_ref(),
            {Worker, Mon} = spawn_opt(fun() ->
                %% Linked to guard: a guard crash cannot leave a scanning worker.
                Result = try damage_tls_posture:collect(Target, Settings, Lease)
                         catch _:_ -> {error, tls_collector_local_error} end,
                Guard ! {assessment_result, Ref, Result}
            end, [link, monitor]),
            CallerMon = erlang:monitor(process, Caller),
            Timer = erlang:send_after(?DEADLINE_MS, self(), {deadline, Ref}),
            {noreply, State#{active => #{ref => Ref, worker => Worker, mon => Mon,
                caller_mon => CallerMon, from => From, timer => Timer, lease => Lease,
                result => {error, tls_collector_worker_exited}}}}
    end;
handle_call(_, _, State) -> {reply, {error, unsupported_call}, State}.
handle_cast(_, State) -> {noreply, State}.

handle_info({assessment_result, Ref, Result}, #{active := #{ref := Ref} = A} = State) ->
    %% Do not release admission until the worker's DOWN confirms it exited.
    A1 = case maps:get(cancelled, A, false) of false -> A#{result => Result}; true -> A end,
    {noreply, State#{active => A1}};
handle_info({deadline, Ref}, #{active := #{ref := Ref, worker := Worker} = A} = State) ->
    exit(Worker, kill),
    {noreply, State#{active => A#{cancelled => true, result => {error, tls_collector_deadline}}}};
handle_info({'DOWN', Mon, process, _, _}, #{active := #{caller_mon := Mon, worker := W} = A} = S) ->
    exit(W, kill), {noreply, S#{active => A#{from => undefined, cancelled => true}}};
handle_info({'DOWN', Mon, process, _, _}, #{active := #{mon := Mon} = A} = State) ->
    erlang:cancel_timer(maps:get(timer, A)),
    erlang:demonitor(maps:get(caller_mon, A), [flush]),
    Result = case damage_tls_budget:release(maps:get(lease, A)) of
        ok -> maps:get(result, A);
        _ -> {error, tls_lease_release_failed}
    end,
    case maps:get(from, A) of undefined -> ok; From -> gen_server:reply(From, Result) end,
    {noreply, State#{active => undefined}};
handle_info({'EXIT', _, _}, State) -> {noreply, State};
handle_info(_, State) -> {noreply, State}.

terminate(_, #{active := undefined}) -> ok;
terminate(_, #{active := #{worker := W, mon := M, lease := Lease}}) ->
    exit(W, kill),
    receive
        {'DOWN', M, process, W, _} -> _ = damage_tls_budget:release(Lease), ok
    after 2000 -> ok %% Leave stale mutex rather than risk overlapping workers.
    end.
code_change(_, State, _) -> {ok, State}.
