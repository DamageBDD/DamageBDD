%%%-------------------------------------------------------------------
%%% Clean-boot entry for the ERM login screen and authenticated X session.
%%% Loads ERM's modules without starting erm.app or Damage's application tree.
%%% The small application wrapper gives init:stop/SIGTERM normal OTP cleanup.
%%%-------------------------------------------------------------------
-module(erm_desktop).
-behaviour(application).

-export([main/1, start/2, stop/1, check/0]).

main(["check"]) ->
    load_erm(),
    Checks = check(),
    lists:foreach(fun({Name, Result}) -> io:format("~p: ~p~n", [Name, Result]) end, Checks),
    halt(case lists:all(fun({_, V}) -> V =:= ok end, Checks) of true -> 0; false -> 1 end);
main([Role]) when Role =:= "greeter"; Role =:= "session"; Role =:= "xsession" ->
    try
        Mode = case Role of "greeter" -> greeter; _ -> session_host end,
        PrivateHome = os:getenv("HOME"),
        restore_desktop_home(),
        load_erm(),
        {ok, _} = application:ensure_all_started(crypto),
        configure(Mode),
        configure_display(Role, PrivateHome),
        setup_distribution(Mode),
        ok = application:load({application, erm_desktop, [
            {description, "ERM login/session lifecycle"},
            {vsn, "0.1.0"},
            {modules, [?MODULE]},
            {registered, []},
            {applications, [kernel, stdlib, crypto]},
            {mod, {?MODULE, Mode}}
        ]}),
        ok = application:start(erm_desktop, temporary),
        Ref = erlang:monitor(process, whereis(erm_dm_sup)),
        receive
            {'DOWN', Ref, process, _, _Reason} -> init:stop(0)
        end
    catch
        Class:Reason ->
            %% Never include environment values, config terms or a stacktrace.
            logger:error("ERM desktop ~s startup failed (~p): ~p", [Role, Class, public_error(Reason)]),
            init:stop(1)
    end;
main(_) ->
    io:format(standard_error, "usage: erm-desktop [greeter|session|xsession|check]~n", []),
    halt(64).

start(_Type, Mode) -> erm_dm_sup:start_link(Mode).
stop(_) -> ok.

configure_display("xsession", _) -> set_display_source(inherited);
configure_display(_, PrivateHome) ->
    case os:getenv("ERM_PHONE_SHARED_X") of
        "1" ->
            %% The helper wrote this login's cookie before starting ERTS.
            %% Never pass the launcher opt-in on to the WM or desktop apps.
            true = os:unsetenv("ERM_PHONE_SHARED_X"),
            true = erm_dm_config:pinephone(),
            true = filelib:is_regular(filename:join(share_dir(), "pinephone")),
            set_display_source({phone_lease, filename:join(PrivateHome, "Xauthority")});
        _ -> ok
    end.

set_display_source(Source) ->
    Dm = application:get_env(erm, display_manager, #{}),
    application:set_env(erm, display_manager, Dm#{display_source => Source}).

load_erm() ->
    case application:load(erm) of
        ok -> ok;
        {error, {already_loaded, erm}} -> ok;
        {error, Reason} -> error({erm_resource_unavailable, Reason})
    end.

restore_desktop_home() ->
    case os:getenv("ERM_DM_DESKTOP_HOME") of
        false -> error(private_launcher_required);
        Home ->
            true = filename:pathtype(Home) =:= absolute,
            true = os:putenv("HOME", Home),
            true = os:unsetenv("ERM_DM_DESKTOP_HOME"),
            ok
    end.

configure(Mode) ->
    File = case Mode of greeter -> "greeter.config"; session_host -> "session-host.config" end,
    Share = share_dir(),
    System = filename:join("/etc/erm", File),
    Path = case filelib:is_regular(System) of
        true -> System;
        false -> filename:join(Share, File)
    end,
    case file:consult(Path) of
        {ok, [[{erm, Env}]]} when is_list(Env) ->
            lists:foreach(fun({K, V}) when is_atom(K) -> application:set_env(erm, K, V) end, Env);
        _ -> error({invalid_desktop_config, Path})
    end,
    Dm0 = options_map(application:get_env(erm, display_manager, #{})),
    Priv = priv_dir(),
    Dm = Dm0#{mode => Mode, auth_helper => filename:join(Priv, "erm_greetd_auth")},
    application:set_env(erm, display_manager, Dm),
    application:set_env(erm, enabled, true),
    application:set_env(erm, http_enabled, false),
    application:set_env(erm, media_enabled, false),
    application:set_env(erm, log_to_file, false),
    case Mode of
        greeter ->
            case os:getenv("GREETD_SOCK") of
                false -> error(greetd_session_required);
                "" -> error(greetd_session_required);
                _ -> ok
            end,
            require_file(filename:join(Priv, "erm_greetd_auth")),
            require_file(filename:join([Priv, "bin", "gtknode4"]));
        session_host -> ok
    end,
    ok.

setup_distribution(session_host) -> ok;
setup_distribution(greeter) ->
    %% The launcher gave OTP a fresh private home before VM startup. The
    %% greeter never consults a desktop user's or Damage's Erlang cookie.
    application:set_env(kernel, inet_dist_use_interface, {127, 0, 0, 1}),
    application:set_env(kernel, dist_auto_connect, never),
    application:set_env(kernel, connect_all, false),
    %% -name normally starts EPMD in erlexec. This VM deliberately starts
    %% clean and names itself only here, so make that prerequisite explicit.
    {ok, _} = erm_dm_ops:run("epmd", ["-daemon", "-address", "127.0.0.1"], 5000),
    Node = list_to_atom("erm_greeter_" ++ os:getpid() ++ "@127.0.0.1"),
    CNode = list_to_atom("erm_greeter_ui_" ++ os:getpid() ++ "@127.0.0.1"),
    %% Only two generated atoms per short-lived greeter VM.
    {ok, _} = net_kernel:start(Node, #{name_domain => longnames}),
    Cookie = list_to_atom(lists:flatten([io_lib:format("~2.16.0b", [B]) ||
                                      B <- binary_to_list(crypto:strong_rand_bytes(32))])),
    true = erlang:set_cookie(node(), Cookie),
    ok = net_kernel:allow([CNode]),
    Gtk0 = options_map(application:get_env(erm, gtknode4, #{})),
    Port0 = options_map(maps:get(port, Gtk0, #{})),
    Port = Port0#{cnode_node => CNode,
                  executable => filename:join([priv_dir(), "bin", "gtknode4"]),
                  use_erm_display => false},
    application:set_env(erm, gtknode4, Gtk0#{enabled => true, mode => local_cnode, port => Port}),
    ok.

check() ->
    case os:getenv("ERM_DESKTOP_RELEASE") =/= false andalso
         filelib:is_regular(filename:join(share_dir(), "pinephone")) of
        true -> phone_check();
        false -> desktop_check()
    end.

%% The phone session has its own WM startup and ERM runtime. Desktop-only
%% services such as the tmux workspace manager do not run on this profile.
phone_check() ->
    {ok, _} = application:ensure_all_started(crypto),
    [{list_to_atom(Name), executable(Name)} || Name <-
        ["Xorg", "xauth", "xdpyinfo", "herbstluftwm", "herbstclient", "epmd",
         "systemctl", "loginctl", "getent", "flock", "timeout"]] ++
    [{M, module_available(M)} || M <-
        [erm_desktop, erm_dm, erm_dm_auth, erm_dm_ui, erm_dm_sup,
         erm_dm_sessions, erm_dm_users, erm_dm_session_host, erm_dm_greeter_host,
         erm_dm_xorg, erm_dm_ops, erm_dm_config, erm_dm_switch, erm_display, erm_log,
         gtkgs, gtknode4, gtknode4_port, gtknode4_sup, erm_virtual_keyboard,
         erm_pinephone, erm_launcher, erm_launcher_catalog, erm_launcher_settings,
         erm_appmenu, erm_cli, erm_cli_server, erm_cli_apps]] ++
    [{auth_helper, regular(filename:join(priv_dir(), "erm_greetd_auth"))},
     {tty_owner, regular(filename:join(priv_dir(), "erm_tty_owner"))},
     {gtk_node, regular(filename:join([priv_dir(), "bin", "gtknode4"]))}].

desktop_check() ->
    Binaries = [{list_to_atom(Name), executable(Name)} || Name <-
        ["Xorg", "xauth", "xdpyinfo", "herbstluftwm", "herbstclient", "tmux",
         "systemctl", "systemd-run", "loginctl", "flock", "timeout", "python3", "mpv"]],
    Modules = [{M, module_available(M)} || M <-
        [erm_dm_sup, erm_dm_session_host, erm_dm_switch, erm_tmux, tmux_py, tmux_control, yamerl_constr]],
    Priv = priv_dir(),
    Assets = [{auth_helper, regular(filename:join(Priv, "erm_greetd_auth"))},
              {tty_owner, regular(filename:join(Priv, "erm_tty_owner"))},
              {gtk_node, regular(filename:join([Priv, "bin", "gtknode4"]))},
              {desktop_autostart, regular(filename:join([Priv, "herbstluftwm", "autostart"]))},
              {outer_config, regular(filename:join([Priv, "tmux", "outer.conf"]))},
              {inner_config, regular(filename:join([Priv, "tmux", "inner.conf"]))}],
    Binaries ++ [{terminal, terminal_check()}] ++ Modules ++ Assets.

terminal_check() ->
    Tmux = options_map(application:get_env(erm, tmux, #{})),
    case maps:find(terminal_path, Tmux) of
        {ok, Path} when is_binary(Path) -> executable(binary_to_list(Path));
        {ok, Path} when is_list(Path) -> executable(Path);
        {ok, _} -> missing;
        error -> case executable("st") of ok -> ok; _ -> executable("xterm") end
    end.

executable(Name) -> case os:find_executable(Name) of false -> missing; _ -> ok end.
regular(Path) -> case filelib:is_regular(Path) of true -> ok; false -> {missing, Path} end.
module_available(Module) ->
    case code:which(Module) of non_existing -> missing; _ -> ok end.
require_file(Path) ->
    case regular(Path) of ok -> ok; _ -> error({missing_desktop_asset, Path}) end.
priv_dir() ->
    case code:priv_dir(erm) of {error, _} -> error(erm_resource_unavailable); Path -> Path end.
share_dir() ->
    case os:getenv("ERM_DESKTOP_RELEASE") of
        false -> error(private_launcher_required);
        Root -> filename:join([Root, "share", "erm-desktop"])
    end.
options_map(M) when is_map(M) -> M;
options_map(L) when is_list(L) -> maps:from_list(L).
public_error({invalid_desktop_config, Path}) -> {invalid_desktop_config, Path};
public_error({missing_desktop_asset, Path}) -> {missing_desktop_asset, Path};
public_error(Reason) when is_atom(Reason) -> Reason;
public_error(_) -> startup_failed.
