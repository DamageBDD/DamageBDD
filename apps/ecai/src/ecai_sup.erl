%%-------------------------------------------------------------------
%% @doc ecai top level supervisor.
%% @end
%% https://erlang.org/doc/man/supervisor.html
%%%-------------------------------------------------------------------

-module(ecai_sup).

-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-behaviour(supervisor).

-include_lib("kernel/include/logger.hrl").

-export([start_link/0]).
-export([init/1]).

-define(SERVER, ?MODULE).

start_link() -> supervisor:start_link({local, ?SERVER}, ?MODULE, []).

%% sup_flags() = #{strategy => strategy(),         % optional
%%                 intensity => non_neg_integer(), % optional
%%                 period => pos_integer()}        % optional
%% child_spec() = #{id => child_id(),       % mandatory
%%                  start => mfargs(),      % mandatory
%%                  restart => restart(),   % optional
%%                  shutdown => shutdown(), % optional
%%                  type => worker(),       % optional
%%                  modules => modules()}   % optional

init([]) ->
    Pools0 = application:get_env(ecai, pools, []),
    Pools = maybe_ensure_ecai_chat_pool(Pools0),
    ?LOG_DEBUG("Starting workers ~p~n", [Pools]),
    SupFlags = {one_for_one, 10, 10},
    PoolSpecs =
        lists:map(
            fun({Name, SizeArgs, WorkerArgs}) ->
                PoolArgs = [{name, {local, Name}}, {worker_module, Name}] ++ SizeArgs,
                poolboy:child_spec(Name, PoolArgs, WorkerArgs)
            end,
            Pools
        ),
    %% Snapshot state follows the shared ECAI XDG state layout.
    SnapPath = ecai_paths:index_snapshot_path(),
    ok = ecai_paths:ensure_parent(SnapPath),
    Interval = application:get_env(ecai, index_snapshot_ms, 60000),
    PoolSpecs0 =
        ecai_external_services:child_specs() ++
        ecai_flight_service:child_specs() ++
        ecai_stellar_service:child_specs() ++
        [#{id => ecai_eval_sup, start => {ecai_eval_sup, start_link, []},
           restart => permanent, shutdown => infinity, type => supervisor}] ++
        ecai_supply_chain_srv:child_specs() ++
        ecai_personalities:child_specs() ++
        ecai_math_dashboard_srv:child_specs() ++
        ecai_flow_srv:child_specs() ++
        conversation_history_specs() ++
            maybe_ollama_key_specs() ++ maybe_compute_specs() ++ maybe_ingest_specs() ++
            [
                #{
                    id => ecai_index_snapshot,
                    start =>
                        {ecai_index_snapshot, start_link, [
                            fun ecai_search_server:get_ctx/0, SnapPath, Interval
                        ]},
                    restart => permanent,
                    shutdown => 60,
                    type => worker,
                    modules => []
                },
                #{
                    id => ecai_search_server,
                    start => {ecai_search_server, start_link, []},
                    restart => permanent,
                    shutdown => 60,
                    type => worker,
                    modules => []
                },
                #{
                    id => ecai_wikimedia_search_server,
                    start => {ecai_wikimedia_search_server, start_link, []},
                    restart => permanent,
                    shutdown => 30000,
                    type => worker,
                    modules => [ecai_wikimedia_search_server]
                },
                #{
                    id => ecai_blender,
                    start => {ecai_blender, start_link, []},
                    restart => permanent,
                    shutdown => 60,
                    type => worker,
                    modules => []
                },
                #{
                    id => wikipedia_loader,
                    start => {ecai_wikipedia_loader, start_link, []},
                    restart => permanent,
                    shutdown => 60,
                    type => worker,
                    modules => []
                }
            ] ++
            indexing_rewards_specs() ++
            indexing_pool_specs() ++
            code_security_specs() ++
            marketplace_specs() ++
            vulnerability_monitor_specs() ++
            PoolSpecs,
    ?LOG_DEBUG("Worker definitions ~p~n", [PoolSpecs0]),
    {ok, {SupFlags, PoolSpecs0}}.

conversation_history_specs() ->
    case application:get_env(ecai, conversation_history_enabled, true) of
        true ->
            [
                #{
                    id => ecai_conversation_store,
                    start => {ecai_conversation_store, start_link, []},
                    restart => permanent,
                    shutdown => 5000,
                    type => worker,
                    modules => [ecai_conversation_store]
                }
            ];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, conversation_history_enabled, Invalid})
    end.

%% Funding/settlement is an explicit, operator-configured opt-in. CLN is
%% contacted only after a deliberate API operation, never during supervisor init.
indexing_rewards_specs() ->
    case application:get_env(ecai, index_rewards_enabled, false) of
        true ->
            [
                #{
                    id => ecai_index_rewards,
                    start => {ecai_index_rewards, start_link, []},
                    restart => permanent,
                    shutdown => 30000,
                    type => worker,
                    modules => [ecai_index_rewards]
                }
            ];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, index_rewards_enabled, Invalid})
    end.

indexing_pool_specs() ->
    case application:get_env(ecai, index_pool_enabled, false) of
        true ->
            true = application:get_env(ecai, index_rewards_enabled, false),
            [
                #{
                    id => ecai_index_pool,
                    start => {ecai_index_pool, start_link, []},
                    restart => permanent,
                    shutdown => 30000,
                    type => worker,
                    modules => [ecai_index_pool]
                }
            ];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, index_pool_enabled, Invalid})
    end.

%% The experimental chunk-job ledger is disabled by default and is NOT durable.
marketplace_specs() ->
    case application:get_env(ecai, marketplace_enabled, false) of
        true ->
            [
                #{
                    id => ecai_jobs_srv,
                    start => {ecai_jobs_srv, start_link, []},
                    restart => permanent,
                    shutdown => 5000,
                    type => worker,
                    modules => [ecai_jobs_srv]
                }
            ];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, marketplace_enabled, Invalid})
    end.

code_security_specs() ->
    case application:get_env(ecai, code_security_enabled, true) of
        true ->
            [
                #{
                    id => ecai_code_security_sup,
                    start => {ecai_code_security_sup, start_link, []},
                    restart => permanent,
                    shutdown => infinity,
                    type => supervisor,
                    modules => [ecai_code_security_sup]
                }
            ];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, code_security_enabled, Invalid})
    end.

vulnerability_monitor_specs() ->
    Interval = application:get_env(ecai, vulnerability_scan_interval_ms, 60000),
    RescanUnchanged = application:get_env(ecai, vulnerability_rescan_unchanged, false),
    [
        ecai_vuln_monitor:child_spec(#{
            app => App,
            interval_ms => Interval,
            rescan_unchanged => RescanUnchanged
        })
     || App <- [damage, ecai, erm]
    ].

maybe_ollama_key_specs() ->
    case
        {
            application:get_env(ecai, ollama_api_enabled, true),
            application:get_env(ecai, ollama_api_keys_enabled, true)
        }
    of
        {true, true} ->
            [
                #{
                    id => ecai_ollama_api_keys,
                    start => {ecai_ollama_api_keys, start_link, []},
                    restart => permanent,
                    shutdown => 30000,
                    type => worker,
                    modules => [ecai_ollama_api_keys]
                }
            ];
        {false, _} ->
            [];
        {_, false} ->
            [];
        {_, Invalid} ->
            erlang:error({invalid_configuration, ollama_api_keys_enabled, Invalid})
    end.

maybe_compute_specs() ->
    case application:get_env(ecai, compute_settings_enabled, true) of
        true ->
            [
                #{id => ecai_account_compute, start => {ecai_account_compute, start_link, []},
                  restart => permanent, shutdown => 30000, type => worker,
                  modules => [ecai_account_compute]},
                #{id => ecai_compute_meter, start => {ecai_compute_meter, start_link, []},
                  restart => permanent, shutdown => 30000, type => worker,
                  modules => [ecai_compute_meter]},
                #{
                    id => ecai_compute_settings,
                    start => {ecai_compute_settings, start_link, []},
                    restart => permanent,
                    shutdown => 30000,
                    type => worker,
                    modules => [ecai_compute_settings]
                },
                #{id => ecai_aws_setup_sup, start => {ecai_aws_setup_sup, start_link, []},
                  restart => permanent, shutdown => infinity, type => supervisor,
                  modules => [ecai_aws_setup_sup]}
            ];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, compute_settings_enabled, Invalid})
    end.

maybe_ingest_specs() ->
    case application:get_env(ecai, ingest_wal_enabled, false) of
        true ->
            [
                #{
                    id => ecai_ingest_sup,
                    start => {ecai_ingest_sup, start_link, []},
                    restart => permanent,
                    shutdown => infinity,
                    type => supervisor,
                    modules => [ecai_ingest_sup]
                }
            ];
        false ->
            [];
        Invalid ->
            erlang:error({invalid_configuration, ingest_wal_enabled, Invalid})
    end.

maybe_ensure_ecai_chat_pool(Pools) ->
    case application:get_env(ecai, ecai_chat_enabled, true) of
        true -> ensure_ecai_chat_pool(Pools);
        false -> Pools
    end.

ensure_ecai_chat_pool(Pools) ->
    case lists:keymember(ecai_chat, 1, Pools) of
        true ->
            Pools;
        false ->
            Pools ++ [default_ecai_chat_pool()]
    end.

default_ecai_chat_pool() ->
    Host = application:get_env(ecai, ecai_chat_ollama_host, "localhost"),
    Port = application:get_env(ecai, ecai_chat_ollama_port, 11434),
    Model = application:get_env(ecai, ecai_chat_ollama_model, <<"qwen3-coder:30b">>),
    TopK = application:get_env(ecai, ecai_chat_top_k, 8),

    {
        ecai_chat,
        [
            {size, 1},
            %% Concurrent account requests need not wait for one slow model.
            %% Provider admission and billing still run in ecai_compute.
            {max_overflow, 3}
        ],
        [
            {ollama_host, Host},
            {ollama_port, Port},
            {ollama_model, Model},
            {top_k, TopK}
        ]
    }.
