-module(ecai_codebase_learner).
-behaviour(gen_server).

-export([
    start_link/0,
    start_link/1,
    learn_now/0,
    resume_after_rate_limit/0,
    reload_runtime/0,
    module_changed/2,
    status/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-export([
    module_analysis_learning_eligible/2
]).
-endif.

-define(SERVER, ?MODULE).
-define(APPS, [damage, ecai, erm]).
-define(DEFAULT_INTERVAL, 300000).
-define(STATUS_TABLE, ecai_codebase_learner_status).
-define(STATUS_KEY, status).
-define(CHECKPOINT_VERSION, 2).

-record(state, {
    apps = ?APPS,
    queue = [],
    inflight = #{},
    phase = idle,
    total = 0,
    completed = 0,
    cycle = 0,
    interval_ms = ?DEFAULT_INTERVAL,
    max_parallel = 1,
    changed_apps = #{},
    last_started_at = undefined,
    last_completed_at = undefined,
    last_error = undefined,
    refresh_requested = false,
    ready = false,
    timer_ref = undefined,
    next_run_at_ms = undefined,
    resume_count = 0,
    opts = #{}
}).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?SERVER}, ?MODULE, Opts, []).
learn_now() ->
    case status_snapshot() of
        #{phase := rate_limited} -> {error, learning_rate_limited};
        _ -> gen_server:cast(?SERVER, learn_now)
    end.
%% Operator action only. This neither approves a receipt nor changes providers.
resume_after_rate_limit() -> gen_server:call(?SERVER, resume_after_rate_limit, infinity).
reload_runtime() -> gen_server:call(?SERVER, reload_runtime, 30000).
module_changed(App, Module) -> gen_server:cast(?SERVER, {module_changed, App, Module}).
status() -> status_snapshot().

init(Opts) ->
    process_flag(trap_exit, true),
    Runtime = ecai_code_runtime_config:get(),
    Learning = maps:get(learning, Runtime),
    Repository = maps:get(repository, Runtime),
    Opts1 = Opts#{repo_root => maps:get(working_root, Repository)},
    Interval = maps:get(interval_ms, Learning, ?DEFAULT_INTERVAL),
    MaxParallel = resolve_parallelism(Opts1),
    ok = init_status_table(),
    Base = #state{
        interval_ms = Interval,
        max_parallel = MaxParallel,
        opts = Opts1
    },
    {State0, Action} = restore_checkpoint(Base),
    State1 = restore_schedule(State0, Action),
    case Action of
        fresh -> ok;
        _ -> ok = checkpoint_state(State1)
    end,
    ok = publish_status(State1, runtime_policy_status()),
    case Action of
        fresh -> self() ! start_cycle;
        resume -> self() ! resume_cycle;
        finalize -> self() ! finalize_cycle;
        rate_limited -> ok;
        idle -> ok
    end,
    {ok, State1}.

handle_call(status, _From, State) ->
    {reply, status_map(State, runtime_policy_status()), State};
handle_call(resume_after_rate_limit, _From, State = #state{phase = rate_limited}) ->
    case can_resume(State, fun read_receipt/1, erlang:system_time(second)) of
        ok ->
            case ecai_code_runtime_config:learning_admission() of
                {ok, _} ->
                    %% Rebuild the queue from a fresh pin. Successful cards remain reusable.
                    %% Keep the durable hold until the new queue is checkpointed.
                    Next = State#state{phase = idle, opts = maps:remove(rate_limits, State#state.opts)},
                    {noreply, Started} = handle_info(start_cycle, Next),
                    {reply, ok, Started};
                Error -> {reply, Error, State}
            end;
        Error -> {reply, Error, State}
    end;
handle_call(resume_after_rate_limit, _From, State) ->
    {reply, {error, learner_not_rate_limited}, State};
handle_call(reload_runtime, _From, State0) ->
    Runtime = ecai_code_runtime_config:get(),
    Learning = maps:get(learning, Runtime),
    Repository = maps:get(repository, Runtime),
    Opts1 = (State0#state.opts)#{repo_root => maps:get(working_root, Repository)},
    State1 = State0#state{
        interval_ms = maps:get(interval_ms, Learning, ?DEFAULT_INTERVAL),
        max_parallel = resolve_parallelism(Opts1),
        opts = Opts1
    },
    State2 = reschedule_idle(State1),
    Policy = runtime_policy_status(),
    ok = checkpoint_and_publish(State2, Policy),
    {reply, {ok, status_map(State2, Policy)}, State2};
handle_call(_Request, _From, State) ->
    {reply, {error, unsupported_call}, State}.

handle_cast(_, State = #state{phase = rate_limited}) ->
    {noreply, State};
handle_cast(learn_now, State0 = #state{phase = idle}) ->
    State1 = (cancel_cycle_timer(State0))#state{refresh_requested = false, ready = false},
    self() ! start_cycle,
    ok = checkpoint_and_publish(State1),
    {noreply, State1};
handle_cast(learn_now, State0) ->
    State1 = State0#state{refresh_requested = true},
    ok = checkpoint_and_publish(State1),
    {noreply, State1};
handle_cast({module_changed, App, Module}, State0) ->
    case {
        lists:member(App, State0#state.apps) andalso is_atom(Module),
        ecai_code_runtime_config:learning_admission()
    } of
        {false, _} ->
            {noreply, State0};
        {true, {ok, _}} ->
            enqueue_module_change(App, Module, State0);
        {true, {error, _}} ->
            {noreply, State0}
    end;
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(Msg, State = #state{phase = rate_limited})
    when Msg =:= start_cycle; Msg =:= resume_cycle; Msg =:= finalize_cycle ->
    {noreply, State};
handle_info(resume_cycle, State0) ->
    case ecai_code_runtime_config:learning_admission() of
        {ok, _} ->
            State1 = State0#state{phase = queued, inflight = #{}},
            ok = checkpoint_and_publish(State1),
            State2 = dispatch(State1),
            ok = checkpoint_and_publish(State2),
            {noreply, maybe_finalize(State2)};
        {error, Reason} ->
            pause_learning(State0, Reason)
    end;
handle_info(start_cycle, State0 = #state{phase = idle}) ->
    StateA = cancel_cycle_timer(State0),
    case ecai_code_runtime_config:prepare_learning_repo() of
        {ok, _} ->
            {Commit, Queue, Errors} = build_queue(StateA#state.apps, StateA#state.opts),
            State1 = begin_full_cycle(StateA, Commit, Queue, Errors),
            ok = checkpoint_and_publish(State1),
            State2 = dispatch(State1),
            ok = checkpoint_and_publish(State2),
            {noreply, maybe_finalize(State2)};
        {error, Reason} ->
            pause_learning(StateA, Reason)
    end;
handle_info(start_cycle, State0) ->
    State1 = State0#state{refresh_requested = true},
    ok = checkpoint_and_publish(State1),
    {noreply, State1};
handle_info({learn_result, TaskRef, Result}, State0) ->
    case maps:take(TaskRef, State0#state.inflight) of
        error ->
            {noreply, State0};
        {Task, Inflight1} ->
            _ = erlang:demonitor(maps:get(mref, Task), [flush]),
            Entry = maps:get(entry, Task),
            State2 = apply_learning_result(Entry, Result, State0#state{inflight = Inflight1}),
            Policy = progress_policy(State2),
            ok = checkpoint_and_publish(State2, Policy),
            State3 = dispatch(State2),
            ok = checkpoint_and_publish(State3, Policy),
            {noreply, maybe_finalize(State3)}
    end;
handle_info({'DOWN', MRef, process, _Pid, Reason}, State0) ->
    case take_task_by_monitor(MRef, State0#state.inflight) of
        not_found ->
            {noreply, State0};
        {ok, TaskRef, Task, Inflight1} ->
            Entry = maps:get(entry, Task),
            logger:error("ECAI code learning worker failed entry=~p reason=~p; requeueing", [
                Entry, Reason
            ]),
            %% A requeued task is still pending. Preserve any terminal entry failure.
            State1 = State0#state{
                inflight = Inflight1,
                queue = [Entry | State0#state.queue]
            },
            _ = TaskRef,
            Policy = progress_policy(State1),
            ok = checkpoint_and_publish(State1, Policy),
            State2 = dispatch(State1),
            ok = checkpoint_and_publish(State2, Policy),
            {noreply, maybe_finalize(State2)}
    end;
handle_info(finalize_cycle, State0 = #state{queue = [], inflight = Inflight}) when
    map_size(Inflight) =:= 0
->
    case finalization_admission(State0) of
        ok ->
            Finalizing = State0#state{phase = finalizing},
            ok = checkpoint_and_publish(Finalizing),
            State1 = finish_cycle(Finalizing),
            State2 = State1#state{phase = idle},
            State3 =
                case State2#state.refresh_requested of
                    true ->
                        self() ! start_cycle,
                        State2#state{ready = false};
                    false ->
                        schedule_next_cycle(State2)
                end,
            %% Do not advertise ready while the snapshot is still being written.
            State4 = maybe_write_snapshot(State3),
            ok = checkpoint_and_publish(State4),
            {noreply, State4};
        {error, Reason} ->
            pause_learning(State0, {finalization_blocked, Reason})
    end;
handle_info(finalize_cycle, State) ->
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State0) ->
    State1 = cancel_timer_preserve_deadline(State0),
    _ = checkpoint_state(State1),
    maps:foreach(
        fun(_Ref, Task) ->
            case maps:get(pid, Task, undefined) of
                Pid when is_pid(Pid) ->
                    try exit(Pid, shutdown) of
                        _ -> ok
                    catch
                        _:_ -> ok
                    end;
                _ ->
                    ok
            end
        end,
        State1#state.inflight
    ),
    ok.

%% Allow an operator upgrading a suspended learner to attach the verified
%% pre-upgrade 429 receipt before any queued results or timers are handled.
code_change(_Old, State, {hold_rate_limit, Id}) ->
    case rate_limit(Id, read_receipt(Id)) of
        none -> {error, no_matching_learning_rate_limit};
        Limit ->
            Held = hold_rate_limit(State, Id, Limit),
            ok = checkpoint_and_publish(Held, progress_policy(Held)),
            {ok, Held}
    end;
code_change(_Old, State, _Extra) -> {ok, State}.

begin_full_cycle(State, Commit, Queue, Errors) ->
    %% Cards already persisted in a failed cycle may be unchanged on retry.
    %% Carry their pending application synthesis forward until it succeeds.
    Changed = case State of
        #state{last_error = undefined, last_completed_at = Last} when Last =/= undefined -> #{};
        _ -> State#state.changed_apps
    end,
    State#state{
        opts = (State#state.opts)#{cycle_commit => Commit},
        queue = Queue,
        inflight = #{},
        phase = queued,
        total = length(Queue),
        completed = 0,
        cycle = State#state.cycle + 1,
        changed_apps = Changed,
        last_started_at = now_iso8601(),
        last_error = case Errors of [] -> undefined; _ -> Errors end,
        refresh_requested = false,
        ready = false
    }.

enqueue_module_change(_App, _Module, State = #state{phase = idle, refresh_requested = true}) ->
    {noreply, State};
enqueue_module_change(_App, _Module, State = #state{phase = idle, ready = Ready, last_error = Error})
    when not Ready; Error =/= undefined ->
    %% A single module cannot establish coverage after a failed or missing cycle.
    handle_cast(learn_now, State);
enqueue_module_change(App, Module, State0 = #state{phase = idle}) ->
    Previous = cycle_commit(State0),
    case ecai_source_repository:current(State0#state.opts) of
        {ok, #{commit := Commit}} when Commit =/= Previous ->
            %% A targeted read cannot certify the rest of a new generation.
            handle_cast(learn_now, State0);
        {ok, #{commit := Commit}} ->
            Entry = {canonical_module, App, Commit, Module},
            StateA = cancel_cycle_timer(State0),
            State1 = StateA#state{
                queue = [Entry],
                inflight = #{},
                phase = queued,
                total = 1,
                completed = 0,
                cycle = StateA#state.cycle + 1,
                changed_apps = #{},
                last_started_at = now_iso8601(),
                refresh_requested = false,
                ready = false
            },
            ok = checkpoint_and_publish(State1),
            State2 = dispatch(State1),
            ok = checkpoint_and_publish(State2),
            {noreply, maybe_finalize(State2)};
        {error, Reason} ->
            State1 = State0#state{
                refresh_requested = true,
                ready = false,
                last_error = {
                    canonical_source_unavailable,
                    App,
                    Module,
                    Reason
                }
            },
            ok = checkpoint_and_publish(State1),
            self() ! start_cycle,
            {noreply, State1}
    end;
enqueue_module_change(_App, _Module, State0 = #state{phase = Phase}) when
    Phase =:= learning; Phase =:= queued; Phase =:= finalizing
->
    %% A full cycle is an immutable source generation. Never append a module
    %% that would resolve ecai_source_repository:current/1 later and possibly
    %% belong to a newer commit. Collapse any number of module notifications
    %% into one canonical refresh after this generation finishes.
    State1 = State0#state{refresh_requested = true},
    ok = checkpoint_and_publish(State1),
    {noreply, State1}.

dispatch(State = #state{phase = rate_limited}) -> State;
dispatch(State0) ->
    case can_dispatch(State0) of
        false ->
            normalize_phase(State0);
        true ->
            [Entry | Rest] = State0#state.queue,
            TaskRef = make_ref(),
            Parent = self(),
            Opts = State0#state.opts,
            {Pid, MRef} = spawn_opt(
                fun() ->
                    Result = safe_learn_entry(Entry, Opts),
                    Parent ! {learn_result, TaskRef, Result}
                end,
                [link, monitor]
            ),
            Task = #{entry => Entry, pid => Pid, mref => MRef},
            Inflight = (State0#state.inflight)#{TaskRef => Task},
            dispatch(State0#state{queue = Rest, inflight = Inflight, phase = learning})
    end.

can_dispatch(State) ->
    State#state.queue =/= [] andalso
        map_size(State#state.inflight) < State#state.max_parallel.

normalize_phase(State = #state{queue = [], inflight = Inflight}) when map_size(Inflight) =:= 0 ->
    State;
normalize_phase(State = #state{inflight = Inflight}) when map_size(Inflight) > 0 ->
    State#state{phase = learning};
normalize_phase(State) ->
    State#state{phase = queued}.

maybe_finalize(State = #state{phase = rate_limited}) -> State;
maybe_finalize(State = #state{queue = [], inflight = Inflight}) when map_size(Inflight) =:= 0 ->
    self() ! finalize_cycle,
    State;
maybe_finalize(State) ->
    State.

apply_learning_result(_Entry, {ok, App, _Module, Change}, State) ->
    Changed = case Change of
        unchanged -> State#state.changed_apps;
        changed -> (State#state.changed_apps)#{App => true}
    end,
    State#state{changed_apps = Changed, completed = State#state.completed + 1};
apply_learning_result(Entry, {error, Reason}, State) ->
    logger:error("ECAI code learning failed entry=~p reason=~p", [Entry, Reason]),
    Failed = case State#state.phase of
        rate_limited -> State;
        _ -> State#state{last_error = {Entry, Reason}}
    end,
    maybe_hold(Failed, {Entry, Reason}).

%% The billing-sensitive pool returns an error tag on the first failure and
%% a receipt state on a blocked repeat. Read the actual status from DETS via
%% its redacted operator API. Never log the provider body or retry a claim.
read_receipt(Id) ->
    try ecai_ollama_pool:inference_receipt(Id)
    catch exit:_ -> {error, receipt_unavailable} end.

maybe_hold(State, {_, {knowledge_card_failed, _, _,
                        {inference_uncertain, learning, _, Id, _}}}) ->
    case rate_limit(Id, read_receipt(Id)) of
        none -> State;
        Limit -> hold_rate_limit(State, Id, Limit)
    end;
maybe_hold(State, _) -> State.

rate_limit(Id, {ok, #{request_id := Id, role := learning, status := uncertain,
                      error_detail := #{code := ollama_http_status, http_status := 429} = D} = R}) ->
    Info = maps:with([node_id, model, attempt, uncertain_at], R),
    maps:merge(Info, maps:with([http_status, retry_after_seconds], D));
rate_limit(_, _) -> none.

rate_limits(State) -> maps:get(rate_limits, State#state.opts, #{}).

hold_rate_limit(State, Id, Limit) ->
    logger:warning("ECAI learning paused HTTP 429 receipt=~p detail=~p", [Id, Limit]),
    Limits = (rate_limits(State))#{Id => Limit},
    (cancel_cycle_timer(State))#state{
        phase = rate_limited, ready = false, refresh_requested = false,
        opts = (State#state.opts)#{rate_limits => Limits}
    }.

can_resume(#state{inflight = Tasks}, _, _) when map_size(Tasks) > 0 ->
    {error, learning_still_draining};
can_resume(State, Read, Now) ->
    case maps:to_list(rate_limits(State)) of
        [] -> {error, missing_rate_limit_receipt};
        Limits -> check_limits(Limits, Read, Now)
    end.

check_limits([], _, _) -> ok;
check_limits([{Id, Limit} | Rest], Read, Now) ->
    case remaining_delay(Limit, Now) of
        0 ->
            case Read(Id) of
                {ok, #{role := learning, request_id := Id, status := Status}}
                    when Status =:= completed; Status =:= retry_approved ->
                    check_limits(Rest, Read, Now);
                _ -> {error, {receipt_review_required, Id}}
            end;
        Seconds -> {error, {retry_after_seconds, Seconds}}
    end.

remaining_delay(#{retry_after_seconds := Seconds, uncertain_at := At}, Now) ->
    %% Timestamps are recorded at whole-second precision. Round up.
    try max(0, calendar:rfc3339_to_system_time(binary_to_list(At), [{unit, second}])
               + Seconds + 1 - Now)
    catch error:_ -> unknown end;
remaining_delay(_, _) -> 0.

take_task_by_monitor(MRef, Inflight) ->
    case
        [
            {TaskRef, Task}
         || {TaskRef, Task} <- maps:to_list(Inflight),
            maps:get(mref, Task, undefined) =:= MRef
        ]
    of
        [{TaskRef, Task}] -> {ok, TaskRef, Task, maps:remove(TaskRef, Inflight)};
        _ -> not_found
    end.

status_snapshot() ->
    case ets:whereis(?STATUS_TABLE) of
        undefined ->
            case whereis(?SERVER) of
                undefined -> {error, not_started};
                _Pid -> {error, status_unavailable}
            end;
        _Tid ->
            case ets:lookup(?STATUS_TABLE, ?STATUS_KEY) of
                [{?STATUS_KEY, Status}] -> Status;
                [] -> {error, status_unavailable}
            end
    end.

init_status_table() ->
    case ets:whereis(?STATUS_TABLE) of
        undefined ->
            _ = ets:new(?STATUS_TABLE, [
                named_table,
                set,
                protected,
                {read_concurrency, true}
            ]),
            ok;
        _Tid ->
            ok
    end.

%% Updating the progress counters must not launch Git per entry. Only reuse
%% this cycle's published policy for telemetry, never for admission checks.
progress_policy(#state{cycle = Cycle}) ->
    case status_snapshot() of
        #{cycle := Cycle, runtime_policy := Policy} -> Policy;
        _ -> runtime_policy_status()
    end.

publish_status(State, Policy) ->
    case ets:whereis(?STATUS_TABLE) of
        undefined ->
            ok;
        _Tid ->
            true = ets:insert(?STATUS_TABLE, {?STATUS_KEY, status_map(State, Policy)}),
            ok
    end.

status_map(State, Policy) ->
    Total = State#state.total,
    Completed = State#state.completed,
    Queued = length(State#state.queue),
    Progress =
        case Total of
            0 -> 0.0;
            _ -> (Completed * 100.0) / Total
        end,
    Inflight = [
        maps:get(entry, Task)
     || {_Ref, Task} <- lists:sort(maps:to_list(State#state.inflight))
    ],
    #{
        cycle => State#state.cycle,
        source_commit => cycle_commit(State),
        rate_limits => rate_limits(State),
        phase => State#state.phase,
        current =>
            case Inflight of
                [One] -> One;
                _ -> undefined
            end,
        inflight => Inflight,
        inflight_count => length(Inflight),
        max_parallel => State#state.max_parallel,
        completed => Completed,
        failed_count => Total - Completed - Queued - length(Inflight),
        total => Total,
        progress_percent => Progress,
        queued => Queued,
        changed_apps => maps:keys(State#state.changed_apps),
        refresh_requested => State#state.refresh_requested,
        ready => State#state.ready,
        resume_count => State#state.resume_count,
        next_run_at_ms => State#state.next_run_at_ms,
        last_started_at => State#state.last_started_at,
        last_completed_at => State#state.last_completed_at,
        last_error => State#state.last_error,
        runtime_policy => Policy
    }.

%% Keep the pin with this cycle's worker options. Reading the live Git HEAD
%% later cannot establish which commit supplied an already completed queue.
cycle_commit(State) ->
    maps:get(cycle_commit, State#state.opts, undefined).

build_queue(Apps, Opts) ->
    case ecai_source_repository:refresh(Opts) of
        {ok, #{commit := Commit, root := Root0}} ->
            Root = path_to_list(Root0),
            {Queue, Errors} = build_canonical_queue(Apps, Commit, Root),
            {Commit, Queue, Errors};
        {error, Reason} ->
            case runtime_fallback_enabled(Opts) of
                true ->
                    {Queue, Errors} = build_runtime_fallback(Apps),
                    {
                        undefined,
                        Queue,
                        [{source_repository_fallback, Reason} | Errors]
                    };
                false ->
                    {undefined, [], [{source_repository_unavailable, Reason}]}
            end
    end.

build_canonical_queue(Apps, Commit, Root) ->
    lists:foldl(
        fun(App, {Queue, Errors}) ->
            case ecai_code_analyser:repo_source_files(App, Root) of
                {ok, Files} ->
                    {Entries, PathErrors} =
                        canonical_entries(App, Commit, Root, Files),
                    {
                        Queue ++ Entries,
                        PathErrors ++ Errors
                    };
                {error, Reason} ->
                    {
                        Queue,
                        [{App, {canonical_repo_scan_failed, Reason}} | Errors]
                    }
            end
        end,
        {[], []},
        Apps
    ).

canonical_entries(App, Commit, Root, Files) ->
    lists:foldl(
        fun(Path, {Entries, Errors}) ->
            case repo_relative_path(Root, Path) of
                {ok, RelPath} ->
                    {
                        Entries ++
                            [
                                {
                                    canonical_file,
                                    App,
                                    Commit,
                                    to_binary(RelPath)
                                }
                            ],
                        Errors
                    };
                {error, Reason} ->
                    {
                        Entries,
                        [{App, {canonical_path_error, Path, Reason}} | Errors]
                    }
            end
        end,
        {[], []},
        Files
    ).

build_runtime_fallback(Apps) ->
    lists:foldl(
        fun(App, {Queue, Errors}) ->
            case ecai_code_analyser:application_modules(App) of
                {ok, Modules} ->
                    {
                        Queue ++ [{module, App, M} || M <- Modules],
                        Errors
                    };
                {error, Reason} ->
                    {Queue, [{App, Reason} | Errors]}
            end
        end,
        {[], []},
        Apps
    ).

runtime_fallback_enabled(Opts) ->
    maps:get(
        allow_runtime_source_fallback,
        Opts,
        application:get_env(
            ecai, code_source_allow_runtime_fallback, false
        )
    ) =:= true.

repo_relative_path(Root0, Path0) ->
    Root = filename:split(filename:absname(path_to_list(Root0))),
    Path = filename:split(filename:absname(path_to_list(Path0))),
    case lists:prefix(Root, Path) andalso length(Path) > length(Root) of
        true ->
            {ok, filename:join(lists:nthtail(length(Root), Path))};
        false ->
            {error, source_outside_canonical_base}
    end.

safe_learn_entry(Entry, Opts) ->
    try learn_entry(Entry, Opts) of
        Result -> Result
    catch
        Class:Reason:Stack ->
            {error, {learn_entry_exception, Class, Reason, Stack}}
    end.

learn_entry({canonical_module, App, Commit, Module}, Opts) ->
    case
        ecai_source_repository:module_source_at_commit(
            App, Module, Commit, Opts
        )
    of
        {ok, SourceMeta} ->
            Path = path_to_list(maps:get(full_path, SourceMeta)),
            case ecai_code_analyser:analyse_file(App, Path) of
                {ok, Analysis0} ->
                    Analysis = pin_canonical_analysis(
                        Analysis0,
                        Commit,
                        maps:get(source_path, SourceMeta)
                    ),
                    learn_analysis(App, Analysis, Opts);
                {error, _} = Error ->
                    Error
            end;
        {error, CanonicalReason} ->
            {error, {
                canonical_module_source_unavailable,
                App,
                Module,
                Commit,
                CanonicalReason
            }}
    end;
%% Legacy checkpoint compatibility. New targeted notifications are always
%% pinned as {canonical_module, App, Commit, Module}.
learn_entry({module, App, Module}, Opts) ->
    case ecai_source_repository:module_source(App, Module, Opts) of
        {ok, SourceMeta} ->
            Path = path_to_list(maps:get(full_path, SourceMeta)),
            case ecai_code_analyser:analyse_file(App, Path) of
                {ok, Analysis0} ->
                    Analysis = pin_canonical_analysis(
                        Analysis0,
                        maps:get(commit, SourceMeta),
                        maps:get(source_path, SourceMeta)
                    ),
                    learn_analysis(App, Analysis, Opts);
                {error, _} = Error ->
                    Error
            end;
        {error, CanonicalReason} ->
            case runtime_fallback_enabled(Opts) of
                true ->
                    learn_runtime_module(App, Module, Opts);
                false ->
                    {error, {
                        canonical_module_source_unavailable,
                        App,
                        Module,
                        CanonicalReason
                    }}
            end
    end;
learn_entry(
    {canonical_file, App, Commit, RelPath0},
    Opts
) ->
    RelPath = path_to_list(RelPath0),
    case ecai_source_repository:base_for_commit(Commit, Opts) of
        {error, _} = Error ->
            Error;
        {ok, #{root := Root0}} ->
            Root = path_to_list(Root0),
            Path = filename:join(Root, RelPath),
            case ecai_code_analyser:analyse_file(App, Path) of
                {ok, Analysis0} ->
                    Analysis = pin_canonical_analysis(
                        Analysis0, Commit, RelPath
                    ),
                    learn_analysis(App, Analysis, Opts);
                {error, _} = Error ->
                    Error
            end
    end;
%% Legacy checkpoint compatibility. New full cycles never enqueue raw file
%% paths, but an older durable checkpoint may still contain one.
learn_entry({file, App, Path}, Opts) ->
    case ecai_code_analyser:analyse_file(App, Path) of
        {ok, Analysis} ->
            case module_analysis_learning_eligible(Analysis, Opts) of
                ok -> learn_analysis(App, Analysis, Opts);
                {skip, _Reason} -> {ok, App, maps:get(module, Analysis), unchanged};
                {error, _} = Error -> Error
            end;
        {error, _} = Error ->
            Error
    end.

learn_runtime_module(App, Module, Opts) ->
    case ecai_code_analyser:analyse_module(App, Module) of
        {ok, Analysis} ->
            case module_analysis_learning_eligible(Analysis, Opts) of
                ok ->
                    learn_analysis(App, Analysis, Opts);
                {skip, Reason} ->
                    logger:notice(
                        "ECAI runtime fallback skipped non-clean source "
                        "app=~p module=~p reason=~p",
                        [App, Module, Reason]
                    ),
                    {ok, App, Module, unchanged};
                {error, _} = Error ->
                    Error
            end;
        {error, _} = Error ->
            Error
    end.

pin_canonical_analysis(Analysis, Commit0, RelPath0) ->
    Commit = to_binary(Commit0),
    RelPath = to_binary(RelPath0),
    Analysis#{
        source_name => RelPath,
        repo_path => RelPath,
        base_commit => Commit,
        source_origin => canonical_repository
    }.

module_analysis_learning_eligible(
    #{source_origin := canonical_repository},
    _Opts
) ->
    ok;
module_analysis_learning_eligible(Analysis, Opts) when
    is_map(Analysis), is_map(Opts)
->
    case maps:get(source_kind, Analysis, undefined) of
        source_file ->
            module_source_file_eligible(Analysis, Opts);
        repo_source ->
            module_source_file_eligible(Analysis, Opts);
        %% Preserve runtime/BEAM fallback learning where there is no source
        %% pathname to compare against the repository. Such analyses remain
        %% unsuitable for patch admission unless later snapshot checks pass.
        _ ->
            ok
    end.

module_source_file_eligible(Analysis, Opts) ->
    SourceName = maps:get(source_name, Analysis, undefined),
    case SourceName of
        undefined ->
            {error, source_name_missing};
        <<>> ->
            {error, source_name_missing};
        _ ->
            RepoRoot = learning_repo_root(Opts),
            SourcePath = path_to_list(SourceName),
            case
                ecai_git_worktree:filter_learning_files(
                    RepoRoot, [SourcePath], Opts
                )
            of
                {ok, [_], []} ->
                    ok;
                {ok, [], [Skipped | _]} ->
                    {skip, Skipped};
                {ok, [], []} ->
                    {skip, #{
                        path => to_binary(SourcePath),
                        reason => not_eligible
                    }};
                {ok, Included, Skipped} ->
                    {error, {
                        unexpected_targeted_filter_result,
                        Included,
                        Skipped
                    }};
                {error, _} = Error ->
                    Error
            end
    end.

learning_repo_root(Opts) ->
    filename:absname(
        path_to_list(
            maps:get(
                repo_root,
                Opts,
                application:get_env(ecai, code_repo_root, ".")
            )
        )
    ).

learn_analysis(App, Current, Opts) ->
    Module = maps:get(module, Current),
    Prev = ecai_learning_store:get_analysis(App, Module),
    AnalysisChanged = analysis_changed(Prev, Current),
    CardCurrent = module_card_current(App, Module, Current, Opts),
    case AnalysisChanged orelse (not CardCurrent) of
        false ->
            ok = ecai_learning_store:put_analysis(App, Module, Current),
            {ok, App, Module, unchanged};
        true ->
            Input = stable_card_input(Prev, Current),
            %% Keep the pending request reproducible until its card is durable.
            ok = ecai_learning_store:put_analysis(App, Module, Input),
            case ecai_code_knowledge:learn_module(App, Input, ollama_opts(Opts)) of
                {ok, Card} ->
                    ok = ecai_learning_store:put_module_knowledge(App, Module, Card),
                    %% The release snapshot must record the actual pinned checkout.
                    case Input =:= Current of
                        true -> ok;
                        false -> ok = ecai_learning_store:put_analysis(App, Module, Current)
                    end,
                    {ok, App, Module, changed};
                {error, Reason} ->
                    {error, {knowledge_card_failed, App, Module, Reason}}
            end
    end.

%% analysed_at is included both in the prompt and in analysis_sha256.
%% Reuse the original card input only when all source bytes, module, path
%% and structural facts still match. An unrelated commit (including a fix
%% to this learner) must not turn a pending receipt into a new request.
stable_card_input({ok, #{source_origin := canonical_repository, base_commit := OldCommit,
                         source := Bytes, source_sha256 := Hash,
                         analysed_at := _, analysis_sha256 := _} = Old},
                  #{source_origin := canonical_repository, base_commit := Commit,
                    source := Bytes, source_sha256 := Hash} = New)
    when is_binary(Bytes), is_binary(Hash), is_binary(Commit), is_binary(OldCommit) ->
    Keys = [analysed_at, analysis_sha256, base_commit],
    case maps:without(Keys, Old) =:= maps:without(Keys, New) of
        true -> Old;
        false -> New
    end;
stable_card_input(_, New) -> New.

module_card_current(App, Module, Analysis, Opts) ->
    Hash = maps:get(source_sha256, Analysis, undefined),
    RequestOpts = ollama_opts(Opts),
    RequestedModel = optional_binary(maps:get(model, RequestOpts, undefined)),
    RequestedProvider = requested_provider(maps:get(provider, RequestOpts, any)),
    case ecai_learning_store:get_module_knowledge(App, Module) of
        not_found ->
            false;
        {ok, Card} ->
            Inference = mget(<<"inference">>, Card, #{}),
            CardProvider = inference_provider(mget(<<"provider">>, Inference, <<"ollama">>)),
            CardModel = to_binary(mget(<<"model">>, Inference, mget(<<"model">>, Card, undefined))),
            CardDigest = to_binary(mget(<<"model_digest">>, Inference, <<>>)),
            SourceCurrent = mget(<<"source_sha256">>, Card, undefined) =:= Hash,
            ProviderCurrent = RequestedProvider =:= any orelse RequestedProvider =:= CardProvider,
            ModelCurrent = RequestedModel =:= undefined orelse RequestedModel =:= CardModel,
            SourceCurrent andalso ProviderCurrent andalso ModelCurrent andalso
                inference_identity_current(CardProvider, CardModel, CardDigest)
    end.

inference_identity_current(Provider, Model, Digest) ->
    try ecai_ollama_pool:inference_available(learning, Provider, Model, Digest) of
        true -> true;
        false -> false;
        _ -> true
    catch
        _:_ -> true
    end.

requested_provider(any) -> any;
requested_provider(undefined) -> any;
requested_provider(Value) -> inference_provider(Value).

inference_provider(anthropic) -> anthropic;
inference_provider(<<"anthropic">>) -> anthropic;
inference_provider("anthropic") -> anthropic;
inference_provider(gemini) -> gemini;
inference_provider(<<"gemini">>) -> gemini;
inference_provider("gemini") -> gemini;
inference_provider(openai) -> openai;
inference_provider(ollama) -> ollama;
inference_provider(<<"openai">>) -> openai;
inference_provider(<<"ollama">>) -> ollama;
inference_provider("openai") -> openai;
inference_provider("ollama") -> ollama;
inference_provider(_) -> ollama.

optional_binary(undefined) -> undefined;
optional_binary(<<>>) -> undefined;
optional_binary(Value) -> to_binary(Value).

mget(Key, Map, Default) when is_map(Map), is_binary(Key) ->
    case maps:find(Key, Map) of
        {ok, Value} ->
            Value;
        error ->
            try binary_to_existing_atom(Key, utf8) of
                AtomKey -> maps:get(AtomKey, Map, Default)
            catch
                error:badarg -> Default
            end
    end;
mget(_Key, _Map, Default) ->
    Default.

analysis_changed(not_found, _Analysis) ->
    true;
analysis_changed({ok, Previous}, Analysis) ->
    maps:get(source_sha256, Previous, undefined) =/=
        maps:get(source_sha256, Analysis, undefined).

maybe_write_snapshot(State = #state{ready = true, last_error = undefined, opts = Opts}) ->
    try ecai_learning_snapshot:write(Opts) of
        Result -> snapshot_result(State, Result)
    catch
        Class:Reason -> snapshot_result(State, {error, {Class, Reason}})
    end;
maybe_write_snapshot(State) ->
    State.

snapshot_result(State, {ok, _, #{git := #{commit := Head}}}) when is_binary(Head) ->
    case cycle_commit(State) of
        Head -> State;
        Other -> snapshot_result(State, {error, {snapshot_commit_mismatch, Other, Head}})
    end;
snapshot_result(State, {error, Reason}) ->
    State#state{ready = false, last_error = {learning_snapshot_failed, Reason}};
snapshot_result(State, _) ->
    snapshot_result(State, {error, missing_snapshot_head}).

finish_cycle(State = #state{last_error = Error}) when Error =/= undefined ->
    State#state{ready = false, last_completed_at = now_iso8601()};
finish_cycle(State = #state{completed = Completed, total = Total}) when Completed =/= Total ->
    State#state{
        ready = false,
        last_error = {incomplete_cycle, Completed, Total},
        last_completed_at = now_iso8601()
    };
finish_cycle(State0) ->
    AppResults = [{App, refresh_application(App, State0)} || App <- State0#state.apps],
    AppErrors = [{App, Reason} || {App, {error, Reason}} <- AppResults],
    GlobalResult =
        case AppErrors of
            [] -> refresh_global(State0);
            _ -> {error, {application_synthesis_failed, AppErrors}}
        end,
    case GlobalResult of
        ok ->
            ok = refresh_relations(State0),
            case refresh_release_memory(State0) of
                ok ->
                    State0#state{ready = true, last_completed_at = now_iso8601()};
                {error, Reason} ->
                    State0#state{
                        ready = false,
                        last_error = {release_memory_failed, Reason},
                        last_completed_at = now_iso8601()
                    }
            end;
        {error, Reason} ->
            State0#state{
                ready = false,
                last_error = {finalization_failed, Reason},
                last_completed_at = now_iso8601()
            }
    end.

refresh_release_memory(State) ->
    case application:get_env(ecai, code_release_memory_enabled, true) of
        false ->
            ok;
        true ->
            case ecai_release_memory:accumulate(State#state.opts) of
                {ok, Summary} ->
                    logger:info(
                        "ECAI release memory refreshed head=~p recorded=~p",
                        [maps:get(head, Summary, undefined), maps:get(recorded_this_cycle, Summary, 0)]
                    ),
                    ok;
                {error, Reason} ->
                    logger:error("ECAI release memory refresh failed reason=~p", [Reason]),
                    {error, Reason}
            end
    end.

refresh_relations(State) ->
    case ecai_relation_learning:refresh_all() of
        {ok, _Summary} ->
            NeedBenchmark =
                (maps:size(State#state.changed_apps) > 0) orelse
                    (ecai_learning_store:get_relation_benchmark(all) =:= not_found),
            case NeedBenchmark of
                true -> maybe_benchmark_relations();
                false -> ok
            end;
        {error, Reason} ->
            logger:error("ECAI relation refresh failed reason=~p", [Reason]),
            ok
    end.

maybe_benchmark_relations() ->
    Enabled = application:get_env(ecai, relation_benchmark_enabled, true),
    case Enabled of
        false ->
            ok;
        true ->
            Limit0 = application:get_env(ecai, relation_benchmark_holdout, 1000),
            Limit =
                case Limit0 of
                    N when is_integer(N), N > 0 -> N;
                    _ -> 1000
                end,
            case ecai_relation_learning:benchmark(all, Limit) of
                {ok, Result} ->
                    logger:info(
                        "ECAI relation benchmark sampled=~p recovered=~p recall=~p precision=~p",
                        [
                            maps:get(sampled, Result, 0),
                            maps:get(recovered, Result, 0),
                            maps:get(sample_recall, Result, 0.0),
                            maps:get(precision, Result, 0.0)
                        ]
                    ),
                    ok;
                {error, Reason} ->
                    logger:error("ECAI relation benchmark failed reason=~p", [Reason]),
                    ok
            end
    end.

refresh_application(App, State) ->
    Analyses = ecai_learning_store:analyses(App),
    case Analyses of
        [] ->
            ok;
        _ ->
            Graph = ecai_code_graph:build(Analyses),
            ok = ecai_learning_store:put_graph(App, Graph),
            NeedSummary =
                maps:is_key(App, State#state.changed_apps) orelse
                    (ecai_learning_store:get_app_knowledge(App) =:= not_found),
            case NeedSummary of
                false ->
                    ok;
                true ->
                    Cards = ecai_learning_store:module_knowledge(App),
                    case Cards of
                        [] ->
                            ok;
                        _ ->
                            case
                                ecai_code_knowledge:synthesize_application(
                                    App,
                                    Cards,
                                    ecai_code_graph:summary(Graph),
                                    ollama_opts(State#state.opts)
                                )
                            of
                                {ok, Card} ->
                                    ecai_learning_store:put_app_knowledge(App, Card);
                                {error, Reason} ->
                                    logger:error(
                                        "ECAI application synthesis failed app=~p reason=~p",
                                        [App, Reason]
                                    ),
                                    {error, Reason}
                            end
                    end
            end
    end.

refresh_global(State) ->
    NeedGlobal =
        (maps:size(State#state.changed_apps) > 0) orelse
            (ecai_learning_store:get_global_knowledge() =:= not_found),
    case NeedGlobal of
        false ->
            ok;
        true ->
            AppCards = lists:foldl(
                fun(App, Acc) ->
                    case ecai_learning_store:get_app_knowledge(App) of
                        {ok, Card} -> Acc#{App => Card};
                        not_found -> Acc
                    end
                end,
                #{},
                State#state.apps
            ),
            case maps:size(AppCards) =:= length(State#state.apps) of
                false ->
                    logger:warning(
                        "ECAI global synthesis deferred: application cards incomplete have=~p need=~p",
                        [maps:keys(AppCards), State#state.apps]
                    ),
                    {error, {application_cards_incomplete, maps:keys(AppCards)}};
                true ->
                    case
                        ecai_code_knowledge:synthesize_global(
                            AppCards, ollama_opts(State#state.opts)
                        )
                    of
                        {ok, Card} ->
                            ecai_learning_store:put_global_knowledge(Card);
                        {error, Reason} ->
                            logger:error("ECAI global code synthesis failed reason=~p", [Reason]),
                            {error, Reason}
                    end
            end
    end.

resolve_parallelism(Opts) ->
    Requested = maps:get(
        max_parallel,
        Opts,
        application:get_env(ecai, code_learning_parallelism, auto)
    ),
    case Requested of
        auto ->
            Capacity =
                try ecai_ollama_pool:capacity(learning) of
                    N when is_integer(N), N > 0 -> N;
                    _ -> 1
                catch
                    _:_ -> 1
                end,
            Reserve = resolve_capacity_reserve(Opts),
            max(1, Capacity - Reserve);
        N when is_integer(N), N > 0 ->
            N;
        _ ->
            1
    end.

resolve_capacity_reserve(Opts) ->
    Reserve0 = maps:get(
        capacity_reserve,
        Opts,
        application:get_env(ecai, code_learning_capacity_reserve, 1)
    ),
    case Reserve0 of
        N when is_integer(N), N >= 0 -> N;
        _ -> 1
    end.

ollama_opts(Opts) ->
    ecai_llm_settings:code_options(maps:get(ollama, Opts, #{})).

runtime_policy_status() ->
    case ecai_code_runtime_config:learning_admission() of
        {ok, Policy} -> Policy#{allowed => true};
        {error, Reason} -> #{allowed => false, reason => Reason}
    end.

finalization_admission(#state{last_error = Error}) when Error =/= undefined ->
    %% finish_cycle/1 rejects this cycle without synthesis or a snapshot.
    %% Keep the original error, even if Git still cannot open a port.
    ok;
finalization_admission(State) ->
    Expected = cycle_commit(State),
    case {
        ecai_code_runtime_config:learning_admission(),
        ecai_source_repository:current(State#state.opts)
    } of
        {{ok, #{head := Expected}}, {ok, #{commit := Expected}}} when is_binary(Expected) ->
            ok;
        {{ok, #{head := Head}}, {ok, #{commit := Head}}} ->
            {error, {cycle_commit_mismatch, Expected, Head}};
        {{ok, #{head := Head}}, {ok, #{commit := Generation}}} ->
            {error, {source_generation_head_mismatch, Generation, Head}};
        {{error, Reason}, _} ->
            {error, Reason};
        {_, {error, Reason}} ->
            {error, {canonical_source_unavailable, Reason}}
    end.

pause_learning(State0, Reason) ->
    State1 = (cancel_cycle_timer(State0))#state{
        queue = [],
        inflight = #{},
        phase = idle,
        total = 0,
        completed = 0,
        refresh_requested = false,
        ready = false,
        last_error = {learning_paused, Reason}
    },
    State2 = schedule_next_cycle(State1),
    ok = checkpoint_and_publish(State2),
    {noreply, State2}.

reschedule_idle(State = #state{phase = idle}) ->
    schedule_next_cycle(cancel_cycle_timer(State));
reschedule_idle(State) ->
    State.

schedule_next_cycle(State0) ->
    Now = erlang:system_time(millisecond),
    Next = Now + State0#state.interval_ms,
    TRef = erlang:send_after(State0#state.interval_ms, self(), start_cycle),
    State0#state{timer_ref = TRef, next_run_at_ms = Next}.

cancel_timer_preserve_deadline(State = #state{timer_ref = undefined}) ->
    State;
cancel_timer_preserve_deadline(State = #state{timer_ref = TRef}) ->
    _ = erlang:cancel_timer(TRef),
    State#state{timer_ref = undefined}.

cancel_cycle_timer(State = #state{timer_ref = undefined}) ->
    State#state{next_run_at_ms = undefined};
cancel_cycle_timer(State = #state{timer_ref = TRef}) ->
    _ = erlang:cancel_timer(TRef),
    State#state{timer_ref = undefined, next_run_at_ms = undefined}.

checkpoint_and_publish(State) ->
    checkpoint_and_publish(State, runtime_policy_status()).

checkpoint_and_publish(State, Policy) ->
    %% Fail closed: do not continue dispatching new inference work if its
    %% recovery checkpoint cannot be durably committed.
    ok = checkpoint_state(State),
    publish_status(State, Policy).

checkpoint_state(State) ->
    Checkpoint = #{
        schema_version => ?CHECKPOINT_VERSION,
        source_commit => cycle_commit(State),
        rate_limits => rate_limits(State),
        phase => State#state.phase,
        apps => State#state.apps,
        queue => State#state.queue,
        inflight_entries => [
            maps:get(entry, Task)
         || Task <- maps:values(State#state.inflight)
        ],
        queued_count => length(State#state.queue),
        inflight_count => map_size(State#state.inflight),
        total => State#state.total,
        completed => State#state.completed,
        cycle => State#state.cycle,
        changed_apps => State#state.changed_apps,
        last_started_at => State#state.last_started_at,
        last_completed_at => State#state.last_completed_at,
        last_error => State#state.last_error,
        refresh_requested => State#state.refresh_requested,
        ready => State#state.ready,
        next_run_at_ms => State#state.next_run_at_ms,
        resume_count => State#state.resume_count
    },
    ecai_learning_store:put_checkpoint(codebase_learner, Checkpoint).

restore_checkpoint(Base) ->
    restore_checkpoint(Base, ecai_learning_store:get_checkpoint(codebase_learner)).

restore_checkpoint(Base, {ok, #{schema_version := 1} = Cp}) ->
    %% v1 successes could erase earlier failures. Recheck the whole generation
    %% once, preserving stored module cards and unsynthesized application work.
    {Base#state{
        cycle = maps:get(cycle, Cp, 0),
        changed_apps = maps:get(changed_apps, Cp, #{}),
        last_error = maps:get(last_error, Cp, undefined)
    }, fresh};
restore_checkpoint(Base, {ok, #{schema_version := ?CHECKPOINT_VERSION} = Cp}) ->
    Phase0 = maps:get(phase, Cp, idle),
    Queue0 = maps:get(queue, Cp, []),
    Inflight0 = maps:get(inflight_entries, Cp, []),
    Pending = unique_entries(Inflight0 ++ Queue0),
    State0 = Base#state{
        opts = (Base#state.opts)#{cycle_commit => maps:get(source_commit, Cp, undefined)},
        apps = maps:get(apps, Cp, Base#state.apps),
        queue = Pending,
        inflight = #{},
        total = maps:get(total, Cp, length(Pending)),
        completed = maps:get(completed, Cp, 0),
        cycle = maps:get(cycle, Cp, 0),
        changed_apps = maps:get(changed_apps, Cp, #{}),
        last_started_at = maps:get(last_started_at, Cp, undefined),
        last_completed_at = maps:get(last_completed_at, Cp, undefined),
        last_error = maps:get(last_error, Cp, undefined),
        refresh_requested = maps:get(refresh_requested, Cp, false),
        ready = maps:get(ready, Cp, false) andalso maps:get(last_error, Cp, undefined) =:= undefined,
        next_run_at_ms = maps:get(next_run_at_ms, Cp, undefined),
        resume_count = maps:get(resume_count, Cp, 0) + 1
    },
    case maps:get(rate_limits, Cp, #{}) of
        Limits when is_map(Limits), map_size(Limits) > 0 ->
            {State0#state{phase = rate_limited, ready = false, refresh_requested = false,
                opts = (State0#state.opts)#{rate_limits => Limits}}, rate_limited};
        _ ->
            case maybe_hold(State0, State0#state.last_error) of
                #state{phase = rate_limited} = Held -> {Held, rate_limited};
                Other -> restore_phase(Phase0, Pending, Other)
            end
    end;
restore_checkpoint(Base, _) ->
    {Base, fresh}.

restore_phase(Phase0, Pending, State0) ->
    case Phase0 of
        finalizing ->
            {State0#state{phase = finalizing, queue = [], inflight = #{}}, finalize};
        idle when State0#state.refresh_requested ->
            {State0#state{phase = idle, queue = [], ready = false}, fresh};
        idle ->
            {State0#state{phase = idle, queue = [], inflight = #{}}, idle};
        _ when Pending =:= [] ->
            {State0#state{phase = finalizing}, finalize};
        _ ->
            {State0#state{phase = queued, ready = false}, resume}
    end.

restore_schedule(State, idle) ->
    schedule_at_checkpoint(State);
restore_schedule(State, _Action) ->
    State#state{timer_ref = undefined, next_run_at_ms = undefined}.

schedule_at_checkpoint(State = #state{next_run_at_ms = undefined}) ->
    schedule_next_cycle(State);
schedule_at_checkpoint(State = #state{next_run_at_ms = Next}) ->
    Now = erlang:system_time(millisecond),
    Delay = max(0, Next - Now),
    TRef = erlang:send_after(Delay, self(), start_cycle),
    State#state{timer_ref = TRef}.

unique_entries(Entries) ->
    lists:reverse(
        lists:foldl(
            fun(Entry, Acc) ->
                case lists:member(Entry, Acc) of
                    true -> Acc;
                    false -> [Entry | Acc]
                end
            end,
            [],
            Entries
        )
    ).

path_to_list(P) when is_list(P) -> P;
path_to_list(P) when is_binary(P) -> binary_to_list(P).

to_binary(undefined) -> <<>>;
to_binary(B) when is_binary(B) -> B;
to_binary(L) when is_list(L) -> unicode:characters_to_binary(L);
to_binary(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_binary(V) -> iolist_to_binary(io_lib:format("~p", [V])).

now_iso8601() ->
    unicode:characters_to_binary(
        calendar:system_time_to_rfc3339(
            erlang:system_time(second), [{unit, second}, {offset, "Z"}]
        )
    ).

-ifdef(TEST).

rate_limit_holds_queue_test() ->
    Id = binary:copy(<<"a">>, 64),
    R = #{role => learning, request_id => Id, status => uncertain, attempt => 1,
          error_detail => #{code => ollama_http_status, http_status => 429,
                            retry_after_seconds => 12, body => <<"secret">>}},
    ?assertEqual(none, rate_limit(Id, {ok, R#{role => chat}})),
    ?assertEqual(none, rate_limit(Id, {ok, R#{error_detail => #{http_status => 503}}})),
    Limit = rate_limit(Id, {ok, R}),
    ?assertEqual(#{http_status => 429, retry_after_seconds => 12, attempt => 1}, Limit),
    Held = hold_rate_limit(#state{phase = learning, queue = [pending], total = 3,
        refresh_requested = true}, Id, Limit),
    Drained = apply_learning_result(other, {ok, damage, other, changed}, Held),
    ?assertMatch(#{phase := rate_limited, completed := 1, queued := 1, failed_count := 1,
                   ready := false, refresh_requested := false, next_run_at_ms := undefined},
                 status_map(Drained, #{})),
    ?assertEqual(Drained, dispatch(Drained)),
    ?assertEqual(Drained, maybe_finalize(Drained)),
    [?assertEqual({noreply, Drained}, handle_info(Msg, Drained)) ||
        Msg <- [start_cycle, resume_cycle, finalize_cycle]],
    ?assertEqual({noreply, Drained}, handle_cast(learn_now, Drained)),
    ?assertEqual({noreply, Drained}, handle_cast({module_changed, damage, other}, Drained)).

rate_limit_restart_and_review_test() ->
    Id = binary:copy(<<"b">>, 64),
    Limits = #{Id => #{uncertain_at => <<"2026-12-15T23:49:31Z">>, retry_after_seconds => 30}},
    Cp = #{schema_version => 2, phase => rate_limited, total => 4, completed => 1,
           queued_count => 1, queue => [pending], inflight_entries => [in_flight],
           ready => true, refresh_requested => true, rate_limits => Limits},
    {Held, rate_limited} = restore_checkpoint(#state{}, {ok, Cp}),
    ?assertMatch(#{rate_limits := Limits, queued := 2, failed_count := 1, ready := false},
                 status_map(Held, #{})),
    Now = calendar:rfc3339_to_system_time("2026-12-15T23:49:31Z", [{unit, second}]),
    Read = fun(Status) -> fun(K) -> {ok, #{request_id => K, role => learning, status => Status}} end end,
    ?assertMatch({error, {retry_after_seconds, _}}, can_resume(Held, Read(completed), Now)),
    ?assertEqual({error, learning_still_draining},
        can_resume(Held#state{inflight = #{task => task}}, Read(completed), Now + 40)),
    ?assertEqual({error, {receipt_review_required, Id}}, can_resume(Held, Read(uncertain), Now + 40)),
    ?assertEqual(ok, can_resume(Held, Read(retry_approved), Now + 40)),
    ?assertEqual(ok, can_resume(Held, Read(completed), Now + 40)).

unchanged_source_retains_card_input_test() ->
    Old = #{source_origin => canonical_repository, base_commit => <<"old">>,
        analysed_at => <<"before">>, analysis_sha256 => <<"one">>, module => sample,
        source => <<"original">>, source_sha256 => <<"sha">>, repo_path => <<"sample.erl">>},
    New = Old#{base_commit => <<"new">>, analysed_at => <<"after">>, analysis_sha256 => <<"two">>},
    ?assertEqual(Old, stable_card_input({ok, Old}, New)),
    [?assertEqual(Changed, stable_card_input({ok, Old}, Changed)) ||
        Changed <- [New#{source => <<"changed">>}, New#{repo_path => <<"moved">>},
                    New#{module => different}, New#{exports => [changed]}]].

entry_failure_survives_later_success_test() ->
    Entry = {canonical_file, damage, <<"abc">>, <<"failed.erl">>},
    Reason = {cannot_set_source_repository_origin, #{error => {open_port, emfile}}},
    Failed = apply_learning_result(Entry, {error, Reason}, #state{total = 3}),
    Updated = apply_learning_result(other, {ok, damage, other, changed}, Failed),
    Last = apply_learning_result(final, {ok, ecai, final, unchanged}, Updated),
    Done = finish_cycle(Last),
    ?assertMatch(#{failed_count := 1, completed := 2, ready := false,
        last_error := {Entry, Reason}}, status_map(Done, #{})),
    ?assert(maps:get(progress_percent, status_map(Done, #{})) < 100.0),
    ?assertEqual(Done, maybe_write_snapshot(Done)),
    Retry = begin_full_cycle(Done, <<"abc">>, [Entry], []),
    ?assertMatch(#state{last_error = undefined, ready = false, changed_apps = #{damage := true}}, Retry),
    ?assertMatch(#{failed_count := 0, queued := 1}, status_map(Retry, #{})).

queue_build_failure_is_not_an_entry_failure_test() ->
    Errors = [{source_repository_unavailable, emfile}],
    Done = finish_cycle(begin_full_cycle(#state{}, undefined, [], Errors)),
    ?assertMatch(#{failed_count := 0, last_error := Errors, ready := false}, status_map(Done, #{})),
    ?assertEqual(Done, maybe_write_snapshot(Done)).

snapshot_must_match_cycle_test() ->
    S = #state{ready = true, opts = #{cycle_commit => <<"learned">>}},
    Good = #{git => #{commit => <<"learned">>, dirty => false}},
    ?assertEqual(S, snapshot_result(S, {ok, path, Good})),
    ?assertMatch(#state{ready = false, last_error = {learning_snapshot_failed, emfile}},
        snapshot_result(S, {error, emfile})),
    ?assertMatch(#state{ready = false}, snapshot_result(S,
        {ok, path, #{git => #{commit => <<"other">>, dirty => false}}})).

legacy_checkpoint_requires_full_cycle_test() ->
    Cp = #{schema_version => 1, ready => true, phase => idle, cycle => 5,
        changed_apps => #{ecai => true}, last_error => undefined},
    {Base, fresh} = restore_checkpoint(#state{}, {ok, Cp}),
    ?assertNot(Base#state.ready),
    ?assertMatch(#state{cycle = 6, changed_apps = #{ecai := true}, ready = false},
        begin_full_cycle(Base, <<"new">>, [file], [])),
    ?assertMatch({#state{ready = true}, idle},
        restore_checkpoint(#state{}, {ok, Cp#{schema_version => 2}})).

failure_survives_checkpoint_resume_test() ->
    Cp = #{schema_version => 2, phase => learning, total => 3, completed => 0,
        source_commit => <<"pinned">>,
        inflight_entries => [retry], queue => [next], last_error => {file, emfile}},
    {Resumed, resume} = restore_checkpoint(#state{}, {ok, Cp}),
    ?assertMatch(#{source_commit := <<"pinned">>, queued := 2, failed_count := 1,
        ready := false, last_error := {file, emfile}},
        status_map(Resumed, #{})),
    ?assertMatch(#state{ready = false, last_error = {incomplete_cycle, 2, 3}},
        finish_cycle(#state{completed = 2, total = 3})).

-endif.
