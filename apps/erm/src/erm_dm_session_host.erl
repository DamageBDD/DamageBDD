%%% Authenticated X11 session lifetime, separate from the normal ERM user VM.
-module(erm_dm_session_host).
-behaviour(gen_server).

-export([start_link/0, start_link/1, status/0, stop/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {session, xorg, wm, display, xauthority, token, owns_xorg = false,
                phase = starting, ready_deadline, published = false,
                runtime_requested = false}).

start_link() -> start_link(erm_dm_config:session_id()).
start_link(Id) -> gen_server:start_link({local, ?MODULE}, ?MODULE, [Id], []).
status() -> gen_server:call(?MODULE, status).
stop() -> gen_server:call(?MODULE, stop, 30000).

init([Id]) ->
    process_flag(trap_exit, true),
    case erm_dm_sessions:lookup(Id) of
        {ok, Session} ->
            self() ! start_session,
            {ok, #state{session = Session, token = hex(crypto:strong_rand_bytes(16))}};
        Error -> {stop, Error}
    end.

handle_call(status, _From, S) -> {reply, snapshot(S), S};
handle_call(stop, _From, S) -> {stop, normal, ok, S};
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(start_session, S0) ->
    case start_display() of
        {ok, #{port := XPort, display := Display, xauthority := XA, owned := Owned}} ->
            S1 = S0#state{xorg = XPort, display = Display, xauthority = XA, owns_xorg = Owned},
            install_environment(S1),
            case start_wm(S1) of
                {ok, WmPort} ->
                    erlang:send_after(50, self(), await_wm),
                    {noreply, S1#state{wm = WmPort, phase = waiting_for_desktop,
                        ready_deadline = erlang:monotonic_time(millisecond) +
                            erm_dm_config:get(wm_ready_timeout_ms, 60000)}};
                Error -> {stop, {window_manager_failed, Error}, S1}
            end;
        Error -> {stop, {xorg_failed, Error}, S0}
    end;
handle_info(await_wm, S = #state{phase = waiting_for_desktop}) ->
    case ready(S) of
        true -> start_runtime(S);
        false ->
            case erlang:monotonic_time(millisecond) >= S#state.ready_deadline of
                true -> {stop, window_manager_ready_timeout, S};
                false -> erlang:send_after(100, self(), await_wm), {noreply, S}
            end
    end;
handle_info({Port, {exit_status, Status}}, S = #state{wm = Port}) ->
    {stop, exit_reason(window_manager, Status), S};
handle_info({Port, {exit_status, Status}}, S = #state{xorg = Port}) ->
    {stop, exit_reason(xorg, Status), S};
handle_info({'EXIT', Port, Reason}, S = #state{wm = Port}) ->
    {stop, {window_manager_exit, Reason}, S};
handle_info({'EXIT', Port, Reason}, S = #state{xorg = Port}) ->
    {stop, {xorg_exit, Reason}, S};
handle_info(_, S) -> {noreply, S}.

terminate(_Reason, S) ->
    case S#state.runtime_requested of
        true ->
            _ = erm_dm_ops:systemctl_user(["stop", erm_dm_config:user_unit(),
                                          erm_dm_config:session_target(),
                                          "graphical-session.target"]);
        false -> ok
    end,
    case S#state.published of
        true -> _ = erm_dm_ops:systemctl_user(["unset-environment" | managed_keys()]);
        false -> ok
    end,
    erm_dm_ops:stop_port(S#state.wm),
    case S#state.owns_xorg of
        true ->
            erm_dm_ops:stop_port(S#state.xorg),
            erm_dm_xorg:cleanup(S#state.xauthority);
        false -> ok
    end,
    ok.
code_change(_, S, _) -> {ok, S}.

start_display() ->
    case erm_dm_config:get(display_source, owned) of
        inherited ->
            %% The existing display manager owns this X server and authority.
            %% session_host mode makes erm_display validate only the inherited
            %% pair; failure must never discover or adopt a different login.
            case erm_display:detect() of
                {ok, Env} ->
                    {ok, #{port => undefined, owned => false,
                           display => list_to_binary(proplists:get_value(display, Env)),
                           xauthority => list_to_binary(proplists:get_value(xauthority, Env))}};
                Error -> Error
            end;
        owned ->
            case erm_dm_xorg:start_user_display() of
                {ok, Display} -> {ok, Display#{owned => true}};
                Error -> Error
            end;
        _ -> {error, invalid_display_source}
    end.

start_wm(S) ->
    Session = S#state.session,
    Command = binary_to_list(maps:get(command, Session)),
    Args0 = [binary_to_list(A) || A <- maps:get(args, Session, [])],
    case wm_args(Session, Args0) of
        {ok, Args} ->
            try
                {ok, open_port({spawn_executable, Command},
                     [binary, exit_status, stderr_to_stdout, {args, Args},
                      {cd, desktop_home()}, {env, [{"GREETD_SOCK", false}]}])}
            catch error:Reason -> {error, {spawn_failed, Reason}} end;
        Error -> Error
    end.

wm_args(#{managed_autostart := true}, Args) ->
    %% The trusted bundled configuration imports only the user's documented
    %% local.sh/local-post.sh overrides. Existing dotfiles are never replaced.
    Autostart = erm_dm_config:get(herbstluftwm_autostart, default_autostart()),
    case filelib:is_regular(Autostart) of
        true -> {ok, ["--autostart", Autostart | Args]};
        false -> {error, {autostart_missing, Autostart}}
    end;
wm_args(_, Args) -> {ok, Args}.

default_autostart() ->
    case code:priv_dir(erm) of
        {error, _} -> "apps/erm/priv/herbstluftwm/autostart";
        Dir -> filename:join([Dir, "herbstluftwm", "autostart"])
    end.

desktop_home() ->
    case os:getenv("HOME") of
        false -> "/";
        Home -> Home
    end.

install_environment(S) ->
    Desktop = binary_to_list(maps:get(desktop, S#state.session)),
    Managed = maps:get(managed_autostart, S#state.session, false),
    Env = [{"DISPLAY", binary_to_list(S#state.display)},
           {"XAUTHORITY", binary_to_list(S#state.xauthority)},
           {"XDG_SESSION_TYPE", "x11"}, {"XDG_CURRENT_DESKTOP", Desktop},
           {"XDG_SESSION_DESKTOP", Desktop}, {"DESKTOP_SESSION", Desktop},
           {"ERM_SESSION_ID", binary_to_list(maps:get(id, S#state.session))},
           {"ERM_MANAGED_SESSION", case Managed of true -> "1"; false -> "0" end},
           {"ERM_HLWM_SESSION_TOKEN", S#state.token},
           {"ERM_SESSION_OWNER_PID", os:getpid()},
           {"ERM_SESSION_OWNER_START", owner_start()}],
    lists:foreach(fun({K, V}) -> os:putenv(K, V) end, Env),
    lists:foreach(fun os:unsetenv/1,
        ["GREETD_SOCK", "ERM_DM_TTY_SOCKET", "ERM_DM_XORG_EXECUTABLE", "ERM_DESKTOP_RELEASE", "ROOTDIR", "BINDIR", "EMU",
         "PROGNAME", "ERL_EPMD_ADDRESS", "ERL_CRASH_DUMP"]),
    %% PAM/logind normally supplies this. If absent, use only its existing
    %% per-user bus socket; do not create a second D-Bus session bus.
    case {os:getenv("DBUS_SESSION_BUS_ADDRESS"), os:getenv("XDG_RUNTIME_DIR")} of
        {false, Runtime} when is_list(Runtime) ->
            Bus = filename:join(Runtime, "bus"),
            case file:read_link_info(Bus) of
                {ok, _} -> os:putenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=" ++ Bus);
                _ -> ok
            end;
        _ -> ok
    end,
    ok.

owner_start() ->
    {ok, Stat} = file:read_file("/proc/self/stat"),
    %% The process name can contain spaces and parentheses. Fields after its
    %% final ')' are fixed; process start time is field22 (20th after name).
    {Pos, _} = lists:last(binary:matches(Stat, <<")">>)),
    Rest = binary:part(Stat, Pos + 1, byte_size(Stat) - Pos - 1),
    lists:nth(20, string:lexemes(binary_to_list(Rest), " \n")).

ready(#state{session = #{managed_autostart := false}}) -> true;
ready(S) ->
    case erm_dm_ops:run("herbstclient", ["get_attr", "my_erm_session_ready"], 1000) of
        {ok, Token} -> Token =:= list_to_binary(S#state.token);
        _ -> false
    end.

start_runtime(S0) ->
    %% A manually started/lingering unit can still carry the previous display
    %% and readiness nonce. Stop it once per new login so the next ExecStart
    %% inherits this session's environment. Restarting it does not own Xorg/WM.
    case erm_dm_ops:systemctl_user(["stop", erm_dm_config:user_unit()]) of
        {ok, _} -> start_fresh_runtime(S0);
        Error -> {stop, {user_runtime_stop_failed, Error}, S0}
    end.

start_fresh_runtime(S0) ->
    case publish_environment() of
        ok ->
            S1 = S0#state{published = true, runtime_requested = true},
            %% graphical-session.target refuses manual starts. The desktop's
            %% own target pulls it in through its BindsTo dependency instead.
            case erm_dm_ops:systemctl_user(["start", erm_dm_config:session_target(),
                                           erm_dm_config:user_unit()]) of
                {ok, _} -> {noreply, S1#state{phase = running}};
                Error -> {stop, {user_runtime_failed, Error}, S1}
            end;
        Error -> {stop, {environment_publish_failed, Error}, S0#state{published = true}}
    end.

publish_environment() ->
    Present = [K || K <- environment_keys(), os:getenv(K) =/= false],
    %% Clear absent desktop values left by a prior login before importing this
    %% session. These variables are also consumed by newly created tmux panes.
    Missing = [K || K <- managed_keys(), os:getenv(K) =:= false],
    case unset_missing(Missing) of
        ok ->
            case erm_dm_ops:systemctl_user(["import-environment" | Present]) of
                {ok, _} -> update_activation_environment(Present);
                Error -> Error
            end;
        Error -> Error
    end.

unset_missing([]) -> ok;
unset_missing(Keys) ->
    case erm_dm_ops:systemctl_user(["unset-environment" | Keys]) of
        {ok, _} -> ok;
        Error -> Error
    end.

update_activation_environment(Keys) ->
    case os:find_executable("dbus-update-activation-environment") of
        false -> ok;
        _ ->
            case erm_dm_ops:run("dbus-update-activation-environment", ["--systemd" | Keys], 5000) of
                {ok, _} -> ok;
                Error -> Error
            end
    end.

environment_keys() -> ["XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS" | managed_keys()].
managed_keys() ->
    ["DISPLAY", "XAUTHORITY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP",
     "XDG_SESSION_DESKTOP", "DESKTOP_SESSION", "XDG_SESSION_ID", "XDG_SEAT",
     "XDG_VTNR", "ERM_SESSION_ID", "ERM_MANAGED_SESSION", "ERM_HLWM_SESSION_TOKEN",
     "ERM_SESSION_OWNER_PID", "ERM_SESSION_OWNER_START"].

snapshot(S) ->
    #{phase => S#state.phase, display => S#state.display,
      xauthority_present => S#state.xauthority =/= undefined,
      xorg_alive => is_port(S#state.xorg), xorg_owned => S#state.owns_xorg,
      wm_alive => is_port(S#state.wm),
      user_unit => erm_dm_config:user_unit(),
      session_target => erm_dm_config:session_target(),
      session => maps:with([id, label, desktop], S#state.session)}.
exit_reason(_, 0) -> normal;
exit_reason(Process, Status) -> {Process, exit_status, Status}.
hex(Bin) -> lists:flatten([io_lib:format("~2.16.0b", [B]) || <<B>> <= Bin]).
