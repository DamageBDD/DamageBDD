%%-------------------------------------------------------------------
%% @doc ERM top-level supervisor.
%%
%% The GTK4 session is supervised independently from the legacy Erlang/wx
%% workers. This is important because gtknode4 is a separate local C-node and
%% must remain usable when wx is absent or deliberately disabled.
%% @end
%%%-------------------------------------------------------------------

-module(erm_sup).

-author("Steven Joseph <steven@stevenjoseph.in>").
-copyright("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").

-behaviour(supervisor).

-include_lib("kernel/include/logger.hrl").

-export([
    start_link/0,
    start_link/1,
    sync_gtknode4/0,
    start_gtknode4/0,
    start_gtknode4_on_demand/0,
    stop_gtknode4/0,
    gtknode4_status/0,
    sync_lens/0,
    start_lens/0,
    start_lens/1,
    stop_lens/0,
    lens_status/0,
    sync_optional/0,
    apply_voice_settings/2,
    optional_status/0,
    start_gtknode4_child/1
]).
-export([init/1]).

-ifdef(TEST).
-export([gtknode4_run_decision/1]).
-endif.

-define(SERVER, ?MODULE).
-define(GTK_DEMAND, {?MODULE, gtknode4_on_demand}).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

%% The separate erm_user boot application loads ERM's code without starting
%% erm.app (whose legacy dependency list starts the system Damage service).
%% Keep desktop workers under the same supervisor/API while excluding the
%% login manager, wx pools and embedded HTTP service from the user entry.
start_link(userspace) ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, [userspace]).

init([userspace]) ->
    Hlwm = case application:get_env(erm, userspace_hlwm_enabled, true) of
        true -> [#{id => hlwm_events,
                   start => {hlwm_events, start_link, [#{}]},
                   restart => permanent, shutdown => 5000,
                   type => worker, modules => [hlwm_events]}];
        false -> []
    end,
    Children = [erm_voice_events:child_spec()] ++ dj_specs() ++ media_specs() ++
        erm_tts:child_specs() ++ whisper_child_specs() ++ Hlwm ++ [erm_tmux:child_spec()] ++
        [erm_cli_server:child_spec(), optional_services_child_spec()] ++ work_specs(userspace),
    {ok, {#{strategy => one_for_one, intensity => 10, period => 10}, Children}};
init([]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 10,
        period => 10
    },

    %% GTK4 and Lens are optional subsystems. Do not start them directly from
    %% supervisor init: an optional child that fails during initial startup
    %% would abort the entire ERM application. The bootstrap worker reconciles
    %% them dynamically after erm_sup itself is live and retries failures.
    case enabled() of
        false ->
            ?LOG_NOTICE("erm is disabled by configuration; starting empty supervisor", []),
            {ok, {SupFlags, []}};
        true ->
            DmSpecs = display_manager_specs(),
            Children =
                case display_manager_mode() of
                    greeter ->
                        %% Pre-login TCB: no media, voice, wx, Lens, HTTP helpers or
                        %% user-facing optional workers are supervised here.
                        DmSpecs;
                    session_host ->
                        %% The authenticated session host owns only Xorg + WM
                        %% lifetime. Normal ERM runs in a different user service.
                        DmSpecs;
                    disabled ->
                        MediaSpecs = media_specs(),
                        LegacySpecs = legacy_specs(),
                        OptionalSpecs = [optional_services_child_spec()],
                        [erm_voice_events:child_spec()] ++ dj_specs() ++ MediaSpecs ++ erm_tts:child_specs() ++ whisper_child_specs() ++ LegacySpecs ++
                            [erm_tmux:child_spec()] ++ OptionalSpecs ++ work_specs(desktop)
                end,

            ?LOG_DEBUG("erm core child specifications: ~p", [Children]),
            {ok, {SupFlags, Children}}
    end.

%% The standalone desktop owns automatic verification. A legacy desktop
%% embedded in the Damage VM can opt in explicitly. The greeter, authenticated
%% session host and disabled ERM paths never reach this code.
work_specs(Mode) ->
    Default = Mode =:= userspace orelse whereis(damage_sup) =:= undefined,
    Config = application:get_env(erm,work_verification,#{}),
    case is_map(Config) andalso maps:get(enabled,Config,Default) =:= true
            andalso code:ensure_loaded(erm_work_sup) =:= {module,erm_work_sup}
            andalso erm_work_sup:allowed() of
        true -> [#{id=>erm_work_sup,start=>{erm_work_sup,start_link,[]},
                   restart=>permanent,shutdown=>infinity,type=>supervisor}];
        false -> []
    end.

enabled() ->
    not persistent_term:get({erm, damage_dev_shell}, false) andalso enabled_in_config().

enabled_in_config() ->
    case application:get_env(erm, enabled, true) of
        true ->
            true;
        false ->
            false;
        Invalid ->
            ?LOG_WARNING("Ignoring invalid erm.enabled value: ~p; defaulting to true", [Invalid]),
            true
    end.
%%%===================================================================
%%% Display manager / persistent session host
%%%===================================================================

display_manager_mode() ->
    Config = options_map(application:get_env(erm, display_manager, #{})),
    maps:get(mode, Config, disabled).

display_manager_specs() ->
    Config = options_map(application:get_env(erm, display_manager, #{})),
    case maps:get(mode, Config, disabled) of
        disabled ->
            [];
        greeter ->
            [
                #{
                    id => erm_dm_sup,
                    start => {erm_dm_sup, start_link, []},
                    restart => permanent,
                    shutdown => 10000,
                    type => supervisor,
                    modules => [erm_dm_sup]
                }
            ];
        session_host ->
            [
                #{
                    id => erm_dm_sup,
                    start => {erm_dm_sup, start_link, [session_host]},
                    restart => temporary,
                    shutdown => 15000,
                    type => supervisor,
                    modules => [erm_dm_sup]
                }
            ];
        Invalid ->
            ?LOG_WARNING("Ignoring invalid erm.display_manager mode: ~p", [Invalid]),
            []
    end.

%%%===================================================================
%%% GTK4 session
%%%===================================================================

%% Reconcile the live supervision tree with the current application
%% environment. Supervisor init/1 is only evaluated when erm_sup starts, so
%% application:set_env/3 and hot-loaded configuration otherwise have no effect
%% on an already-running ERM supervision tree.
sync_gtknode4() ->
    Config = options_map(application:get_env(erm, gtknode4, #{})),
    case gtknode4_run_decision(Config) of
        run -> start_gtknode4(maps:remove(enabled, Config));
        disabled -> sync_disabled_gtknode4();
        headless -> sync_disabled_gtknode4()
    end.

start_gtknode4() ->
    Config = options_map(application:get_env(erm, gtknode4, #{})),
    case gtknode4_run_decision(Config) of
        run -> start_gtknode4(maps:remove(enabled, Config));
        disabled -> {error, disabled};
        headless -> {error, display_unavailable}
    end.

%% Opening a native window is an explicit request, independent of the boot
%% opt-in flag. Keep the configured transport/options and do not rewrite env.
%% The lease is bound to this live supervisor and child only; it cannot cause
%% a fresh boot to start GTK or resurrect an explicitly stopped session.
start_gtknode4_on_demand() ->
    Config = options_map(application:get_env(erm, gtknode4, #{})),
    case gtknode4_status() of
        {running, Pid} ->
            persistent_term:put(?GTK_DEMAND, {running, whereis(?SERVER), Pid}),
            {ok, Pid};
        supervisor_not_running ->
            {error, erm_sup_not_running};
        _ ->
            case gtknode4_on_demand_allowed(Config) of
                ok -> request_gtknode4(maps:remove(enabled, Config));
                Error -> Error
            end
    end.

gtknode4_on_demand_allowed(Config) ->
    case maps:get(mode, Config, local_cnode) of
        %% An existing external C node owns its own graphical session; the
        %% deterministic fake transport has no graphical display at all.
        external_cnode -> ok;
        fake -> ok;
        local_cnode ->
            case maps:get(allow_headless, Config, false) orelse graphical_session_available() of
                true -> ok;
                false -> {error, display_unavailable}
            end;
        _ -> {error, invalid_gtknode4_mode}
    end.

request_gtknode4(Config) ->
    Supervisor = whereis(?SERVER),
    Request = {starting, Supervisor, self(), make_ref()},
    %% Reconciliation can run while supervisor:start_child is in progress.
    %% Hold that intent only while its caller and this supervisor are alive.
    persistent_term:put(?GTK_DEMAND, Request),
    try start_gtknode4(Config) of
        {ok, Pid} = Result ->
            case persistent_term:get(?GTK_DEMAND, undefined) of
                Request -> persistent_term:put(?GTK_DEMAND, {running, Supervisor, Pid});
                _ -> ok
            end,
            Result;
        Error -> clear_gtknode4_request(Request), Error
    catch Class:Reason:Stacktrace ->
        clear_gtknode4_request(Request),
        erlang:raise(Class, Reason, Stacktrace)
    end.

clear_gtknode4_request(Request) ->
    case persistent_term:get(?GTK_DEMAND, undefined) of
        Request -> persistent_term:erase(?GTK_DEMAND);
        _ -> ok
    end.

sync_disabled_gtknode4() ->
    Supervisor = whereis(?SERVER),
    case persistent_term:get(?GTK_DEMAND, undefined) of
        {running, Supervisor, Pid} when is_pid(Supervisor), is_pid(Pid) ->
            case gtknode4_status() of
                {running, Pid} -> {ok, Pid};
                _ -> stop_gtknode4()
            end;
        {starting, Supervisor, Caller, _} when is_pid(Supervisor), is_pid(Caller) ->
            case is_process_alive(Caller) of
                true -> ok;
                false -> stop_gtknode4()
            end;
        _ -> stop_gtknode4()
    end.

start_gtknode4(SessionConfig) ->
    case gtknode4_status() of
        {running, Pid} ->
            {ok, Pid};
        supervisor_not_running ->
            {error, erm_sup_not_running};
        stopped ->
            ?LOG_INFO("Starting optional gtknode4 stack under erm_sup", []),
            normalize_start_result(
                supervisor:start_child(?SERVER, gtknode4_child_spec(SessionConfig))
            );
        restarting ->
            ?LOG_INFO("Restarting optional gtknode4 stack under erm_sup", []),
            normalize_start_result(supervisor:restart_child(?SERVER, gtknode4_sup))
    end.

stop_gtknode4() ->
    persistent_term:erase(?GTK_DEMAND),
    case gtknode4_status() of
        supervisor_not_running ->
            ok;
        stopped ->
            ok;
        _ ->
            case supervisor:terminate_child(?SERVER, gtknode4_sup) of
                ok ->
                    %% OTP removes temporary child specifications when they
                    %% terminate. That already achieves the requested stop.
                    case supervisor:delete_child(?SERVER, gtknode4_sup) of
                        {error, not_found} -> ok;
                        Result -> Result
                    end;
                {error, not_found} -> ok;
                Error -> Error
            end
    end.

gtknode4_status() ->
    case whereis(?SERVER) of
        undefined ->
            supervisor_not_running;
        _ ->
            case lists:keyfind(gtknode4_sup, 1, supervisor:which_children(?SERVER)) of
                {gtknode4_sup, Pid, supervisor, _} when is_pid(Pid) -> {running, Pid};
                {gtknode4_sup, undefined, supervisor, _} -> restarting;
                false -> stopped
            end
    end.

gtknode4_child_spec(SessionConfig) ->
    #{
        id => gtknode4_sup,
        %% Route startup through erm_sup so a stale manually-started GTK stack
        %% can be reclaimed instead of crashing the ERM application.
        start => {?MODULE, start_gtknode4_child, [SessionConfig]},
        %% GTK is an optional subsystem. If its own supervisor exhausts its
        %% restart budget, keep ERM alive and allow sync_gtknode4/0 to start a
        %% fresh session after the underlying fault has been corrected.
        restart => gtknode4_restart_policy(SessionConfig),
        shutdown => 10000,
        type => supervisor,
        modules => [gtknode4_sup]
    }.

normalize_start_result({ok, Pid}) ->
    {ok, Pid};
normalize_start_result({ok, Pid, _Info}) ->
    {ok, Pid};
normalize_start_result({error, {already_started, Pid}}) ->
    {error, {unmanaged_process_already_started, Pid}};
normalize_start_result({error, already_present}) ->
    {error, already_present};
normalize_start_result(Other) ->
    Other.

%% Called as the child start MFA by erm_sup. During a hot-development session
%% an older version of erm_lens/show or a manual GTK test may have left a
%% registered gtknode4_sup outside this supervision tree. Reclaim it here so
%% the optional subsystem cannot abort ERM startup.
start_gtknode4_child(SessionConfig) ->
    case whereis(gtknode4_sup) of
        undefined ->
            gtknode4_sup:start_link(SessionConfig);
        Existing when Existing =:= self() ->
            {error, recursive_gtknode4_supervisor};
        Existing ->
            case whereis(?SERVER) of
                Parent when Parent =:= self() ->
                    ?LOG_WARNING(
                        "Reclaiming unmanaged gtknode4_sup pid=~p before supervised startup",
                        [Existing]
                    ),
                    reclaim_registered_supervisor(gtknode4_sup, Existing),
                    gtknode4_sup:start_link(SessionConfig);
                _ ->
                    {error, {already_started, Existing}}
            end
    end.

gtknode4_restart_policy(SessionConfig) ->
    case maps:get(supervisor_restart, SessionConfig, temporary) of
        Policy when Policy =:= permanent; Policy =:= transient; Policy =:= temporary ->
            Policy;
        Invalid ->
            ?LOG_WARNING("Ignoring invalid gtknode4 supervisor restart policy: ~p", [Invalid]),
            temporary
    end.

%%%===================================================================
%%% ERM Lens optional subsystem
%%%===================================================================

sync_lens() ->
    Config = lens_config(),
    case maps:get(enabled, Config, true) of
        true -> start_lens(maps:remove(enabled, Config));
        false -> stop_lens()
    end.

start_lens() ->
    Config = lens_config(),
    case maps:get(enabled, Config, true) of
        true -> start_lens(maps:remove(enabled, Config));
        false -> {error, disabled}
    end.

start_lens(LensConfig) when is_map(LensConfig) ->
    case lens_status() of
        {running, Pid} ->
            {ok, Pid};
        supervisor_not_running ->
            {error, erm_sup_not_running};
        stopped ->
            ?LOG_INFO("Starting ERM Lens under erm_sup", []),
            case lens_child_spec(LensConfig) of
                {ok, Spec} ->
                    normalize_start_result(supervisor:start_child(?SERVER, Spec));
                {error, _} = Error ->
                    Error
            end;
        restarting ->
            ?LOG_INFO("Restarting ERM Lens under erm_sup", []),
            normalize_start_result(supervisor:restart_child(?SERVER, erm_lens_sup))
    end;
start_lens(Other) ->
    {error, {bad_lens_config, Other}}.

stop_lens() ->
    case lens_status() of
        supervisor_not_running ->
            ok;
        stopped ->
            ok;
        _ ->
            ?LOG_INFO("Stopping ERM Lens", []),
            case supervisor:terminate_child(?SERVER, erm_lens_sup) of
                ok -> supervisor:delete_child(?SERVER, erm_lens_sup);
                {error, not_found} -> ok;
                Error -> Error
            end
    end.

lens_status() ->
    case whereis(?SERVER) of
        undefined ->
            supervisor_not_running;
        _ ->
            case lists:keyfind(erm_lens_sup, 1, supervisor:which_children(?SERVER)) of
                {erm_lens_sup, Pid, supervisor, _} when is_pid(Pid) -> {running, Pid};
                {erm_lens_sup, undefined, supervisor, _} -> restarting;
                false -> stopped
            end
    end.

lens_config() ->
    case application:get_env(erm, lens, #{}) of
        Map when is_map(Map) -> Map;
        List when is_list(List) ->
            try
                maps:from_list(List)
            catch
                _:_ ->
                    ?LOG_WARNING("Ignoring invalid ERM Lens configuration: ~p", [List]),
                    #{enabled => false}
            end;
        undefined ->
            #{};
        Invalid ->
            ?LOG_WARNING("Ignoring invalid ERM Lens configuration: ~p", [Invalid]),
            #{enabled => false}
    end.

lens_child_spec(LensConfig) ->
    case code:ensure_loaded(erm_lens) of
        {module, erm_lens} ->
            case erlang:function_exported(erm_lens, child_spec, 1) of
                true ->
                    try erm_lens:child_spec(LensConfig) of
                        Spec when is_map(Spec) -> {ok, Spec};
                        Other -> {error, {invalid_lens_child_spec, Other}}
                    catch
                        Class:Reason:Stacktrace ->
                            {error, {lens_child_spec_failed, Class, Reason, Stacktrace}}
                    end;
                false ->
                    fallback_lens_child_spec(LensConfig)
            end;
        {error, Reason} ->
            {error, {erm_lens_not_loadable, Reason}}
    end.

fallback_lens_child_spec(LensConfig) ->
    %% A release containing a newer erm_sup.beam and an older erm_lens.beam
    %% previously crashed here with undef. Older Lens modules commonly still
    %% export start_link/1, so construct the OTP child spec locally and keep the
    %% optional subsystem recoverable until the release is rebuilt cleanly.
    case erlang:function_exported(erm_lens, start_link, 1) of
        true ->
            ?LOG_WARNING(
                "Loaded erm_lens lacks child_spec/1 (~p); using compatibility child spec",
                [code:which(erm_lens)]
            ),
            {ok, #{
                id => erm_lens_sup,
                start => {erm_lens, start_link, [LensConfig]},
                restart => temporary,
                shutdown => 10000,
                type => supervisor,
                modules => [erm_lens_sup]
            }};
        false ->
            {error, {incompatible_erm_lens, code:which(erm_lens), missing_start_link_1}}
    end.

gtknode4_run_decision(Config) ->
    case maps:get(enabled, Config, true) of
        false ->
            disabled;
        true ->
            case maps:get(allow_headless, Config, false) orelse graphical_session_available() of
                true -> run;
                false -> headless
            end
    end.

graphical_session_available() ->
    env_present("DISPLAY") orelse env_present("WAYLAND_DISPLAY") orelse env_present("MIR_SOCKET").

env_present(Name) ->
    case os:getenv(Name) of
        false -> false;
        "" -> false;
        _ -> true
    end.

%%%===================================================================
%%% Optional subsystem bootstrap
%%%===================================================================

optional_services_child_spec() ->
    #{
        id => erm_optional_services,
        start => {erm_optional_services, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [erm_optional_services]
    }.

sync_optional() ->
    case whereis(erm_optional_services) of
        undefined -> {error, optional_services_not_started};
        _ -> erm_optional_services:sync()
    end.

optional_status() ->
    case whereis(erm_optional_services) of
        undefined -> not_started;
        _ -> erm_optional_services:status()
    end.

reclaim_registered_supervisor(Name, Pid) ->
    try gen_server:stop(Pid, shutdown, 10000) of
        ok ->
            ok;
        Other ->
            ?LOG_WARNING("Unexpected stop result for stale ~p pid=~p result=~p", [Name, Pid, Other])
    catch
        Class:Reason ->
            ?LOG_WARNING(
                "Could not stop stale ~p cleanly pid=~p class=~p reason=~p",
                [Name, Pid, Class, Reason]
            ),
            try exit(Pid, shutdown) of
                _ -> ok
            catch
                ExitClass:ExitReason ->
                    ?LOG_WARNING(
                        "Could not signal stale ~p pid=~p class=~p reason=~p",
                        [Name, Pid, ExitClass, ExitReason]
                    )
            end
    end,
    wait_unregistered(Name, 100).

wait_unregistered(_Name, 0) ->
    ok;
wait_unregistered(Name, Attempts) ->
    case whereis(Name) of
        undefined ->
            ok;
        _ ->
            timer:sleep(10),
            wait_unregistered(Name, Attempts - 1)
    end.

%%%===================================================================
%%% GTK-independent media workers
%%%===================================================================

dj_specs() ->
    Opts = application:get_env(erm, dj, #{}),
    DJ = case Opts of #{enabled := true} -> [erm_dj:child_spec()]; _ -> [] end,
    Cat = case Opts of #{catalog := #{enabled := true}} -> [erm_dj_catalog:child_spec()]; _ -> [] end,
    DJ ++ Cat.

media_specs() ->
    case media_enabled() of
        true ->
            media_child_specs();
        false ->
            ?LOG_INFO("ERM media workers are disabled for this runtime", []),
            []
    end.

media_child_specs() ->
    [
        #{
            id => playlist,
            start => {playlist, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [playlist]
        },
        erm_music_index:child_spec(),
        #{
            id => erm_mpv_proc,
            start => {erm_mpv_proc, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [erm_mpv_proc]
        },
        erm_dj_session:child_spec(),
        #{
            id => erm_mpv,
            start => {erm_mpv, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [erm_mpv]
        }
    ].

media_enabled() ->
    case application:get_env(erm, media_enabled) of
        {ok, true} ->
            true;
        {ok, false} ->
            false;
        {ok, auto} ->
            graphical_session_available();
        undefined ->
            graphical_session_available();
        {ok, Invalid} ->
            ?LOG_WARNING(
                "Ignoring invalid erm.media_enabled value: ~p; using automatic detection",
                [Invalid]
            ),
            graphical_session_available()
    end.

%%%===================================================================
%%% Existing wx-dependent ERM workers
%%%===================================================================

legacy_specs() ->
    case init_wx() of
        ok ->
            Pools = application:get_env(erm, pools, []),
            ?LOG_DEBUG("Starting ERM pools: ~p", [Pools]),
            legacy_worker_specs() ++ pool_specs(Pools);
        {error, Reason} ->
            %% Preserve the old behaviour for wx-dependent workers, but do not
            %% suppress the independent GTK4 subsystem.
            ?LOG_WARNING(
                "wx initialization failed; legacy wx workers are disabled: ~p",
                [Reason]
            ),
            []
    end.

init_wx() ->
    try wx:new() of
        {wx_ref, _, wx, _} ->
            persistent_term:put(erm_wx_env, wx:get_env()),
            ok;
        Other ->
            {error, {unexpected_wx_result, Other}}
    catch
        error:undef ->
            {error, wx_not_available};
        Class:Reason:Stacktrace ->
            {error, {Class, Reason, Stacktrace}}
    end.

legacy_worker_specs() ->
    [
        #{
            id => hlwm_events,
            start => {hlwm_events, start_link, [#{}]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [hlwm_events]
        },
        #{
            id => erm_media_autoplay,
            start => {erm_media_autoplay, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [erm_media_autoplay]
        },
        #{
            id => erm_dpms,
            start => {erm_dpms, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [erm_dpms]
        }
    ].

whisper_child_specs() ->
    case whisper_trigger_srv:configuration() of
        {ok, Opts0} ->
            Enabled = maps:get(enabled, Opts0, true),
            Opts = maps:remove(enabled, Opts0),
            whisper_child_specs(Enabled, Opts);
        {error, Reason} ->
            whisper_log(
                warning,
                "Ignoring invalid erm whisper_trigger configuration: ~p",
                [Reason]
            ),
            []
    end.

whisper_child_specs(Enabled, Opts) ->
    case requested_voice_specs(Enabled, Opts) of
        {ok, Specs} -> Specs;
        {error, Reason} ->
            whisper_log(info, "Wake listener unavailable: ~p", [Reason]),
            []
    end.

requested_voice_specs(false, _) -> {ok, []};
requested_voice_specs(true, Opts) ->
    try capture_spec(maps:get(backend, Opts, whisper_cpp), Opts) of
        {ok, Dependencies, Capture} ->
            {ok, Dependencies ++ voice_child_specs(Opts) ++ [Capture]};
        {error, _} = Error -> Error
    catch
        error:Reason -> {error, {invalid_voice_configuration, Reason}}
    end;
requested_voice_specs(_, _) -> {error, invalid_voice_enabled}.

capture_spec(native, Opts) ->
    Native = case maps:get(native, Opts, #{}) of
        Map when is_map(Map) -> Map;
        List when is_list(List) -> proplists:to_map(List)
    end,
    Options = Native#{trigger_phrases => maps:get(trigger_phrases, Opts, ["bob"])},
    {ok, native_model_pull_specs(), voice_worker(erm_native_voice, Options)};
capture_spec(phrases, Opts) ->
    {ok, native_model_pull_specs(), voice_worker(erm_phrase_voice, Opts)};
capture_spec(whisper_cpp, Opts) ->
    case whisper_trigger_srv:availability(Opts) of
        {ok, _} -> {ok, [], voice_worker(whisper_trigger_srv, Opts)};
        {error, _} = Error -> Error
    end;
capture_spec(Other, _) -> {error, {unknown_wake_backend, Other}}.

voice_worker(Module, Options) ->
    #{id => Module, start => {Module, start_link, [Options]},
      restart => permanent, shutdown => 5000, type => worker, modules => [Module]}.

%% Called by the serialized voice settings writer with fully resolved old/new
%% configurations. Supervisor child specs also change so a crashed worker is
%% restarted with the selected backend and phrases.
apply_voice_settings(OldOpts, NewOpts) when is_map(OldOpts), is_map(NewOpts) ->
    try
        whisper_trigger_srv:with_wake_change(maps:get(enabled, NewOpts, true), fun() ->
            Children = supervisor:which_children(?SERVER),
            %% Pre-login and session-host supervisors deliberately have no audio.
            case lists:keymember(erm_voice_events, 1, Children) of
                false -> {error, no_desktop_voice_session};
                true -> apply_voice_settings(OldOpts, NewOpts, Children)
            end
        end)
    catch
        exit:Reason -> {error, {voice_supervisor_unavailable, Reason}}
    end.

apply_voice_settings(OldOpts, NewOpts, Children) ->
    Captures = [whisper_trigger_srv, erm_native_voice, erm_phrase_voice],
    Modules = [erm_model_pull, erm_voice | Captures],
    %% Never start a second microphone beside a manually started listener.
    ChildPids = maps:from_list([{Id, Pid} || {Id, Pid, _, _} <- Children]),
    External = [M || M <- Captures, is_pid(whereis(M)), maps:get(M, ChildPids, undefined) =/= whereis(M)],
    case External of
        [Other | _] -> {error, {wake_worker_outside_supervisor, Other}};
        [] ->
            Active = voice_specs_snapshot(Modules),
            case requested_voice_specs(maps:get(enabled, NewOpts, true), maps:remove(enabled, NewOpts)) of
                {ok, Requested} ->
                    %% A model download can also be in use by TTS.
                    Keep = [S || S = #{id := erm_model_pull} <- Active,
                                 find_spec(erm_model_pull, Requested) =:= undefined],
                    Wanted = Keep ++ Requested,
                    case Active =/= [] andalso same_starts(Active, Wanted) of
                        true -> retry_failed_stream(Wanted);
                        false ->
                            %% Editing settings or rolling back a failed switch must
                            %% preserve a listener that the user explicitly stopped.
                            Paused = whisper_paused(),
                            Rollback = preserve_pause(Active, Paused),
                            Preserve = Paused andalso maps:get(auto_start, OldOpts, true)
                                =:= maps:get(auto_start, NewOpts, true),
                            Desired = preserve_pause(Wanted, Preserve),
                            case replace_voice_specs(Active, Desired) of
                                ok -> ok;
                                {error, Reason} ->
                                    case replace_voice_specs(voice_specs_snapshot(Modules), Rollback) of
                                        ok -> {error, Reason};
                                        {error, Restore} -> {error, {Reason, {restore_failed, Restore}}}
                                    end
                            end
                    end;
                {error, _} = Error -> Error
            end
    end.

voice_specs_snapshot(Modules) ->
    [S || M <- Modules, {ok, S} <- [supervisor:get_childspec(?SERVER, M)]].

find_spec(Id, Specs) ->
    case [S || S = #{id := I} <- Specs, I =:= Id] of [S] -> S; [] -> undefined end.

same_start(#{id := Id, start := Start}, Specs) ->
    case find_spec(Id, Specs) of #{start := Start} -> true; _ -> false end.

same_starts(Left, Right) ->
    length(Left) =:= length(Right) andalso lists:all(fun(S) -> same_start(S, Right) end, Left).

whisper_paused() ->
    case whereis(whisper_trigger_srv) of
        undefined -> false;
        Pid ->
            case gen_server:call(Pid, health, 1000) of
                #{listening := false, last_error := undefined} -> true;
                _ -> false
            end
    end.

preserve_pause(Specs, false) -> Specs;
preserve_pause(Specs, true) ->
    [case S of
        #{start := {whisper_trigger_srv, start_link, [Opts]}} ->
            S#{start => {whisper_trigger_srv, start_link, [Opts#{auto_start => false}]}};
        _ -> S
     end || S <- Specs].

retry_failed_stream(Specs) ->
    case {find_spec(whisper_trigger_srv, Specs), whereis(whisper_trigger_srv)} of
        {#{start := {_, _, [Opts]}}, Pid} when is_pid(Pid) ->
            case {maps:get(auto_start, Opts, true), gen_server:call(Pid, health, 1000)} of
                {true, #{listening := false, last_error := Reason}} when Reason =/= undefined ->
                    whisper_trigger_srv:start_listening();
                _ -> ok
            end;
        _ -> ok
    end.

replace_voice_specs(Current, Wanted) ->
    %% Both lists are in startup order. Shut down old capture before starting
    %% a replacement. Keep an unchanged router and model service alive.
    try
        lists:foreach(fun(#{id := Id}) ->
            ok = supervisor:terminate_child(?SERVER, Id),
            ok = supervisor:delete_child(?SERVER, Id)
        end, [S || S <- lists:reverse(Current), not same_start(S, Wanted)]),
        lists:foreach(fun start_voice_spec/1, [S || S <- Wanted, not same_start(S, Current)]),
        ok
    catch
        throw:Reason -> {error, Reason};
        Class:Reason -> {error, {voice_reconfigure, Class, Reason}}
    end.

start_voice_spec(#{id := Id} = Spec) ->
    case supervisor:start_child(?SERVER, Spec) of
        {ok, Pid} when Id =:= whisper_trigger_srv, is_pid(Pid) ->
            %% An optional service can start while a missing input device or
            %% an executable error leaves the stream closed.
            case gen_server:call(Pid, health, 1000) of
                #{listening := false, last_error := Why} when Why =/= undefined ->
                    throw({voice_child_start, Id, Why});
                _ -> ok
            end;
        {ok, Pid} when is_pid(Pid) -> ok;
        {error, Why} -> throw({voice_child_start, Id, Why})
    end.

%% Voice and Whisper have no wx dependency. Start the router first so the
%% first stream record can never race its registered process.
native_model_pull_specs() ->
    Tts = options_map(application:get_env(erm, tts, [])),
    case maps:get(enabled, Tts, true) of
        true -> [];
        false -> [erm_model_pull:child_spec()]
    end.

voice_child_specs(WhisperOpts) ->
    case erm_voice:options(maps:get(voice, WhisperOpts, [])) of
        {ok, VoiceOpts} ->
            case maps:get(enabled, VoiceOpts, true) of
                false ->
                    [];
                true ->
                    [
                        #{
                            id => erm_voice,
                            start => {erm_voice, start_link, [VoiceOpts]},
                            restart => permanent,
                            shutdown => 5000,
                            type => worker,
                            modules => [erm_voice]
                        }
                    ]
            end;
        {error, Reason} ->
            logger:log(warning, "Voice actions disabled: ~p", [Reason], #{domain => [erm, voice]}),
            []
    end.

pool_specs(Pools) when is_list(Pools) ->
    [pool_spec(Pool) || Pool <- Pools].

pool_spec({Name, SizeArgs, WorkerArgs}) when is_atom(Name), is_list(SizeArgs) ->
    PoolArgs = [{name, {local, Name}}, {worker_module, Name}] ++ SizeArgs,
    poolboy:child_spec(Name, PoolArgs, WorkerArgs);
pool_spec(BadSpec) ->
    error({bad_erm_pool_spec, BadSpec}).

options_map(Map) when is_map(Map) ->
    Map;
options_map(List) when is_list(List) ->
    maps:from_list(List);
options_map(undefined) ->
    #{};
options_map(Other) ->
    error({bad_gtknode4_config, Other}).

whisper_log(Level, Format, Args) ->
    logger:log(Level, Format, Args, #{domain => [erm, whisper]}).
