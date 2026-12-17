%%%-------------------------------------------------------------------
%% @doc damage public API
%% @end
%%%-------------------------------------------------------------------

-module(damage_app).

-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-behaviour(application).

-export([start/2, stop/1]).
-export([start_phase/3]).
-export([resume_after_unlock/0]).
-export([
    get_trails/0
]).

-include_lib("kernel/include/logger.hrl").

start(_StartType, _StartArgs) ->
    {ok, _} = application:ensure_all_started(crypto),
    {ok, _} = application:ensure_all_started(public_key),
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(cowlib),
    {ok, _} = application:ensure_all_started(gun),
    {ok, _} = application:ensure_all_started(inets),
    io:setopts(standard_io, [{encoding, utf8}]),
    io:setopts(standard_error, [{encoding, utf8}]),
    case application:get_env(damage, app_dir) of
        undefined ->
            ok;
        {ok, Cwd} ->
            ok = file:set_cwd(Cwd)
    end,
    ok = damage_settings:bootstrap(),
    damage_http_listener:reset(),
    damage_sup:start_link().

get_trails() ->
    Handlers =
        [
            damage_ntfy_admin_http,
            damage_ntfy_http,
            damage_context,
            damage_domains,
            damage_webhooks,
            damage_static,
            damage_http,
            damage_releases_http,
            damage_install_http,
            damage_http_unlock,
            damage_market,
            damage_schedule_v2_http,
            damage_invoicing,
            damage_invoice_http,
            damage_accounts,
            damage_browser_auth_http,
            damage_wallet_verify_http,
            damage_tests,
            damage_analytics,
            damage_reports,
            damage_run_history_http,
            damage_bdd_http,
            damage_verification_http,
            damage_bdd_routing_http,
            damage_agent_http,
            lnaddress,
            cowboy_swagger_handler,
            lightning_auth,
            damage_doc,
            damage_swap_options_http,
            damage_settings_http,
            damage_mm_allocation_http,
            damage_nsecbunker_handoff_http,
            damage_theme_http,
            ecai_mm_http,
            damage_dashboard,
            damage_nwc_http,
            damage_nip96_http,
            damage_liquidity_http,
            damage_node_admin_http,
            damage_node_wallet_http,
            damage_pkg_http,
            damage_tax_http
        ] ++ evaluation_handlers() ++ [
            %% Blossom has a root /:blob catch-all. Keep it last so all
            %% existing DamageBDD routes take precedence.
            damage_blossom_http
        ],
    Trails =
        [
            %{"/", cowboy_static, {priv_file, damage, "static/dealdamage.html"}},
            {"/terms", cowboy_static, {priv_file, damage, "static/terms.html"}},
            {"/activity", cowboy_static, {priv_file, damage, "static/activity.html"}},
            {"/x", x_redirect_h, #{}},
            {"/samples/features/index.json", cowboy_static,
                {priv_file, damage, "static/samples.json"}},
            {"/.well-known/security.txt", cowboy_static,
                {priv_file, damage, "static/.well-known/security.txt"}},
            {"/.well-known/security.txt.asc", cowboy_static,
                {priv_file, damage, "static/.well-known/security.txt.asc"}},
            {"/token_tos", cowboy_static, {priv_file, damage, "static/token_tos.html"}},
            %% Opt-in, safe first-check onboarding. Normal execution remains costed.
            {"/try", cowboy_static, {priv_file, damage, "static/quickstart.html"}},
            {"/api/quickstart/generate", damage_quickstart_http, #{action => generate}},
            {"/api/quickstart/run", damage_quickstart_http, #{action => run}},
            {"/try/report/:id", damage_quickstart_http, #{action => report}},
            {"/install", cowboy_static,
                {priv_file, damage, "scripts/install.sh", [
                    {mimetypes, {<<"text">>, <<"plain">>, []}}
                ]}},
            {"/static/[...]", cowboy_static, {priv_dir, damage, "static/"}},
            {"/scripts/[...]", cowboy_static, {priv_dir, damage, "scripts/"}},
            {"/docs/[...]", cowboy_static, {priv_dir, damage, "docs/"}},
            {"/steps.json", cowboy_static, {priv_file, damage, "static/steps.json"}},
            {"/steps.yaml", cowboy_static, {priv_file, damage, "static/steps.yaml"}},
            {"/metrics/[:registry]", prometheus_cowboy2_handler, #{}},
            {"/ws/auth", lightning_auth_ws, #{}},
            {"/proc_bw/[...]", proc_bw_http, #{}}
            | trails:trails(Handlers)
        ],
    trails:store(Trails),
    trails:single_host_compile(Trails).

-spec start_phase(atom(), application:start_type(), []) -> ok | {error, term()}.
start_phase(Phase, StartType, Args) ->
    try run_start_phase(Phase, StartType, Args) of
        ok -> ok;
        Error ->
            stop_failed_start(),
            Error
    catch
        Class:Reason:Stack ->
            stop_failed_start(),
            erlang:raise(Class, Reason, Stack)
    end.

%% OTP unlinks the top supervisor when a start phase fails. Stop the tree
%% we started so an immediate retry can acquire the port and start its children.
stop_failed_start() ->
    case whereis(damage_sup) of
        undefined -> ok;
        Sup ->
            case process_info(Sup, parent) of
                {parent, Parent} when Parent =:= self() ->
                    try gen_server:stop(Sup)
                    catch
                        exit:noproc -> ok
                    end,
                    damage_http_listener:reset();
                _ -> ok
            end
    end.

run_start_phase(start_vanillae, _StartType, []) ->
    ?LOG_INFO("Starting vanillae."),

    lists:foreach(
        fun(App) -> ok = application:ensure_started(App) end,
        [
            base58,
            getopt,
            eblake2,
            aeserialization,
            aebytecode,
            ec_utils,
            syntax_tools,
            aesophia,
            gun,
            vanillae
        ]
    ),

    {ok, NetworkId} = application:get_env(damage, ae_network_id),
    vanillae:network_id(NetworkId),

    {ok, AeNodes0} = application:get_env(damage, ae_nodes),
    AeNodes = [{Host, Port} || {Host, Port, _PathPrefix} <- AeNodes0],
    ok = vanillae:ae_nodes(AeNodes),

    case application:get_env(damage, ae_tls) of
        {ok, ForceTls} ->
            vanillae:tls(ForceTls),
            ?LOG_INFO(
                "Started vanillae network_id=~p tls_override=~p nodes=~p.",
                [NetworkId, ForceTls, AeNodes0]
            );
        undefined ->
            Tls0 = lists:any(fun({_Host, Port}) -> Port =:= 443 end, AeNodes),
            vanillae:tls(Tls0),
            ?LOG_INFO(
                "Started vanillae network_id=~p tls=auto_by_port nodes=~p.",
                [NetworkId, AeNodes0]
            )
    end,

    ok;
run_start_phase(start_trails_http, _StartType, []) ->
    ?LOG_INFO("Starting Damage."),
    {ok, _} = application:ensure_all_started(yamerl),
    {ok, _} = application:ensure_all_started(prometheus_cowboy),
    {ok, _} = application:ensure_all_started(cowboy_telemetry),
    {ok, _} = application:ensure_all_started(throttle),
    {ok, _} = application:ensure_all_started(gen_smtp),
    {ok, _} = application:ensure_all_started(gproc),
    {ok, _} = application:ensure_all_started(ssh),
    ok = damage_nwc_balance_cache:start(),
    SmtpOptions = [
        {sessionoptions, [{allow_bare_newlines, fix}, {callbackoptions, [{parse, true}]}]}
    ],
    Smtp = gen_smtp_server:child_spec(gen_smtp_server, damage_smtp_server, SmtpOptions),
    {ok, _} = supervisor:start_child(damage_sup, Smtp),
    Dispatch = get_trails(),
    damage_metrics:init(),
    ok = damage_http_listener:activate(Dispatch),
    ?LOG_INFO("Started cowboy.");
run_start_phase(damage, _StartType, []) ->
    _ = maybe_load_schedules(),
    ?LOG_INFO("Started Damage.");
run_start_phase(register_node, _StartType, []) ->
    ?LOG_INFO("registering node."),
    case ensure_distribution() of
        {ok, NodeName, NameDomain, StartState} ->
            ?LOG_INFO("Erlang distribution ~p as ~p using ~p", [
                StartState, NodeName, NameDomain
            ]),
            ok;
        {error, Reason} ->
            ?LOG_ERROR("Could not start Erlang distribution: ~p", [Reason]),
            {error, Reason}
    end;
%% Keep the existing phase name until damage.app.src is migrated as well.
%% No Sync dependency or Sync code is used by either phase.
run_start_phase(start_sync, StartType, []) ->
    run_start_phase(start_code_reload, StartType, []);
run_start_phase(start_code_reload, _StartType, []) ->
    case damage_reload:start() of
        {ok, disabled} ->
            ?LOG_INFO("Node-local code reload disabled.");
        {ok, Pid} ->
            ?LOG_INFO("Node-local code reload coordinator started: ~p", [Pid]);
        {error, Reason} ->
            ?LOG_WARNING("Code reload not started: ~p (node startup continues)", [Reason])
    end,
    ok;
run_start_phase(init_chain, _StartType, []) ->
    _ = maybe_bootstrap_node_contracts(),
    ok;
%% --- Essentials setup phase (parity with setup.sh) --------------------------
run_start_phase(setup_essentials, _StartType, []) ->
    ?LOG_INFO("setup_essentials: scheduling async setup."),
    spawn(fun ensure_lightpanda_asset/0),
    ok.

stop(_State) ->
    damage_http_listener:reset().

%% internal functions

%% Secret-dependent services are allowed to boot while the node is locked.
%% Once /secrets/unlock or the first-run password flow succeeds, this entrypoint
%% replays the work that was intentionally deferred during application startup.
resume_after_unlock() ->
    spawn(fun() ->
        _ = run_node_bootstrap(),
        _ = maybe_load_schedules(),
        ok
    end),
    ok.

maybe_bootstrap_node_contracts() ->
    case node_unlocked() of
        true ->
            ?LOG_INFO("Scheduling async node contract bootstrap."),
            spawn(fun run_node_bootstrap/0),
            ok;
        false ->
            ?LOG_INFO("Node contract bootstrap deferred until secrets are unlocked.", []),
            deferred
    end.

run_node_bootstrap() ->
    %% Compatibility bridge for older damage_contract_bootstrap revisions that
    %% call dets:lookup/2 directly using the secrets DETS table name.  Opening
    %% the store through the public secrets API prevents a raw DETS badarg.  The
    %% bootstrap module should still be migrated to secrets:* APIs directly.
    _ = ensure_secret_store_open(),
    ?LOG_INFO("Initializing node contracts.", []),
    try damage_contract_bootstrap:bootstrap_node_only() of
        {ok, Info} ->
            ?LOG_INFO("Node bootstrap initialized: ~p", [Info]),
            ok;
        {error, node_locked} ->
            ?LOG_INFO("Node bootstrap deferred: secrets are locked.", []),
            deferred;
        {error, Reason} ->
            ?LOG_ERROR("Node bootstrap failed: ~p", [Reason]),
            {error, Reason};
        Other ->
            ?LOG_ERROR("Node bootstrap returned unexpected result: ~p", [Other]),
            {error, {unexpected_bootstrap_result, Other}}
    catch
        Class:Reason:Stacktrace ->
            ?LOG_ERROR(
                "Node bootstrap crashed class=~p reason=~p stack=~p",
                [Class, Reason, Stacktrace]
            ),
            {error, {bootstrap_crashed, Class, Reason}}
    end.

ensure_secret_store_open() ->
    try secrets:retrieve_secret(node_registry_ct) of
        _ -> ok
    catch
        Class:Reason ->
            ?LOG_WARNING(
                "Could not pre-open secrets store before node bootstrap class=~p reason=~p",
                [Class, Reason]
            ),
            {error, {Class, Reason}}
    end.

maybe_load_schedules() ->
    case node_unlocked() of
        false ->
            ?LOG_INFO("Schedule loading deferred until secrets are unlocked.", []),
            deferred;
        true ->
            %% The vault is node infrastructure. Ensure it exists before the
            %% scheduler attempts to load jobs so startup never enters the
            %% old "configured by dashboard" state.
            case damage_contract_bootstrap:ensure_schedule_vault() of
                {ok, Contract} ->
                    ?LOG_INFO("Schedule vault ready: ~p", [Contract]),
                    try damage_schedule_v2:load_all_schedules() of
                        Result -> Result
                    catch
                        Class:Reason:Stacktrace ->
                            ?LOG_ERROR(
                                "Schedule loading failed class=~p reason=~p stack=~p",
                                [Class, Reason, Stacktrace]
                            ),
                            {error, {schedule_load_failed, Class, Reason}}
                    end;
                {error, Reason} = Error ->
                    ?LOG_ERROR("Schedule vault bootstrap failed: ~p", [Reason]),
                    Error
            end
    end.

node_unlocked() ->
    try secrets:has_node_password() of
        true -> true;
        _ -> false
    catch
        _:_ -> false
    end.

ensure_lightpanda_asset() ->
    RuntimeDir = application:get_env(damage, runtime_data_dir, "/var/lib/damage"),
    DefaultPath = filename:join([RuntimeDir, "bin", "lightpanda-x86_64-linux"]),
    Path = application:get_env(damage, lightpanda_path, DefaultPath),
    Result = damage_ipfs:ensure_ipfs_asset(
        <<"Qmehdmv1CT7qXbmSHp31at6GhkyPhAnj2ePYCfvXzPDkZC">>,
        Path
    ),
    case Result of
        ok ->
            case file:change_mode(Path, 8#755) of
                ok ->
                    ?LOG_INFO("setup_essentials: Lightpanda ready at ~p", [Path]),
                    ok;
                {error, Reason} ->
                    ?LOG_WARNING(
                        "setup_essentials: Lightpanda chmod failed path=~p reason=~p",
                        [Path, Reason]
                    ),
                    {error, {chmod_failed, Reason}}
            end;
        {error, Reason} ->
            ?LOG_WARNING(
                "setup_essentials: Lightpanda unavailable path=~p reason=~p",
                [Path, Reason]
            ),
            {error, Reason};
        Other ->
            ?LOG_WARNING(
                "setup_essentials: unexpected Lightpanda setup result path=~p result=~p",
                [Path, Other]
            ),
            {error, {unexpected_result, Other}}
    end.

ensure_distribution() ->
    case node() of
        nonode@nohost ->
            start_distribution();
        RunningNode ->
            validate_running_distribution(RunningNode)
    end.

start_distribution() ->
    case inet:gethostname() of
        {ok, Hostname} ->
            AliveName = damage,
            case configured_name_domain(Hostname) of
                {ok, NameDomain} ->
                    case net_kernel:start(AliveName, #{name_domain => NameDomain}) of
                        {ok, _Pid} ->
                            {ok, node(), NameDomain, started};
                        {error, {already_started, _Pid}} ->
                            validate_running_distribution(node());
                        {error, NetKernelReason} ->
                            {error, {
                                net_kernel_start_failed,
                                AliveName,
                                NameDomain,
                                NetKernelReason
                            }}
                    end;
                {error, _Reason} = Error ->
                    Error
            end;
        {error, HostnameReason} ->
            {error, {hostname_lookup_failed, HostnameReason}}
    end.

configured_name_domain(Hostname) ->
    case application:get_env(damage, node_name_domain, auto) of
        auto ->
            {ok, infer_name_domain(Hostname)};
        shortnames ->
            validate_requested_name_domain(shortnames, Hostname);
        longnames ->
            validate_requested_name_domain(longnames, Hostname);
        Invalid ->
            {error, {invalid_node_name_domain, Invalid, [auto, shortnames, longnames]}}
    end.

infer_name_domain(Hostname) ->
    case lists:member($., Hostname) of
        true -> longnames;
        false -> shortnames
    end.

validate_requested_name_domain(longnames, Hostname) ->
    case lists:member($., Hostname) of
        true ->
            {ok, longnames};
        false ->
            {error,
                {longnames_requires_fully_qualified_hostname, Hostname,
                    "use shortnames or configure a fully qualified hostname"}}
    end;
validate_requested_name_domain(shortnames, Hostname) ->
    case lists:member($., Hostname) of
        false -> {ok, shortnames};
        true -> {error, {shortnames_requires_unqualified_hostname, Hostname}}
    end.

validate_running_distribution(nonode@nohost) ->
    {error, erlang_distribution_not_started};
validate_running_distribution(RunningNode) ->
    case node_host(RunningNode) of
        {ok, Hostname} ->
            case net_kernel:get_state() of
                #{started := Started, name_domain := NameDomain} when
                    Started =/= no,
                    (NameDomain =:= shortnames orelse NameDomain =:= longnames)
                ->
                    validate_running_name_domain(RunningNode, Hostname, NameDomain);
                State ->
                    {error, {invalid_distribution_state, RunningNode, State}}
            end;
        {error, _Reason} = Error ->
            Error
    end.

validate_running_name_domain(RunningNode, Hostname, NameDomain) ->
    case validate_requested_name_domain(NameDomain, Hostname) of
        {ok, NameDomain} -> {ok, RunningNode, NameDomain, already_started};
        {error, Reason} -> {error, {invalid_running_node_name, RunningNode, Reason}}
    end.

node_host(NodeName) ->
    case string:split(atom_to_list(NodeName), "@", all) of
        [_Alive, Hostname] -> {ok, Hostname};
        _ -> {error, {invalid_node_name, NodeName}}
    end.

%% The optional ECAI application owns the ledger. The same authenticated API
%% is available to Damage's per-account settings without changing listener URLs.
evaluation_handlers() ->
    case code:ensure_loaded(ecai_eval_http) of
        {module, ecai_eval_http} -> [ecai_eval_http];
        _ -> []
    end.
