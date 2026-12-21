-module(ecai_code_security_sup).
-behaviour(supervisor).

-export([start_link/0, init/1, sync_autonomy/0]).

-define(SERVER, ?MODULE).

start_link() -> supervisor:start_link({local, ?SERVER}, ?MODULE, []).

init([]) ->
    case ecai_autonomy_bootstrap:load() of
        ok -> init_loaded();
        {error, Why} -> erlang:error({autonomy_bootstrap_failed, Why})
    end.

init_loaded() ->
    Store = #{
        id => ecai_learning_store,
        start => {ecai_learning_store, start_link, [#{}]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [ecai_learning_store]
    },
    OllamaPool = #{
        id => ecai_ollama_pool,
        start => {ecai_ollama_pool, start_link, [#{}]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [ecai_ollama_pool]
    },
    PatchSup = #{
        id => ecai_patch_sup,
        start => {ecai_patch_sup, start_link, []},
        restart => permanent,
        shutdown => infinity,
        type => supervisor,
        modules => [ecai_patch_sup]
    },
    Learner = #{
        id => ecai_codebase_learner,
        start => {ecai_codebase_learner, start_link, [#{}]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [ecai_codebase_learner]
    },
    LogLearning = ecai_log_learning:child_spec(#{}),
    PatchManager = #{
        id => ecai_patch_manager,
        start => {ecai_patch_manager, start_link, [#{}]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [ecai_patch_manager]
    },
    Integration = ecai_patch_integration:child_spec(#{}),
    Reconciler = ecai_patch_reconciler:child_spec(#{}),
    Core = [
        Store,
        ecai_llm_settings:child_spec(),
        ecai_model_internals:child_spec(),
        OllamaPool,
        PatchSup,
        Learner,
        LogLearning,
        PatchManager,
        Integration,
        Reconciler
    ],
    {ok, {{rest_for_one, 10, 10}, Core ++ review_queue_specs() ++ health_monitor_specs() ++
        autonomy_specs() ++ experience_specs()}}.

%% Last in rest_for_one. The optional advisory service cannot restart the
%% code learner, patch verifier, review queue or recovery controller.
experience_specs() ->
    case application:get_env(ecai, code_experience_enabled, false) of
        true -> [worker(ecai_code_experience)];
        _ -> []
    end.

%% The external ERM maintenance VM deliberately is NOT a child here. It must
%% survive a failed Damage release. Authority/journal precede the controller.
autonomy_specs() ->
    case autonomy_enabled() of
        true -> [worker(M) || M <- [ecai_workflow_journal, ecai_autonomy_policy,
                                    ecai_release_nft, ecai_autonomy_controller]];
        false -> []
    end.

%% Recovery can run independently of the opt-in repair/publication gate. Its
%% standing grant does not require a Git checkout or external build service.
autonomy_enabled() ->
    flag(autonomy_enabled) orelse flag(autonomy_recovery_enabled).

flag(Key) ->
    case application:get_env(ecai, Key, false) of
        true -> true;
        false -> false;
        Invalid -> erlang:error({invalid_configuration, Key, Invalid})
    end.

%% Reconcile only missing children. In particular, never restart the Ollama
%% pool/security tree or a running authority process when enabling recovery.
%% The setup helper validates configuration/key identity before calling this.
sync_autonomy() ->
    Lock = {{?MODULE, sync_autonomy}, self()},
    case global:set_lock(Lock, [node()], 0) of
        false -> {error, autonomy_start_in_progress};
        true ->
            try
                case {whereis(?SERVER), autonomy_enabled()} of
                    {undefined, _} -> {error, code_security_supervisor_not_running};
                    {_, false} -> {error, autonomy_not_enabled};
                    {_, true} -> start_missing(review_queue_specs() ++ autonomy_specs())
                end
            catch
                error:{invalid_configuration, Key, _} -> {error, {invalid_configuration, Key}};
                exit:_ -> {error, code_security_supervisor_unavailable}
            after global:del_lock(Lock, [node()]) end
    end.

start_missing([]) -> ok;
start_missing([Spec | Rest]) ->
    case ensure_owned_child(Spec) of
        ok -> start_missing(Rest);
        Error -> Error
    end.

ensure_owned_child(#{id := M} = Spec) ->
    case supervisor:get_childspec(?SERVER, M) of
        {error, not_found} ->
            case whereis(M) of
                undefined -> child_started(M, supervisor:start_child(?SERVER, Spec));
                _ -> {error, {autonomy_child_not_supervised, M}}
            end;
        {ok, #{start := {M, start_link, []}, type := worker}} ->
            case lists:keyfind(M, 1, supervisor:which_children(?SERVER)) of
                {M, Pid, worker, _} when is_pid(Pid) ->
                    case whereis(M) of
                        Pid -> ok;
                        _ -> {error, {autonomy_child_registration_conflict, M}}
                    end;
                {M, undefined, worker, _} ->
                    case whereis(M) of
                        undefined -> child_started(M, supervisor:restart_child(?SERVER, M));
                        _ -> {error, {autonomy_child_registration_conflict, M}}
                    end;
                _ -> {error, {autonomy_child_restarting, M}}
            end;
        {ok, _} -> {error, {autonomy_child_spec_conflict, M}};
        {error, _} -> {error, {autonomy_child_unavailable, M}}
    end.

child_started(_M, {ok, _Pid}) -> ok;
child_started(_M, {ok, _Pid, _Info}) -> ok;
child_started(M, {error, _}) -> {error, {autonomy_child_start_failed, M}}.

worker(M) -> #{id => M, start => {M, start_link, []}, restart => permanent,
               shutdown => 10000, type => worker, modules => [M]}.

health_monitor_specs() ->
    case application:get_env(ecai, code_health_monitor_enabled, true) of
        true ->
            [ecai_health_monitor:child_spec(#{})];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, code_health_monitor_enabled, Invalid})
    end.

%% DETS review queue follows the learning store and repair workers in the
%% rest_for_one tree; it is never available without the code-security stack.
review_queue_specs() ->
    case application:get_env(ecai, code_admin_enabled, false) orelse
         application:get_env(ecai, autonomy_enabled, false) of
        true ->
            [
                #{
                    id => ecai_code_review_queue,
                    start => {ecai_code_review_queue, start_link, []},
                    restart => permanent,
                    shutdown => 5000,
                    type => worker,
                    modules => [ecai_code_review_queue]
                }
            ];
        _ ->
            []
    end.
