%%%-------------------------------------------------------------------
%%% @doc Managed MPV process owner using erlexec.
%%%
%%% This module owns the OS MPV process. mpv_ipc should only send JSON IPC
%%% commands after this process has ensured the IPC socket exists.
%%%
%%% All MPV JSON commands should cross this boundary via command/2,3 so a
%%% blocked IPC call cannot wedge the media UI or autoplay worker. In the
%%% default survive_beam mode, command/IPC failures are recovered
%%% non-destructively so an OTP application restart cannot reset live playback.
%%% Explicit restart/0 remains the deliberate destructive recovery path.
%%%
%%% The managed MPV is launched as a hidden audio backend: no standalone MPV
%%% window, no video output, no album-art video surface, and no terminal input.
%%% @end
%%%-------------------------------------------------------------------
-module(erm_mpv_proc).
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").
-include("erm_log.hrl").

-export([
    start_link/0,
    ensure_started/0,
    ensure_started/1,
    restart/0,
    stop/0,
    status/0,
    ipc_path/0,
    command/2,
    command/3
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
-export([direct_mpv_call/3, cached_audio_command/2, encode_mpv_named_command/2,
         socket_status/2, playlist_socket_call/3]).
-endif.

-define(DEFAULT_IPC_PATH, "/tmp/mpv.sock").
-define(SOCKET_WAIT_MS, 5000).
-define(SOCKET_POLL_MS, 100).
-define(STOP_WAIT_MS, 5000).
-define(KILL_WAIT_MS, 1000).
-define(CMD_TIMEOUT_MS, 3000).
-define(IPC_REPLY_TIMEOUT_MS, 1000).
-define(IPC_REPLY_MAX_BYTES, 1048576).
-define(DETACHED_START_WAIT_MS, 5000).
-define(PRESERVE_SOCKET_WAIT_MS, 5000).
-define(LOG_DOMAIN, ?ERM_LOG_DOMAIN_MPV_PROC).
-define(LOG_META, ?ERM_LOG_META(?LOG_DOMAIN)).

-record(st, {
    path = ipc_path(),
    pid = undefined,
    os_pid = undefined,
    detached = false,
    survive_beam = mpv_survive_beam(),
    last_error = undefined,
    systemd_unit = undefined
}).

%% Public API

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

ensure_started() ->
    ensure_started(ipc_path()).

ensure_started(Path0) ->
    Path = normalize_path(Path0),
    call_or_start({ensure_started, Path}, 10000).

restart() ->
    call_or_start(restart, 15000).

stop() ->
    case whereis(?MODULE) of
        undefined -> ok;
        _Pid -> call_or_start(stop, 10000)
    end.

status() ->
    call_or_start(status, 10000).

ipc_path() ->
    getenv_default("MPV_IPC", ?DEFAULT_IPC_PATH).

command(Function, Args) ->
    command(Function, Args, ?CMD_TIMEOUT_MS).

command(Function, Args, Timeout) when
    is_atom(Function),
    is_list(Args),
    Timeout =:= infinity
->
    call_or_start(command_request(Function, Args, Timeout), infinity);
command(Function, Args, Timeout) when
    is_atom(Function),
    is_list(Args),
    is_integer(Timeout),
    Timeout >= 0
->
    call_or_start(command_request(Function, Args, Timeout), Timeout + 7000).

command_request(Function, Args, Timeout) ->
    case get(erm_dj_job_ref) of
        undefined -> {command, Function, Args, Timeout};
        Ref -> {dj_command, Ref, Function, Args, Timeout}
    end.

%% gen_server

init([]) ->
    init_logging(),
    process_flag(trap_exit, true),
    case ensure_exec_started() of
        ok ->
            {ok, #st{}};
        {error, Reason} ->
            {stop, {exec_start_failed, Reason}}
    end.

handle_call({ensure_started, Path}, _From, S0) ->
    S = S0#st{path = Path},
    case ensure_mpv(Path, S) of
        {ok, S1} ->
            {reply, ok, S1};
        {error, Reason, S1} ->
            {reply, {error, Reason}, S1#st{last_error = Reason}}
    end;
handle_call({dj_command, Ref, Function, Args, Timeout}, From, S0) ->
    %% A command may have waited behind another MPV request after its DJ
    %% worker was canceled. Check ownership again at the actual owner boundary.
    case dj_permitted(Ref) of
        false -> {reply, {error, cancelled}, S0};
        true ->
            put(erm_dj_command_ref, Ref),
            try handle_call({command, Function, Args, Timeout}, From, S0)
            after erase(erm_dj_command_ref) end
    end;
handle_call({command, Function, Args, Timeout}, _From, S0) ->
    case ensure_mpv(S0#st.path, S0) of
        {ok, S1} ->
            case bounded_mpv_call(Function, Args, Timeout, S1#st.path) of
                {ok, Reply} ->
                    {reply, Reply, S1#st{last_error = undefined}};
                {error, Reason = {mpv_command_timeout, _Function, _Timeout}} ->
                    %% A BEAM/application restart must never turn a transient
                    %% IPC timeout into an audible playback restart. In
                    %% survive_beam mode recovery is deliberately
                    %% non-destructive: re-probe/adopt the existing backend and
                    %% only start a new MPV after the old OS process is proven
                    %% gone. Explicit restart/0 remains destructive by design.
                    self() ! {recover_mpv, Reason},
                    {reply, {error, Reason}, S1#st{last_error = Reason}};
                {error, Reason} ->
                    {reply, {error, Reason}, S1#st{last_error = Reason}}
            end;
        {error, Reason, S1} ->
            {reply, {error, {mpv_unavailable, Reason}}, S1#st{last_error = Reason}}
    end;
handle_call(restart, _From, S0) ->
    case restart_mpv(manual_restart, S0) of
        {ok, S1} ->
            {reply, ok, S1};
        {error, Reason, S1} ->
            {reply, {error, Reason}, S1}
    end;
handle_call(stop, _From, S0) ->
    {Reply, S1} = stop_mpv(S0),
    {reply, Reply, S1};
handle_call(status, _From, S) ->
    SocketAlive = socket_alive(S#st.path),
    ManagedAlive = managed_alive(S),
    Reply = #{
        path => S#st.path,
        pid => S#st.pid,
        os_pid => S#st.os_pid,
        managed_alive => ManagedAlive,
        socket_alive => SocketAlive,
        available => SocketAlive,
        owned => S#st.os_pid =/= undefined orelse S#st.detached,
        detached => S#st.detached,
        systemd_unit => S#st.systemd_unit,
        survive_beam => S#st.survive_beam,
        preserve_live_playback => S#st.survive_beam,
        pid_file => mpv_pid_file(S#st.path),
        pid_file_os_pid => pidfile_status(S#st.path),
        hidden_gui => true,
        video => disabled,
        %% Plugin discovery only.  Live D-Bus registration must be checked on
        %% the desktop user's session bus (see erm_mpris:status/0).
        mpris => erm_mpris:status(),
        healthy => (ManagedAlive andalso SocketAlive) orelse
            (S#st.os_pid =:= undefined andalso SocketAlive),
        last_error => S#st.last_error
    },
    {reply, Reply, S};
handle_call(_Req, _From, S) ->
    {reply, ok, S}.

handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(
    {'DOWN', OsPid, process, Pid, Reason},
    S = #st{
        os_pid = OsPid,
        pid = Pid,
        path = Path
    }
) ->
    ?LOG_WARNING("Managed MPV exited os_pid=~p pid=~p reason=~p", [OsPid, Pid, Reason], ?LOG_META),
    safe_delete_socket(Path),
    {noreply, S#st{
        pid = undefined,
        os_pid = undefined,
        detached = false,
        last_error = {managed_mpv_down, Reason}
    }};
handle_info({'EXIT', Pid, Reason}, S = #st{pid = Pid, path = Path}) ->
    ?LOG_WARNING("Managed MPV linked process exited pid=~p reason=~p", [Pid, Reason], ?LOG_META),
    safe_delete_socket(Path),
    {noreply, S#st{
        pid = undefined,
        os_pid = undefined,
        detached = false,
        last_error = {managed_mpv_exit, Reason}
    }};
handle_info({restart_mpv, Reason}, S0 = #st{survive_beam = true}) ->
    %% Compatibility with any queued recovery message from an older code
    %% version: never destructively restart a live survive_beam session.
    self() ! {recover_mpv, Reason},
    {noreply, S0};
handle_info({restart_mpv, Reason}, S0) ->
    case restart_mpv(Reason, S0) of
        {ok, S1} ->
            {noreply, S1#st{last_error = Reason}};
        {error, RestartReason, S1} ->
            ?LOG_WARNING("MPV restart failed after ~p: ~p", [Reason, RestartReason], ?LOG_META),
            {noreply, S1#st{last_error = {Reason, RestartReason}}}
    end;
handle_info({recover_mpv, Reason}, S0) ->
    case ensure_mpv(S0#st.path, S0) of
        {ok, S1} ->
            ?LOG_INFO("MPV recovered without restarting playback after ~p", [Reason], ?LOG_META),
            {noreply, S1#st{last_error = undefined}};
        {error, RecoverReason, S1} ->
            ?LOG_WARNING(
                "MPV non-destructive recovery pending after ~p: ~p",
                [Reason, RecoverReason],
                ?LOG_META
            ),
            {noreply, S1#st{last_error = {Reason, RecoverReason}}}
    end;
handle_info({'EXIT', Pid, Reason}, State) ->
    ?LOG_WARNING(
        "Ignoring EXIT from unrelated process pid=~p reason=~p",
        [Pid, Reason]
    ),
    {noreply, State};
handle_info(Msg, S) ->
    ?LOG_DEBUG("Unhandled erm_mpv_proc message: ~p", [Msg], ?LOG_META),
    {noreply, S}.

terminate(Reason, S) ->
    _ = terminate_mpv(Reason, S),
    ok.

code_change(_OldVsn, S, _Extra) ->
    {ok, S}.

%% Internal

init_logging() ->
    _ = erm_log:ensure_handler(),
    erm_log:set_process_domain(?LOG_DOMAIN).

call_or_start(Req, Timeout) ->
    case whereis(?MODULE) of
        undefined ->
            case start_link() of
                {ok, _Pid} ->
                    safe_call(Req, Timeout);
                {error, {already_started, _Pid}} ->
                    safe_call(Req, Timeout);
                {error, Reason} ->
                    {error, Reason}
            end;
        _Pid ->
            safe_call(Req, Timeout)
    end.

safe_call(Req, Timeout) ->
    try gen_server:call(?MODULE, Req, Timeout) of
        Reply ->
            Reply
    catch
        exit:Reason ->
            {error, {erm_mpv_proc_unavailable, Reason}}
    end.

ensure_exec_started() ->
    ensure_shell_env(),
    try application:ensure_all_started(erlexec) of
        {ok, _Apps} ->
            ok;
        {error, {already_started, _App}} ->
            ok;
        {error, Reason} ->
            {error, Reason};
        Other ->
            {error, {unexpected_erlexec_start_reply, Other}}
    catch
        Class:CatchReason:Stacktrace ->
            {error, {exception, Class, CatchReason, Stacktrace}}
    end.

ensure_shell_env() ->
    case os:getenv("SHELL") of
        false -> os:putenv("SHELL", "/bin/sh");
        "" -> os:putenv("SHELL", "/bin/sh");
        _ -> ok
    end.

ensure_mpv(Path, S) ->
    case {managed_alive(S), socket_alive(Path)} of
        {true, true} ->
            {ok, S#st{last_error = undefined}};
        {true, false} ->
            preserve_live_backend(Path, S);
        %% Something already owns the socket. Do not delete it.
        {false, true} ->
            ?LOG_INFO(
                "MPV IPC socket already alive at ~s; adopting existing MPV", [Path], ?LOG_META
            ),
            {ok, adopt_external_mpv(Path, S)};
        {false, false} ->
            adopt_surviving_or_start(Path, S)
    end.

%% Preserve a live detached backend even if its IPC socket is briefly
%% unavailable while the OTP application is being stopped/started. Restarting
%% a still-running MPV here would reset the track/position and create exactly
%% the playback interruption survive_beam is intended to avoid.
preserve_live_backend(Path, S = #st{survive_beam = true}) ->
    case wait_for_socket(Path, ?PRESERVE_SOCKET_WAIT_MS) of
        ok ->
            {ok, S#st{last_error = undefined}};
        {error, timeout} ->
            {error, {mpv_ipc_temporarily_unavailable, Path}, S}
    end;
preserve_live_backend(Path, S) ->
    ?LOG_WARNING(
        "Managed MPV pid=~p os_pid=~p is alive but IPC socket ~s is unavailable; restarting",
        [S#st.pid, S#st.os_pid, Path],
        ?LOG_META
    ),
    case restart_mpv({managed_mpv_socket_unavailable, Path}, S) of
        {ok, S1} -> {ok, S1};
        {error, Reason, S1} -> {error, Reason, S1}
    end.

adopt_surviving_or_start(Path, S = #st{survive_beam = true}) ->
    case pidfile_status(Path) of
        OsPid when is_integer(OsPid) ->
            ?LOG_NOTICE(
                "Found surviving MPV os_pid=~p with IPC temporarily unavailable; waiting instead of restarting playback",
                [OsPid],
                ?LOG_META
            ),
            case wait_for_socket(Path, ?PRESERVE_SOCKET_WAIT_MS) of
                ok ->
                    {ok, adopt_external_mpv(Path, S)};
                {error, timeout} ->
                    {error, {surviving_mpv_ipc_unavailable, OsPid, Path}, S#st{
                        os_pid = OsPid, detached = true
                    }}
            end;
        _ ->
            start_managed_mpv(Path, S)
    end;
adopt_surviving_or_start(Path, S) ->
    start_managed_mpv(Path, S).

start_managed_mpv(Path, S) ->
    case os:find_executable("mpv") of
        false ->
            {error, mpv_not_found, S#st{last_error = mpv_not_found}};
        Mpv ->
            Cmd = hidden_mpv_command(Mpv, Path),
            case {S#st.survive_beam, erm_mpv_service:enabled()} of
                {true, true} ->
                    start_systemd_mpv(Path, Cmd, S);
                {true, false} ->
                    safe_delete_socket(Path),
                    start_detached_mpv(Path, Cmd, S);
                {false, _} ->
                    safe_delete_socket(Path),
                    start_erlexec_mpv(Path, Cmd, S)
            end
    end.

start_systemd_mpv(Path, Cmd, S) ->
    %% ensure/2 first checks for an existing user unit. A temporarily missing
    %% IPC socket is not permission to reset a track or launch another MPV.
    case erm_mpv_service:ensure(Path, Cmd) of
        {ok, Unit, OsPid} ->
            S1 = S#st{path = Path, pid = undefined, os_pid = OsPid,
                      detached = true, systemd_unit = Unit},
            case wait_for_socket(Path, ?SOCKET_WAIT_MS) of
                ok ->
                    ?LOG_INFO("MPV user service ready unit=~s os_pid=~p ipc=~s", [Unit, OsPid, Path], ?LOG_META),
                    {ok, S1#st{last_error = undefined}};
                {error, Reason} ->
                    {error, {mpv_unit_ipc_not_ready, Unit, Path, Reason}, S1}
            end;
        {error, Reason} ->
            {error, Reason, S#st{last_error = Reason}}
    end.

start_erlexec_mpv(Path, Cmd, S) ->
    LogFun =
        fun(Stream, OsPid0, Data) ->
            ?LOG_DEBUG("mpv(~p) ~p: ~ts", [OsPid0, Stream, safe_text(Data)], ?LOG_META)
        end,

    Opts = [
        monitor,
        {stdin, null},
        {stdout, LogFun},
        {stderr, LogFun},
        {group, 0},
        kill_group,
        {kill_timeout, 3}
    ],

    case safe_exec_run(Cmd, Opts) of
        {ok, Pid, OsPid} ->
            ?LOG_INFO(
                "Started managed MPV os_pid=~p pid=~p ipc=~s", [OsPid, Pid, Path], ?LOG_META
            ),
            S1 = S#st{
                path = Path,
                pid = Pid,
                os_pid = OsPid,
                detached = false,
                last_error = undefined
            },
            case wait_for_socket(Path, ?SOCKET_WAIT_MS) of
                ok ->
                    {ok, S1};
                {error, Reason} ->
                    {_StopReply, S2} = stop_mpv(S1),
                    {error, {mpv_ipc_socket_not_ready, Path, Reason}, S2}
            end;
        {error, Reason} ->
            {error, {mpv_start_failed, Reason}, S#st{last_error = Reason}};
        Other ->
            {error, {unexpected_exec_run_reply, Other}, S#st{last_error = Other}}
    end.

start_detached_mpv(Path, Cmd, S) ->
    PidFile = mpv_pid_file(Path),
    LogFile = mpv_log_file(Path),
    _ = filelib:ensure_dir(PidFile),
    _ = filelib:ensure_dir(LogFile),
    safe_delete_file(PidFile),
    ShellCommand = detached_shell_command(Cmd, PidFile, LogFile),
    _ = os:cmd(ShellCommand),
    case wait_for_socket(Path, ?DETACHED_START_WAIT_MS) of
        ok ->
            OsPid = pidfile_status(Path),
            ?LOG_INFO(
                "Started detached MPV os_pid=~p ipc=~s pid_file=~s log_file=~s; survives BEAM restarts",
                [OsPid, Path, PidFile, LogFile],
                ?LOG_META
            ),
            {ok, S#st{
                path = Path,
                pid = undefined,
                os_pid = normalize_pid_status(OsPid),
                detached = true,
                last_error = undefined
            }};
        {error, Reason} ->
            {error, {mpv_detached_socket_not_ready, Path, Reason}, S#st{last_error = Reason}}
    end.

hidden_mpv_command(Mpv, Path) ->
    %% Run MPV as a headless media backend controlled by the gtkgs UI.
    %% --no-video is intentional: without it, loading a video file can still
    %% create a native MPV window even when --force-window=no is set.
    [
        Mpv,
        "--idle=yes",
        "--keep-open=yes",
        "--prefetch-playlist=yes",
        "--gapless-audio=weak",
        "--force-window=no",
        "--no-video",
        "--audio-display=no",
        "--osc=no",
        "--no-terminal",
        "--input-terminal=no",
        "--input-ipc-server=" ++ Path
    ] ++ erm_mpris:mpv_args().

restart_mpv(Reason, S = #st{systemd_unit = Unit, path = Path}) when Unit =/= undefined ->
    case stop_mpv(S) of
        {ok, Stopped} -> start_managed_mpv(Path, Stopped#st{last_error = Reason});
        {{error, StopReason}, Failed} -> {error, StopReason, Failed}
    end;
restart_mpv(Reason, S = #st{os_pid = undefined, path = Path}) ->
    case socket_alive(Path) of
        true ->
            case takeover_external_socket() of
                true ->
                    ?LOG_WARNING(
                        "Taking over live external MPV socket ~s after ~p",
                        [Path, Reason],
                        ?LOG_META
                    ),
                    _ = best_effort(fun() -> send_mpv_command(Path, [<<"quit">>]) end),
                    _ = wait_for_socket_gone(Path, 1500),
                    safe_delete_socket(Path),
                    start_managed_mpv(Path, S#st{last_error = Reason});
                false ->
                    %% This is an external MPV/socket. Do not delete or kill something
                    %% not started through this worker unless explicitly configured.
                    {error, {external_mpv_socket_alive, Path, Reason}, S#st{last_error = Reason}}
            end;
        false ->
            start_managed_mpv(Path, S#st{last_error = Reason})
    end;
restart_mpv(Reason, S0) ->
    ?LOG_WARNING("Restarting managed MPV session: ~p", [Reason], ?LOG_META),
    {_Reply, S1} = stop_mpv(S0),
    start_managed_mpv(S1#st.path, S1#st{last_error = Reason}).

stop_mpv(S = #st{systemd_unit = Unit, path = Path}) when Unit =/= undefined ->
    case erm_mpv_service:stop(Unit) of
        ok ->
            safe_delete_socket(Path),
            {ok, S#st{pid = undefined, os_pid = undefined, detached = false,
                      systemd_unit = undefined, last_error = undefined}};
        {error, Reason} -> {{error, Reason}, S#st{last_error = Reason}}
    end;
stop_mpv(S = #st{detached = true}) ->
    stop_detached_mpv(S);
stop_mpv(S = #st{os_pid = undefined, path = Path}) ->
    %% If no owned OS process exists, do not delete a live external socket.
    case socket_alive(Path) of
        true -> ok;
        false -> safe_delete_socket(Path)
    end,
    {ok, S#st{pid = undefined, os_pid = undefined, detached = false}};
stop_mpv(S = #st{os_pid = OsPid, pid = Pid, path = Path}) ->
    %% Ask MPV to quit through IPC first so normal player shutdown can flush
    %% state before erlexec escalates to process termination.
    _ = best_effort(fun() -> send_mpv_command(Path, [<<"quit">>]) end),
    StopReply = safe_exec_stop(OsPid),
    DownReply0 = wait_for_down(OsPid, Pid, ?STOP_WAIT_MS),
    DownReply =
        case DownReply0 of
            timeout ->
                ?LOG_WARNING(
                    "MPV os_pid=~p did not stop cleanly; forcing SIGKILL", [OsPid], ?LOG_META
                ),
                _ = safe_exec_kill(OsPid, 9),
                wait_for_down(OsPid, Pid, ?KILL_WAIT_MS);
            Other ->
                Other
        end,
    safe_delete_socket(Path),
    safe_delete_file(mpv_pid_file(Path)),
    S1 = S#st{pid = undefined, os_pid = undefined, detached = false},
    case {StopReply, DownReply} of
        {{error, Reason}, timeout} ->
            {{error, {mpv_stop_failed, Reason}}, S1#st{last_error = Reason}};
        {_Stop, timeout} ->
            {{error, {mpv_stop_timeout, OsPid}}, S1#st{last_error = {mpv_stop_timeout, OsPid}}};
        _ ->
            {ok, S1#st{last_error = undefined}}
    end.

terminate_mpv(_Reason, S = #st{survive_beam = true, path = Path}) ->
    ?LOG_NOTICE(
        "Leaving MPV backend alive across BEAM termination path=~s os_pid=~p detached=~p",
        [Path, S#st.os_pid, S#st.detached],
        ?LOG_META
    ),
    ok;
terminate_mpv(_Reason, S) ->
    _ = stop_mpv(S),
    ok.

stop_detached_mpv(S = #st{path = Path, os_pid = OsPid}) ->
    _ = best_effort(fun() -> send_mpv_command(Path, [<<"quit">>]) end),
    StopReply =
        case wait_for_socket_gone(Path, ?STOP_WAIT_MS) of
            ok ->
                ok;
            {error, timeout} ->
                force_detached_mpv_stop(OsPid, Path)
        end,
    safe_delete_socket(Path),
    safe_delete_file(mpv_pid_file(Path)),
    S1 = S#st{pid = undefined, os_pid = undefined, detached = false},
    case StopReply of
        ok -> {ok, S1#st{last_error = undefined}};
        {error, Reason} -> {{error, Reason}, S1#st{last_error = Reason}}
    end.

force_detached_mpv_stop(undefined, Path) ->
    case socket_alive(Path) of
        true -> {error, {mpv_detached_stop_timeout, unknown_pid, Path}};
        false -> ok
    end;
force_detached_mpv_stop(OsPid, Path) when is_integer(OsPid) ->
    _ = signal_os_pid(OsPid, term),
    case wait_for_os_pid_gone(OsPid, ?KILL_WAIT_MS) of
        ok ->
            ok;
        {error, timeout} ->
            ?LOG_WARNING(
                "Detached MPV os_pid=~p did not stop after SIGTERM; forcing SIGKILL",
                [OsPid],
                ?LOG_META
            ),
            _ = signal_os_pid(OsPid, kill),
            case wait_for_os_pid_gone(OsPid, ?KILL_WAIT_MS) of
                ok -> ok;
                {error, timeout} -> {error, {mpv_detached_stop_timeout, OsPid, Path}}
            end
    end.

bounded_mpv_call(Function, Args, infinity, Path) ->
    permitted_mpv_call(get(erm_dj_command_ref), Function, Args, Path);
bounded_mpv_call(Function, Args, Timeout, Path) when is_integer(Timeout), Timeout >= 0 ->
    Parent = self(),
    Ref = make_ref(),
    DjRef = get(erm_dj_command_ref),
    {Worker, MonitorRef} = spawn_monitor(fun() ->
        put(erm_dj_command_ref, DjRef),
        Parent ! {Ref, permitted_mpv_call(DjRef, Function, Args, Path)}
    end),
    receive
        {Ref, Result} ->
            _ = erlang:demonitor(MonitorRef, [flush]),
            Result;
        {'DOWN', MonitorRef, process, Worker, Reason} ->
            {error, {mpv_command_worker_down, Function, Reason}}
    after Timeout ->
        exit(Worker, kill),
        _ = erlang:demonitor(MonitorRef, [flush]),
        {error, {mpv_command_timeout, Function, Timeout}}
    end.

permitted_mpv_call(DjRef, Function, Args, Path) ->
    case dj_permitted(DjRef) of
        true -> safe_mpv_call(Function, Args, Path);
        false -> {error, cancelled}
    end.
dj_permitted(undefined) -> true;
dj_permitted(Ref) ->
    try erm_dj_session:permit(Ref) catch _:_ -> false end.

safe_mpv_call(Function, Args, Path) ->
    case direct_mpv_call(Function, Args, Path) of
        unsupported -> fallback_mpv_ipc_call(Function, Args);
        Result -> Result
    end.

%% The owner can execute the common media commands itself. This keeps the UI
%% working even when an older mpv_ipc module still builds JSON with Erlang
%% string lists such as #{"command" => ["set", "volume", 73]}, which crashes
%% jsx_encoder. Unknown commands still fall back to mpv_ipc for compatibility.
direct_mpv_call(connect, [Path0], _OwnerPath) ->
    connect_socket(normalize_path(Path0));
direct_mpv_call(load_cached_audio, [File, Format], Path) ->
    %% ECDJ only supplies hash-verified local audio. Force the expected audio
    %% demuxer and disable nested references so disguised playlists cannot
    %% turn this local-only boundary into a network fetch. Named loadfile
    %% arguments avoid the positional index added in mpv 0.38.
    case cached_audio_command(File, Format) of
        {ok, Command} -> send_mpv_named_command(Path, Command);
        Error -> Error
    end;
direct_mpv_call(stage_file, [Current, File, Format], Path) when is_integer(Current) ->
    case staged_audio_command(File, Format) of
        {ok, Command} ->
            with_playlist(Path, stage_file, [Current, Command]);
        Error -> Error
    end;
direct_mpv_call(discard_next, [Id, File], Path) when is_integer(Id), (is_binary(File) orelse is_list(File)) ->
    with_playlist(Path, discard_next, [Id, File]);
direct_mpv_call(advance_next, [Current, Next], Path) when is_integer(Current), is_integer(Next), Current =/= Next ->
    with_playlist(Path, advance_next, [Current, Next]);
direct_mpv_call(load_file, [File], Path) ->
    send_mpv_command(Path, [<<"loadfile">>, File, <<"replace">>]);
direct_mpv_call(load_list, [File], Path) ->
    send_mpv_command(Path, [<<"loadlist">>, File, <<"replace">>]);
direct_mpv_call(replace_playlist_tail, [], Path) ->
    %% Keep the current entry and remove only future/past queue entries.
    send_mpv_command(Path, [<<"playlist-clear">>]);
direct_mpv_call(replace_playlist_tail, [File], Path) ->
    %% Keep MPV's current entry playing at its existing time/pause state.
    %% playlist-clear removes the surrounding queue while retaining the current
    %% file; loadlist append then installs the newly randomized future tail.
    case send_mpv_command(Path, [<<"playlist-clear">>]) of
        {ok, _} ->
            send_mpv_command(Path, [<<"loadlist">>, File, <<"append">>]);
        {error, _Reason} = Error ->
            Error
    end;
direct_mpv_call(toggle_pause, [], Path) ->
    send_mpv_command(Path, [<<"cycle">>, <<"pause">>]);
direct_mpv_call(play, [], Path) ->
    send_mpv_command(Path, [<<"set_property">>, <<"pause">>, false]);
direct_mpv_call(pause, [], Path) ->
    send_mpv_command(Path, [<<"set_property">>, <<"pause">>, true]);
direct_mpv_call(stop, [], Path) ->
    send_mpv_command(Path, [<<"stop">>]);
direct_mpv_call(quit, [], Path) ->
    send_mpv_command(Path, [<<"quit">>]);
direct_mpv_call(get_property, [Property], Path) ->
    send_mpv_command(Path, [<<"get_property">>, json_property(Property)]);
direct_mpv_call(status, [], Path) ->
    {ok, {ok, mpv_status(Path)}};
direct_mpv_call(set_volume, [Volume0], Path) when is_integer(Volume0); is_float(Volume0) ->
    Volume = clamp_number(Volume0, 0, 100),
    send_mpv_command(Path, [<<"set_property">>, <<"volume">>, Volume]);
direct_mpv_call(seek_percent, [Percent0], Path) when is_integer(Percent0); is_float(Percent0) ->
    Percent = clamp_number(Percent0, 0, 100),
    send_mpv_command(Path, [<<"seek">>, Percent, <<"absolute-percent">>]);
direct_mpv_call(_Function, _Args, _Path) ->
    unsupported.

%% The snapshot and mutation share a connection. Playlist IDs belong to a
%% single mpv process and can be reused after a player restart.
with_playlist(Path, Operation, Args) ->
    with_ipc_socket(normalize_path(Path), fun(Sock) ->
        playlist_socket_call(Operation, Args, Sock)
    end).

%% Keep the playlist protocol independent of the socket address family, so
%% transition races can also be tested on hosts which disallow Unix listeners.
playlist_socket_call(stage_file, [Current, Command], Sock) ->
    read_playlist(Sock, fun(Playlist) ->
        case lists:reverse(Playlist) of
            [#{<<"id">> := Current, <<"current">> := true} | _] ->
                append_audio(Sock, Current, Command);
            _ -> {error, playback_changed}
        end
    end);
playlist_socket_call(discard_next, [Id, File], Sock) ->
    read_playlist(Sock, fun(Playlist) ->
        discard_entry(Sock, Id, unicode:characters_to_binary(File), Playlist)
    end);
playlist_socket_call(advance_next, [Current, Next], Sock) ->
    read_playlist(Sock, fun(Playlist) ->
        case {entry_position(Current, Playlist, 0), entry_position(Next, Playlist, 0)} of
            {_, {_, #{<<"current">> := true}}} -> {ok, ok};
            {{Index, #{<<"current">> := true}}, {NextIndex, _}} when NextIndex =:= Index + 1 ->
                %% An explicit index also selects the right track if EOF occurs
                %% just after this snapshot. playlist-next could skip it twice.
                select_adjacent(Sock, Current, Index, Next, NextIndex);
            _ -> {error, playback_changed}
        end
    end).

read_playlist(Sock, Fun) ->
    case playlist_command(Sock, [<<"get_property">>, <<"playlist">>]) of
        {ok, {ok, Playlist}} when is_list(Playlist) -> Fun(Playlist);
        {ok, _} -> {error, invalid_playlist};
        Error -> Error
    end.

playlist_command(Sock, Command) ->
    Id = erlang:unique_integer([positive, monotonic]),
    Payload = encode_mpv_named_command(Command, Id),
    socket_request(Sock, Payload, Id, ?IPC_REPLY_TIMEOUT_MS).

discard_entry(Sock, Id, File, Playlist) ->
    case entry_position(Id, Playlist, 0) of
        {_, #{<<"current">> := true}} -> {ok, ok};
        {_, #{<<"playing">> := true}} -> {ok, ok};
        %% mpv only accepts an index for removal. Validate the ID, file and
        %% both activity flags on this socket immediately before dispatch.
        {Index, #{<<"filename">> := File}} -> playlist_command(Sock, [<<"playlist-remove">>, Index]);
        _ -> {ok, ok}
    end.

select_adjacent(Sock, Current, Index, Next, NextIndex) ->
    %% mpv can reach EOF independently of the owner process. Expand the
    %% property name at command execution so a reordered queue or a completed
    %% transition cannot restart the playing file. Only integers enter it.
    Guard = iolist_to_binary(io_lib:format(
        "${?playlist/~B/current==yes:${?playlist/~B/id==~B:${?playlist/~B/id==~B:playlist-pos}}}",
        [Index, Index, Current, NextIndex, Next])),
    case playlist_command(Sock, [<<"expand-properties">>, <<"set">>, Guard, integer_to_binary(NextIndex)]) of
        {ok, ok} = Ok -> Ok;
        {error, {mpv_error, _, _}} ->
            read_playlist(Sock, fun(Entries) ->
                case entry_position(Next, Entries, 0) of
                    {_, #{<<"current">> := true}} -> {ok, ok};
                    _ -> {error, playback_changed}
                end
            end);
        Error -> Error
    end.

entry_position(Id, [#{<<"id">> := Id} = Entry | _], Index) -> {Index, Entry};
entry_position(Id, [_ | Rest], Index) -> entry_position(Id, Rest, Index + 1);
entry_position(_, [], _) -> missing.

staged_audio_command(File, local) when is_binary(File); is_list(File) ->
    case filename:pathtype(File) of
        absolute -> {ok, #{<<"name">> => <<"loadfile">>, <<"url">> => unicode:characters_to_binary(File),
                           <<"flags">> => <<"append">>}};
        _ -> {error, invalid_local_audio}
    end;
staged_audio_command(File, Format) ->
    case cached_audio_command(File, Format) of
        {ok, Command} -> {ok, Command#{<<"flags">> => <<"append">>}};
        Error -> Error
    end.

append_audio(Sock, Current, Command) ->
    case dj_permitted(get(erm_dj_command_ref)) of
        false -> {error, cancelled};
        true ->
            case playlist_command(Sock, Command) of
                {ok, {ok, #{<<"playlist_entry_id">> := Id}}} when is_integer(Id) ->
                    stage_result(Sock, Id, maps:get(<<"url">>, Command));
                {ok, ok} ->
                    %% Older players acknowledge loadfile without returning an
                    %% entry ID. Verify the new path immediately after its anchor.
                    File = maps:get(<<"url">>, Command),
                    read_playlist(Sock, fun(Playlist) ->
                        case lists:reverse(Playlist) of
                            [#{<<"id">> := Id, <<"filename">> := File}, #{<<"id">> := Current} | _]
                              when is_integer(Id), Id =/= Current -> stage_result(Sock, Id, File);
                            _ -> {error, playback_changed}
                        end
                    end);
                {ok, _} -> {error, invalid_playlist};
                Error -> Error
            end
    end.

stage_result(Sock, Id, File) ->
    case dj_permitted(get(erm_dj_command_ref)) of
        %% A surviving MPV may have been launched with a different default.
        %% Bare append still works if its build lacks proactive demux prefetch.
        true -> playlist_command(Sock, [<<"set_property">>, <<"prefetch-playlist">>, true]);
        false -> read_playlist(Sock, fun(Playlist) -> discard_entry(Sock, Id, File, Playlist) end)
    end,
    %% Always return the ID once known. The session also cleans up late
    %% successes if ownership changes after this last permit check.
    {ok, {ok, Id}}.

cached_audio_command(File0, Format) when is_binary(Format) ->
    File = normalize_path(File0),
    case filename:pathtype(File)=:=absolute andalso
         lists:member(Format,[<<"mp3">>,<<"flac">>,<<"ogg">>,<<"wav">>,<<"mov">>]) of
        true ->
            {ok,#{<<"name">>=><<"loadfile">>,<<"url">>=>unicode:characters_to_binary(File),
                  <<"flags">>=><<"replace">>,
                  <<"options">>=>#{<<"demuxer">>=><<"lavf">>,
                    <<"demuxer-lavf-format">>=>Format,
                    <<"access-references">>=><<"no">>,<<"autoload-files">>=><<"no">>,
                    <<"ytdl">>=><<"no">>,
                    <<"demuxer-lavf-o">>=><<"protocol_whitelist=file">>}}};
        false -> {error,invalid_cached_audio}
    end;
cached_audio_command(_,_) -> {error,invalid_cached_audio}.

send_mpv_named_command(Path0, Command) ->
    Path = normalize_path(Path0),
    RequestId = erlang:unique_integer([positive,monotonic]),
    Payload=encode_mpv_named_command(Command,RequestId),
    send_ipc_request(Path,Payload,RequestId,?IPC_REPLY_TIMEOUT_MS).

encode_mpv_named_command(Command,RequestId) ->
    [jsx:encode(#{<<"command">>=>Command,<<"request_id">>=>RequestId}),<<"\n">>].

send_mpv_command(Path0, Args0) ->
    Path = normalize_path(Path0),
    Args = [json_arg(Arg) || Arg <- Args0],
    RequestId = erlang:unique_integer([positive, monotonic]),
    Payload = [
        jsx:encode(#{<<"command">> => Args, <<"request_id">> => RequestId}),
        <<"\n">>
    ],
    send_ipc_request(Path, Payload, RequestId, ?IPC_REPLY_TIMEOUT_MS).

connect_socket(Path) ->
    case gen_tcp:connect({local, Path}, 0, [binary, {active, false}], 1000) of
        {ok, Sock} ->
            gen_tcp:close(Sock),
            {ok, self()};
        {error, Reason} ->
            {error, {mpv_ipc_connect_failed, Path, Reason}}
    end.

send_ipc_request(Path, Payload0, RequestId, RecvTimeout) ->
    with_ipc_socket(Path, fun(Sock) ->
        case socket_request(Sock, Payload0, RequestId, RecvTimeout) of
            {error, {mpv_ipc_send_failed, Reason}} -> {error, {mpv_ipc_send_failed, Path, Reason}};
            Result -> Result
        end
    end).

with_ipc_socket(Path, Fun) ->
    try gen_tcp:connect({local, Path}, 0, [binary, {active, false}], 1000) of
        {ok, Sock} ->
            try Fun(Sock) after gen_tcp:close(Sock) end;
        {error, ConnectReason} ->
            {error, {mpv_ipc_connect_failed, Path, ConnectReason}}
    catch
        Class:CatchReason:Stacktrace ->
            {error, {exception, Class, CatchReason, Stacktrace}}
    end.

socket_request(Sock, Payload, RequestId, RecvTimeout) ->
    case gen_tcp:send(Sock, Payload) of
        ok -> recv_request_reply(Sock, RequestId, RecvTimeout, <<>>, 0);
        {error, Reason} -> {error, {mpv_ipc_send_failed, Reason}}
    end.

recv_request_reply(_Sock, RequestId, _Timeout, _Acc, Bytes) when Bytes > ?IPC_REPLY_MAX_BYTES ->
    {error, {mpv_ipc_reply_too_large, RequestId, Bytes}};
recv_request_reply(Sock, RequestId, Timeout, Acc0, Bytes0) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, Chunk} ->
            Acc = <<Acc0/binary, Chunk/binary>>,
            case find_request_reply(Acc, RequestId) of
                {ok, ReplyMap} ->
                    mpv_reply_result(ReplyMap);
                incomplete ->
                    recv_request_reply(Sock, RequestId, Timeout, Acc, Bytes0 + byte_size(Chunk))
            end;
        {error, timeout} ->
            {error, {mpv_ipc_reply_timeout, RequestId}};
        {error, closed} ->
            {error, {mpv_ipc_closed_before_reply, RequestId}};
        {error, RecvReason} ->
            {error, {mpv_ipc_recv_failed, RecvReason}}
    end.

find_request_reply(Bin, RequestId) when is_binary(Bin) ->
    Lines = binary:split(Bin, <<"\n">>, [global]),
    find_request_reply_lines(Lines, RequestId).

find_request_reply_lines([], _RequestId) ->
    incomplete;
find_request_reply_lines([<<>> | Rest], RequestId) ->
    find_request_reply_lines(Rest, RequestId);
find_request_reply_lines([Line | Rest], RequestId) ->
    case decode_mpv_line(Line) of
        {ok, #{<<"request_id">> := RequestId} = Reply} -> {ok, Reply};
        _Other -> find_request_reply_lines(Rest, RequestId)
    end.

decode_mpv_line(Line) ->
    try jsx:decode(Line, [return_maps]) of
        Map when is_map(Map) -> {ok, Map};
        Other -> {error, {bad_mpv_reply, Other}}
    catch
        _:_ -> skip
    end.

mpv_reply_result(#{<<"error">> := Error} = Reply) when
    Error =:= <<"success">>; Error =:= "success"
->
    case maps:find(<<"data">>, Reply) of
        {ok, null} -> {ok, ok};
        {ok, Data} -> {ok, {ok, normalize_json_value(Data)}};
        error -> {ok, ok}
    end;
mpv_reply_result(#{<<"error">> := Error} = Reply) ->
    {error,
        {mpv_error, normalize_json_value(Error),
            normalize_json_value(maps:get(<<"data">>, Reply, undefined))}};
mpv_reply_result(Reply) ->
    {error, {bad_mpv_reply, Reply}}.

mpv_status(Path) ->
    Deadline = erlang:monotonic_time(millisecond) + ?IPC_REPLY_TIMEOUT_MS,
    Options = [binary, {active, false}, {packet, line}, {packet_size, ?IPC_REPLY_MAX_BYTES}],
    case gen_tcp:connect({local, Path}, 0, Options, ?IPC_REPLY_TIMEOUT_MS) of
        {ok, Socket} ->
            try socket_status(Socket, Deadline) after gen_tcp:close(Socket) end;
        {error, Why} ->
            Errors = maps:from_keys(playback_fields(), {error, {mpv_ipc_connect_failed, Path, Why}}),
            Errors#{listening_media => #{}}
    end.

playback_fields() -> [idle_active, pause, path, percent_pos, time_pos, duration, volume].

socket_status(Socket, Deadline) ->
    %% One bounded IPC round-trip for transport, selected tags and decoder format.
    %% Bracket the sample with the path so a playlist advance cannot attach
    %% the previous recording's artwork or tags to the next one.
    Properties = [
        {first_path, <<"path">>}, {idle_active, <<"idle-active">>}, {pause, <<"pause">>},
        {percent_pos, <<"percent-pos">>}, {time_pos, <<"time-pos">>}, {duration, <<"duration">>},
        {volume, <<"volume">>}, {title, <<"metadata/by-key/title">>},
        {artist, <<"metadata/by-key/artist">>}, {album, <<"metadata/by-key/album">>},
        {date, <<"metadata/by-key/date">>}, {genre, <<"metadata/by-key/genre">>},
        {codec, <<"current-tracks/audio/codec">>}, {bitrate, <<"current-tracks/audio/demux-bitrate">>},
        {audio_index, <<"current-tracks/audio/ff-index">>},
        {external_audio, <<"current-tracks/audio/external">>},
        {audio_pts, <<"audio-pts">>}, {speed, <<"speed">>},
        {seeking, <<"seeking">>}, {buffering, <<"paused-for-cache">>},
        {eof, <<"eof-reached">>},
        {sample_rate, <<"audio-params/samplerate">>},
        {channels, <<"audio-params/hr-channels">>}, {path, <<"path">>}
    ],
    Indexed = lists:enumerate(Properties),
    Pending = maps:from_list([{I, K} || {I, {K, _}} <- Indexed]),
    Payload = [[jsx:encode(#{<<"command">> => [<<"get_property">>, Name], <<"request_id">> => I}),
                <<"\n">>] || {I, {_, Name}} <- Indexed],
    Sent = erlang:monotonic_time(millisecond),
    Sample = case gen_tcp:send(Socket, Payload) of
        ok -> receive_status(Socket, Pending, #{}, Deadline, ?IPC_REPLY_MAX_BYTES);
        {error, Why} -> incomplete_status(Pending, #{}, {mpv_ipc_send_failed, Why})
    end,
    %% Keep the basic transport working even if a large optional tag or an
    %% interrupted read prevents us from confirming the closing path.
    Transport = maps:with(playback_fields(), Sample),
    Playback = case Sample of
        #{first_path := P0, path := {error, _}} when is_binary(P0) -> Transport#{path => P0};
        _ -> Transport
    end,
    Media = case Sample of
        #{first_path := P, path := P, idle_active := false} when is_binary(P), P =/= <<>> ->
            listening_media(Sample);
        _ -> #{}
    end,
    Playback#{listening_media => Media, visual_clock => visual_clock(Sample, Sent)}.

%% audio-pts is the position of the selected audio. Anchor it at the IPC
%% measurement, before the caller does any playlist work or GTK rendering.
visual_clock(#{first_path := P, path := P, audio_index := Index, audio_pts := Pos,
               speed := Speed, external_audio := false, idle_active := false,
               seeking := false, buffering := false, pause := false, eof := false,
               pts_received_ms := Received}, Sent)
  when is_binary(P), P =/= <<>>, is_integer(Index), Index >= 0,
       is_number(Pos), Pos >= 0, is_number(Speed), Speed > 0, Received - Sent < 200 ->
    #{position_ms => round(Pos*1000), sampled_ms => Sent+(Received-Sent) div 2,
      stream_index => Index, speed => Speed};
visual_clock(_, _) -> undefined.

receive_status(_, Pending, Sample, _, _) when map_size(Pending) =:= 0 -> Sample;
receive_status(Socket, Pending, Sample, Deadline, Budget) ->
    Wait = Deadline - erlang:monotonic_time(millisecond),
    case Wait > 0 andalso gen_tcp:recv(Socket, 0, max(0, Wait)) of
        {ok, Line} when byte_size(Line) =< Budget ->
            Remaining = Budget - byte_size(Line),
            case decode_mpv_line(Line) of
                {ok, #{<<"request_id">> := Id} = Reply} when is_map_key(Id, Pending) ->
                    {Key, Next} = maps:take(Id, Pending),
                    Value = case mpv_reply_result(Reply) of
                        {ok, {ok, V}} -> V;
                        {ok, ok} -> undefined;
                        {error, _} = Error -> Error
                    end,
                    Updated = case Key of
                        audio_pts -> Sample#{pts_received_ms => erlang:monotonic_time(millisecond)};
                        _ -> Sample
                    end,
                    receive_status(Socket, Next, Updated#{Key => Value}, Deadline, Remaining);
                _ -> receive_status(Socket, Pending, Sample, Deadline, Remaining)
            end;
        {ok, _} -> incomplete_status(Pending, Sample, mpv_ipc_reply_too_large);
        {error, Why} -> incomplete_status(Pending, Sample, {mpv_ipc_recv_failed, Why});
        false -> incomplete_status(Pending, Sample, mpv_ipc_reply_timeout)
    end.

incomplete_status(Pending, Sample, Reason) ->
    maps:merge(Sample, maps:from_keys(maps:values(Pending), {error, Reason})).

listening_media(Sample) ->
    Tags = maps:filtermap(fun
        (_, B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 2048 ->
            %% Metadata is plain text, including when it contains a newline.
            Clean = string:trim(re:replace(B, <<"[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]+">>, <<" ">>,
                                           [global, unicode, {return, binary}])),
            case Clean of <<>> -> false; _ -> {true, Clean} end;
        (_, _) -> false
    end, maps:with([title, artist, album, genre, codec, channels], Sample)),
    Rates = maps:filter(fun(_, N) -> is_integer(N) andalso N > 0 end,
                        maps:with([sample_rate, bitrate], Sample)),
    WithRate = maps:merge(Tags, Rates),
    case maps:get(date, Sample) of
        <<A,B,C,D,_/binary>> when A >= $0, A =< $9, B >= $0, B =< $9,
                                 C >= $0, C =< $9, D >= $0, D =< $9 ->
            WithRate#{year => <<A,B,C,D>>};
        _ -> WithRate
    end.

json_property(Property) when is_binary(Property) -> Property;
json_property(Property) when is_atom(Property) -> atom_to_binary(Property, utf8);
json_property(Property) when is_list(Property) -> unicode:characters_to_binary(Property).

normalize_json_value(Value) when is_map(Value) ->
    maps:from_list([
        {normalize_json_value(K), normalize_json_value(V)}
     || {K, V} <- maps:to_list(Value)
    ]);
normalize_json_value(Value) when is_list(Value) ->
    [normalize_json_value(V) || V <- Value];
normalize_json_value(Value) ->
    Value.

json_arg(Arg) when is_binary(Arg) -> Arg;
json_arg(Arg) when is_list(Arg) -> unicode:characters_to_binary(Arg);
json_arg(Arg) when is_integer(Arg); is_float(Arg) -> Arg;
json_arg(true) -> true;
json_arg(false) -> false;
json_arg(null) -> null;
json_arg(Arg) when is_atom(Arg) -> atom_to_binary(Arg, utf8).

clamp_number(Value, Min, _Max) when Value < Min -> Min;
clamp_number(Value, _Min, Max) when Value > Max -> Max;
clamp_number(Value, _Min, _Max) -> Value.

fallback_mpv_ipc_call(Function, Args) ->
    try code:ensure_loaded(mpv_ipc) of
        {module, mpv_ipc} ->
            case erlang:function_exported(mpv_ipc, Function, length(Args)) of
                true ->
                    try apply(mpv_ipc, Function, Args) of
                        {error, Reason} -> {error, Reason};
                        Reply -> {ok, Reply}
                    catch
                        Class:CatchReason:Stacktrace ->
                            {error, {exception, Class, CatchReason, Stacktrace}}
                    end;
                false ->
                    {error, {not_exported, mpv_ipc, Function, length(Args)}}
            end;
        {error, Reason} ->
            {error, {mpv_ipc_not_loaded, Reason}}
    catch
        Class:CatchReason:Stacktrace ->
            {error, {mpv_ipc_load_failed, Class, CatchReason, Stacktrace}}
    end.

adopt_external_mpv(Path, S) ->
    Owner = case erm_mpv_service:enabled() of
        true -> erm_mpv_service:owner(Path);
        false -> not_running
    end,
    case Owner of
        {ok, Unit, OsPid} ->
            S#st{path = Path, pid = undefined, os_pid = OsPid, detached = true,
                  systemd_unit = Unit, last_error = undefined};
        _ -> adopt_legacy_mpv(Path, S)
    end.

adopt_legacy_mpv(Path, S) ->
    case pidfile_status(Path) of
        OsPid when is_integer(OsPid) ->
            ?LOG_INFO(
                "Adopted detached MPV os_pid=~p from pid file ~s",
                [OsPid, mpv_pid_file(Path)],
                ?LOG_META
            ),
            S#st{
                path = Path,
                pid = undefined,
                os_pid = OsPid,
                detached = true,
                systemd_unit = undefined,
                last_error = undefined
            };
        _ ->
            S#st{
                path = Path,
                pid = undefined,
                os_pid = undefined,
                detached = false,
                systemd_unit = undefined,
                last_error = undefined
            }
    end.

detached_shell_command(Cmd, PidFile, LogFile) ->
    Command = string:join([shell_quote(Arg) || Arg <- Cmd], " "),
    Script = lists:flatten([
        "umask 077; ",
        "setsid ",
        Command,
        " </dev/null >>",
        shell_quote(LogFile),
        " 2>&1 & ",
        "echo $! > ",
        shell_quote(PidFile)
    ]),
    "sh -c " ++ shell_quote(Script).

mpv_survive_beam() ->
    ConfigDefault =
        case application:get_env(erm, mpv_survive_beam, true) of
            true ->
                true;
            false ->
                false;
            Invalid ->
                ?LOG_WARNING(
                    "Ignoring invalid erm.mpv_survive_beam value ~p; defaulting to true",
                    [Invalid],
                    ?LOG_META
                ),
                true
        end,
    env_bool("ERM_MPV_SURVIVE_BEAM", ConfigDefault).

mpv_pid_file(Path) ->
    case application:get_env(erm, mpv_pid_file) of
        {ok, Value} -> normalize_path(Value);
        undefined -> getenv_default("MPV_PIDFILE", Path ++ ".pid")
    end.

mpv_log_file(Path) ->
    case application:get_env(erm, mpv_log_file) of
        {ok, Value} -> normalize_path(Value);
        undefined -> getenv_default("MPV_LOG_FILE", Path ++ ".log")
    end.

pidfile_status(Path) ->
    case read_pidfile(mpv_pid_file(Path)) of
        {ok, OsPid} ->
            case os_pid_alive(OsPid) of
                true -> OsPid;
                false -> stale
            end;
        {error, enoent} ->
            undefined;
        {error, _Reason} ->
            unreadable
    end.

normalize_pid_status(OsPid) when is_integer(OsPid) -> OsPid;
normalize_pid_status(_Other) -> undefined.

read_pidfile(PidFile) ->
    case file:read_file(PidFile) of
        {ok, Bin} ->
            Text = string:trim(unicode:characters_to_list(Bin)),
            try list_to_integer(Text) of
                OsPid -> {ok, OsPid}
            catch
                _:_ -> {error, {bad_pidfile, PidFile, Text}}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

os_pid_alive(undefined) ->
    false;
os_pid_alive(OsPid) when is_integer(OsPid), OsPid > 0 ->
    Result = string:trim(
        os:cmd("kill -0 " ++ integer_to_list(OsPid) ++ " 2>/dev/null && echo alive || echo dead")
    ),
    Result =:= "alive";
os_pid_alive(_Other) ->
    false.

wait_for_os_pid_gone(undefined, _LeftMs) ->
    ok;
wait_for_os_pid_gone(OsPid, LeftMs) when LeftMs =< 0 ->
    case os_pid_alive(OsPid) of
        true -> {error, timeout};
        false -> ok
    end;
wait_for_os_pid_gone(OsPid, LeftMs) ->
    case os_pid_alive(OsPid) of
        false ->
            ok;
        true ->
            timer:sleep(?SOCKET_POLL_MS),
            wait_for_os_pid_gone(OsPid, LeftMs - ?SOCKET_POLL_MS)
    end.

signal_os_pid(undefined, _Signal) ->
    ok;
signal_os_pid(OsPid, Signal) when is_integer(OsPid) ->
    SignalText =
        case Signal of
            term -> "TERM";
            kill -> "KILL";
            _ -> "TERM"
        end,
    _ = os:cmd("kill -" ++ SignalText ++ " " ++ integer_to_list(OsPid) ++ " 2>/dev/null || true"),
    ok.

safe_delete_file(Path) ->
    case file:delete(Path) of
        ok ->
            ok;
        {error, enoent} ->
            ok;
        {error, Reason} ->
            ?LOG_DEBUG("Could not delete file ~s: ~p", [Path, Reason], ?LOG_META),
            ok
    end.

env_bool(Name, Default) ->
    case os:getenv(Name) of
        false ->
            Default;
        "" ->
            Default;
        Value ->
            case string:lowercase(Value) of
                "1" -> true;
                "true" -> true;
                "yes" -> true;
                "on" -> true;
                "0" -> false;
                "false" -> false;
                "no" -> false;
                "off" -> false;
                _ -> Default
            end
    end.

shell_quote(Value) ->
    [$' | shell_quote_chars(shell_text(Value))] ++ [$'].

shell_quote_chars([]) ->
    [];
shell_quote_chars([$' | Rest]) ->
    [$', $\\, $', $' | shell_quote_chars(Rest)];
shell_quote_chars([Ch | Rest]) ->
    [Ch | shell_quote_chars(Rest)].

shell_text(Bin) when is_binary(Bin) -> unicode:characters_to_list(Bin);
shell_text(Atom) when is_atom(Atom) -> atom_to_list(Atom);
shell_text(Int) when is_integer(Int) -> integer_to_list(Int);
shell_text(List) when is_list(List) -> lists:flatten(List).

safe_exec_run(Cmd, Opts) ->
    try exec:run(Cmd, Opts) of
        Reply ->
            Reply
    catch
        Class:Reason:Stack ->
            {error, {exception, Class, Reason, Stack}}
    end.

safe_exec_stop(OsPid) ->
    try exec:stop(OsPid) of
        Reply ->
            Reply
    catch
        Class:Reason:Stack ->
            {error, {exception, Class, Reason, Stack}}
    end.

safe_exec_kill(OsPid, Signal) ->
    try exec:kill(OsPid, Signal) of
        Reply ->
            Reply
    catch
        Class:Reason:Stack ->
            {error, {exception, Class, Reason, Stack}}
    end.

wait_for_down(_OsPid, undefined, _Timeout) ->
    timeout;
wait_for_down(OsPid, Pid, Timeout) ->
    receive
        {'DOWN', OsPid, process, Pid, Reason} ->
            {ok, Reason};
        {'EXIT', Pid, Reason} ->
            {ok, Reason}
    after Timeout ->
        timeout
    end.

managed_alive(#st{systemd_unit = Unit, path = Path}) when Unit =/= undefined ->
    case erm_mpv_service:owner(Path) of
        {ok, Unit, _Pid} -> true;
        _ -> false
    end;
managed_alive(#st{detached = true, os_pid = OsPid}) when is_integer(OsPid) ->
    os_pid_alive(OsPid);
managed_alive(#st{detached = true, path = Path}) ->
    socket_alive(Path);
managed_alive(#st{pid = Pid}) when is_pid(Pid) ->
    is_process_alive(Pid);
managed_alive(_) ->
    false.

wait_for_socket(Path, LeftMs) when LeftMs =< 0 ->
    case socket_alive(Path) of
        true -> ok;
        false -> {error, timeout}
    end;
wait_for_socket(Path, LeftMs) ->
    case socket_alive(Path) of
        true ->
            ok;
        false ->
            timer:sleep(?SOCKET_POLL_MS),
            wait_for_socket(Path, LeftMs - ?SOCKET_POLL_MS)
    end.

wait_for_socket_gone(Path, LeftMs) when LeftMs =< 0 ->
    case socket_alive(Path) of
        true -> {error, timeout};
        false -> ok
    end;
wait_for_socket_gone(Path, LeftMs) ->
    case socket_alive(Path) of
        false ->
            ok;
        true ->
            timer:sleep(?SOCKET_POLL_MS),
            wait_for_socket_gone(Path, LeftMs - ?SOCKET_POLL_MS)
    end.

socket_alive(Path) ->
    try gen_tcp:connect({local, Path}, 0, [binary, {active, false}], 250) of
        {ok, Sock} ->
            gen_tcp:close(Sock),
            true;
        {error, _Reason} ->
            false
    catch
        _Class:_Reason:_Stack ->
            false
    end.

safe_delete_socket(Path) ->
    %% Only remove the file when it is not accepting connections. This avoids
    %% deleting a socket owned by an externally started MPV instance.
    case socket_alive(Path) of
        true ->
            ok;
        false ->
            case file:delete(Path) of
                ok ->
                    ok;
                {error, enoent} ->
                    ok;
                {error, Reason} ->
                    ?LOG_DEBUG("Could not delete MPV IPC path ~s: ~p", [Path, Reason], ?LOG_META),
                    ok
            end
    end.

takeover_external_socket() ->
    case application:get_env(erm, mpv_takeover_external, false) of
        true ->
            true;
        false ->
            false;
        Invalid ->
            ?LOG_WARNING(
                "Ignoring invalid erm.mpv_takeover_external value ~p; defaulting to false",
                [Invalid],
                ?LOG_META
            ),
            false
    end.

best_effort(Fun) when is_function(Fun, 0) ->
    try Fun() of
        _ -> ok
    catch
        _:_ -> ok
    end.

normalize_path(Path) when is_binary(Path) ->
    unicode:characters_to_list(Path);
normalize_path(Path) when is_list(Path) ->
    Path.

getenv_default(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        "" -> Default;
        Value -> Value
    end.

safe_text(Bin) when is_binary(Bin) ->
    case unicode:characters_to_list(Bin) of
        Text when is_list(Text) ->
            string:trim(Text);
        {error, Text, _Rest} ->
            string:trim(Text);
        {incomplete, Text, _Rest} ->
            string:trim(Text)
    end;
safe_text(Other) ->
    io_lib:format("~p", [Other]).
