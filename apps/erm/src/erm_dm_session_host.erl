%%% Authenticated X11 session lifetime, separate from the normal ERM user VM.
-module(erm_dm_session_host).
-behaviour(gen_server).

-include_lib("kernel/include/file.hrl").

-export([start_link/0, start_link/1, status/0, stop/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {session, xorg, wm, wm_identity, wm_watch, logind_session,
                display, xauthority, token, owns_xorg = false,
                phase = starting, ready_deadline, published = false,
                runtime_requested = false, runtime_error, runtime_retry}).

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
            S1 = S0#state{xorg = XPort, display = Display, xauthority = XA, owns_xorg = Owned,
                          logind_session = capture_logind_session()},
            install_environment(S1),
            case start_wm(S1) of
                {ok, WmPort} ->
                    erlang:send_after(50, self(), await_wm),
                    Watch = erlang:send_after(250, self(), check_wm_process),
                    {noreply, S1#state{wm = WmPort, wm_identity = erm_dm_ops:port_identity(WmPort),
                        wm_watch = Watch, phase = waiting_for_desktop,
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
handle_info(retry_runtime, S = #state{phase = waiting_for_runtime}) ->
    Current = S#state{runtime_retry = undefined},
    case runtime_active() of
        ok -> runtime_running(Current);
        _ -> request_runtime(Current)
    end;
handle_info(check_wm_process, S) ->
    %% Terminals and autostart children inherit the WM's output descriptors.
    %% OTP can withhold the port exit event until those children close them,
    %% even though the WM has already exited. Observe the owned process itself;
    %% its start time also protects against PID reuse while the pipe stays open.
    case erm_dm_ops:process_alive(S#state.wm_identity) of
        true ->
            Watch = erlang:send_after(250, self(), check_wm_process),
            {noreply, S#state{wm_watch = Watch}};
        false -> {stop, normal, S#state{wm_watch = undefined}}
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
    cancel_timer(S#state.wm_watch),
    case S#state.runtime_retry of
        undefined -> ok;
        Timer -> erlang:cancel_timer(Timer)
    end,
    case S#state.runtime_requested of
        true ->
            %% Stop detached ERM tmux/media units through their existing
            %% graphical-session.target relationship before ending logind's
            %% session scope. Other user services and logins remain intact.
            _ = erm_dm_ops:run("systemctl", ["--user", "stop", erm_dm_config:user_unit(),
                                           erm_dm_config:session_target(),
                                           "graphical-session.target"], 15000);
        false -> ok
    end,
    case S#state.published of
        true -> _ = erm_dm_ops:run("systemctl", ["--user", "unset-environment" | managed_keys()], 3000);
        false -> ok
    end,
    stop_wm(S),
    case S#state.owns_xorg of
        true ->
            erm_dm_ops:stop_port(S#state.xorg),
            erm_dm_xorg:cleanup(S#state.xauthority);
        false -> ok
    end,
    %% This is last: logind may terminate this VM and the loginctl child before
    %% a reply arrives. It clears session descendants, including ones which
    %% outlived the WM, after owned Xorg/authority and user-unit cleanup.
    terminate_logind_session(S#state.logind_session),
    ok.
code_change(_, S, _) -> {ok, S}.

start_display() ->
    case erm_dm_config:get(display_source, owned) of
        {phone_lease, _} -> erm_dm_xorg:start_user_display();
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

cancel_timer(undefined) -> ok;
cancel_timer(Timer) -> erlang:cancel_timer(Timer), ok.

stop_wm(#state{wm = undefined}) -> ok;
stop_wm(#state{wm = Port, wm_identity = Identity}) ->
    case erm_dm_ops:process_alive(Identity) of
        true -> erm_dm_ops:stop_port(Port, Identity);
        false ->
            %% port_info(os_pid) can still name the reaped WM while its children
            %% hold stdout open. Never signal that stale/reused PID.
            try port_close(Port) catch error:badarg -> ok end
    end.

capture_logind_session() ->
    %% Query the caller's actual logind scope, not XDG_SESSION_ID or the user's
    %% currently active display (which could identify a different login).
    Args = ["show-session", "self", "--property=Id", "--property=User",
            "--property=Remote", "--property=Class", "--property=Scope"],
    case {erm_dm_ops:run("loginctl", Args, 3000), file:read_file_info("/proc/self")} of
        {{ok, Info}, {ok, #file_info{uid = Uid}}} ->
            Props = maps:from_list([list_to_tuple(binary:split(Line, <<"=">>)) ||
                Line <- binary:split(Info, <<"\n">>, [global]),
                binary:match(Line, <<"=">>) =/= nomatch]),
            Id = maps:get(<<"Id">>, Props, <<>>),
            Class = maps:get(<<"Class">>, Props, <<>>),
            case valid_session_id(Id) andalso
                 maps:get(<<"User">>, Props, <<>>) =:= integer_to_binary(Uid) andalso
                 maps:get(<<"Remote">>, Props, <<>>) =:= <<"no">> andalso
                 (Class =:= <<"user">> orelse Class =:= <<"user-early">>) andalso
                 maps:get(<<"Scope">>, Props, <<>>) =:= <<"session-", Id/binary, ".scope">> of
                true -> binary_to_list(Id);
                false -> logind_session_unavailable()
            end;
        _ -> logind_session_unavailable()
    end.

logind_session_unavailable() ->
    logger:warning("ERM could not verify its local logind session. "
                   "Logout will stop the desktop and its managed units, "
                   "but cannot terminate the remaining session scope."),
    undefined.

valid_session_id(Id) ->
    byte_size(Id) > 0 andalso byte_size(Id) =< 128 andalso
    Id =/= <<"self">> andalso Id =/= <<"auto">> andalso
    binary:first(Id) =/= $- andalso
    lists:all(fun(C) ->
        (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $-
    end, binary_to_list(Id)).

terminate_logind_session(undefined) -> ok;
terminate_logind_session(Id) ->
    case erm_dm_ops:run("loginctl", ["--no-ask-password", "terminate-session", Id], 3000) of
        {ok, _} -> ok;
        {error, Reason} ->
            logger:warning("ERM session scope cleanup did not complete (~tp).",
                           [command_reason(Reason)])
    end.

install_environment(S) ->
    %% The session launcher captures its planned desktop PATH before erlexec
    %% prepends the bundled ERTS directory. Do not expose that runtime directory
    %% to terminal or development-tool lookup in the window manager's children.
    case os:getenv("ERM_SESSION_DESKTOP_PATH") of
        false -> ok;
        Path ->
            true = os:putenv("PATH", Path),
            true = os:unsetenv("ERM_SESSION_DESKTOP_PATH")
    end,
    Desktop = binary_to_list(maps:get(desktop, S#state.session)),
    Managed = maps:get(managed_autostart, S#state.session, false),
    %% The host republishes its environment to D-Bus after WM startup. Keep
    %% the same portal preference as ERM's herbstluftwm autostart.
    Current = case Managed andalso not lists:member("ERM", string:lexemes(Desktop, ":")) of
        true -> "ERM:" ++ Desktop;
        false -> Desktop
    end,
    Env = [{"DISPLAY", binary_to_list(S#state.display)},
           {"XAUTHORITY", binary_to_list(S#state.xauthority)},
           {"XDG_SESSION_TYPE", "x11"}, {"XDG_CURRENT_DESKTOP", Current},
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
            request_runtime(S1);
        Error -> {stop, {environment_publish_failed, Error}, S0#state{published = true}}
    end.

request_runtime(S) ->
    %% graphical-session.target refuses manual starts. The desktop's own
    %% target pulls it in through BindsTo. A successful systemctl start is not
    %% proof that ExecCondition allowed the service to run: skipped jobs also
    %% succeed, so explicitly check activity before reporting a running runtime.
    case erm_dm_ops:systemctl_user(["start", erm_dm_config:session_target(),
                                   erm_dm_config:user_unit()]) of
        {ok, _} ->
            case runtime_active() of
                ok -> runtime_running(S);
                {error, Reason} -> wait_runtime(Reason, S)
            end;
        {error, Reason} -> wait_runtime({runtime_start_failed, command_reason(Reason)}, S)
    end.

runtime_active() ->
    case erm_dm_ops:run("systemctl", ["--user", "is-active", "--quiet",
                                     erm_dm_config:user_unit()], 3000) of
        {ok, _} -> ok;
        {error, {exit_status, 3, _}} -> {error, runtime_inactive};
        {error, Reason} -> {error, {runtime_status_failed, command_reason(Reason)}}
    end.

runtime_running(S) ->
    case S#state.runtime_error of
        undefined -> ok;
        _ -> logger:info("ERM user runtime is active again.")
    end,
    {noreply, S#state{phase = running, runtime_error = undefined, runtime_retry = undefined}}.

wait_runtime(Reason, S) ->
    case Reason =:= S#state.runtime_error of
        true -> ok;
        false ->
            logger:warning("ERM user runtime is not active (~tp). "
                           "The desktop remains available; retrying. "
                           "Inspect the user service status and journal.", [Reason])
    end,
    Delay = case erm_dm_config:get(user_runtime_retry_ms, 5000) of
        N when is_integer(N), N >= 1000, N =< 60000 -> N;
        _ -> 5000
    end,
    Timer = erlang:send_after(Delay, self(), retry_runtime),
    {noreply, S#state{phase = waiting_for_runtime, runtime_error = Reason, runtime_retry = Timer}}.

%% Keep executable paths and arbitrary command output out of the session log.
command_reason({exit_status, Status, _}) when is_integer(Status) -> {exit_status, Status};
command_reason(Reason) when is_atom(Reason) -> Reason;
command_reason(Reason) when is_tuple(Reason), tuple_size(Reason) > 0,
                            is_atom(element(1, Reason)) -> element(1, Reason);
command_reason(_) -> command_failed.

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
    %% Publish the phone's physical scale and keyboard policy to the user
    %% manager and clear them again on logout. Leave desktop logins alone.
    PhoneKeys = erm_dm_config:phone_env(),
    ["DISPLAY", "XAUTHORITY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP",
     "XDG_SESSION_DESKTOP", "DESKTOP_SESSION", "XDG_SESSION_ID", "XDG_SEAT",
     "XDG_VTNR", "ERM_SESSION_ID", "ERM_MANAGED_SESSION", "ERM_HLWM_SESSION_TOKEN",
     "ERM_SESSION_OWNER_PID", "ERM_SESSION_OWNER_START" | PhoneKeys].

snapshot(S) ->
    #{phase => S#state.phase, display => S#state.display,
      xauthority_present => S#state.xauthority =/= undefined,
      xorg_alive => is_port(S#state.xorg), xorg_owned => S#state.owns_xorg,
      wm_alive => erm_dm_ops:process_alive(S#state.wm_identity),
      session_scope_cleanup_available => S#state.logind_session =/= undefined,
      user_unit => erm_dm_config:user_unit(),
      runtime_last_error => S#state.runtime_error,
      session_target => erm_dm_config:session_target(),
      session => maps:with([id, label, desktop], S#state.session)}.
exit_reason(_, 0) -> normal;
exit_reason(Process, Status) -> {Process, exit_status, Status}.
hex(Bin) -> lists:flatten([io_lib:format("~2.16.0b", [B]) || <<B>> <= Bin]).
