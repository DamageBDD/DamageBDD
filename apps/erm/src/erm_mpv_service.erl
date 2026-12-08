%%% MPV ownership outside the ERM service's control group. setsid only changes
%%% the POSIX session: systemd still kills descendants in the ERM cgroup.
%%% A transient user service survives an erm-user restart and belongs to the
%%% graphical login target, so logout still stops media owned by that login.
-module(erm_mpv_service).

-export([enabled/0, ensure/2, owner/1, stop/1, unit/1]).

-define(COMMAND_TIMEOUT, 3000).

enabled() ->
    os:getenv("ERM_USER_SERVICE") =:= "1" andalso
    absolute_env("ERM_USER_LAUNCHER") andalso
    absolute_env("ERM_USER_RUNTIME_DIR").

absolute_env(Name) ->
    case os:getenv(Name) of
        false -> false;
        "" -> false;
        Value -> filename:pathtype(Value) =:= absolute
    end.

unit(Path) ->
    Digest = binary:encode_hex(crypto:hash(sha256, unicode:characters_to_binary(Path))),
    "erm-mpv-" ++ string:lowercase(binary_to_list(binary:part(Digest, 0, 16))) ++ ".service".

owner(Path) ->
    Unit = unit(Path),
    case probe(Unit) of
        {running, Pid} -> {ok, Unit, Pid};
        {stopped, _} -> not_running;
        {error, _} = Error -> Error
    end.

ensure(Path, Cmd) ->
    Unit = unit(Path),
    case probe(Unit) of
        {running, Pid} -> {ok, Unit, Pid};
        {stopped, failed} ->
            case run("systemctl", ["--user", "reset-failed", "--", Unit]) of
                {ok, _} -> launch(Unit, Cmd);
                {error, Reason} -> {error, {mpv_unit_reset_failed, Unit, Reason}}
            end;
        {stopped, _} -> launch(Unit, Cmd);
        {error, Reason} -> {error, {mpv_user_manager_unavailable, Unit, Reason}}
    end.

stop(Unit) ->
    %% Allow the unit's five-second stop grace to finish before timing out
    %% the CLI; the public owner stop call allows ten seconds.
    case erm_dm_ops:run("systemctl", ["--user", "stop", "--", Unit], 8000) of
        {ok, _} -> ok;
        {error, Reason} -> {error, {mpv_unit_stop_failed, Unit, Reason}}
    end.

launch(Unit, Cmd) ->
    Environment = ["HOME", "PATH", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
                   "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
                   "PULSE_SERVER", "PIPEWIRE_REMOTE", "LANG", "LC_ALL"],
    Set = ["--setenv=" ++ Name ++ "=" ++ Value || Name <- Environment,
           Value <- [os:getenv(Name)], Value =/= false],
    Missing = [Name || Name <- Environment, os:getenv(Name) =:= false],
    Private = ["ERM_USER_COOKIE_HOME", "ERM_USER_DESKTOP_HOME", "ERM_USER_SERVICE",
               "ERM_USER_LAUNCHER", "ERM_USER_RUNTIME_DIR", "ERL_FLAGS", "ERL_AFLAGS",
               "ERL_ZFLAGS", "TMUX", "TMUX_PANE"],
    Args = ["--user", "--quiet", "--collect", "--unit=" ++ Unit,
            "--property=Type=exec", "--property=UMask=0077",
            "--property=KillMode=control-group", "--property=Restart=no",
            "--property=TimeoutStopSec=5", "--property=StandardInput=null",
            "--property=StandardOutput=journal", "--property=StandardError=journal",
            "--property=PartOf=graphical-session.target",
            "--property=UnsetEnvironment=" ++ string:join(Private ++ Missing, " ")] ++
        Set ++ ["--"] ++ [literal_argument(A) || A <- Cmd],
    case run("systemd-run", Args) of
        {ok, _} -> started(Unit);
        {error, Reason} ->
            %% The unit may have been created concurrently, or the CLI may
            %% time out just after D-Bus accepted it. Adopt a confirmed live
            %% unit; never fall back to a process in ERM's cgroup.
            case probe(Unit) of
                {running, Pid} -> {ok, Unit, Pid};
                _ -> {error, {mpv_unit_start_failed, Unit, Reason}}
            end
    end.

started(Unit) ->
    case probe(Unit) of
        {running, Pid} -> {ok, Unit, Pid};
        Other -> {error, {mpv_unit_not_running, Unit, Other}}
    end.

%% ExecStart expands dollar references even with argv supplied over D-Bus.
%% Doubling dollars keeps paths literal without requiring systemd >= 254's
%% --expand-environment=no option.
literal_argument(Value) ->
    lists:flatten(string:replace(Value, "$", "$$", all)).

probe(Unit) ->
    Args = ["--user", "show", "--property=LoadState", "--property=ActiveState",
            "--property=MainPID", "--", Unit],
    case run("systemctl", Args) of
        {ok, Output} -> parse_probe(Output);
        {error, {exit_status, _Status, Output}} = Error ->
            case parse_probe(Output) of
                {stopped, not_found} = Missing -> Missing;
                _ -> Error
            end;
        {error, _} = Error -> Error
    end.

parse_probe(Output) ->
    Rows = string:split(unicode:characters_to_list(Output), "\n", all),
    Values = maps:from_list([list_to_tuple(Pair) || Row <- Rows,
            Pair <- [string:split(Row, "=", leading)], length(Pair) =:= 2]),
    case {maps:get("LoadState", Values, undefined),
          maps:get("ActiveState", Values, undefined)} of
        {"not-found", _} -> {stopped, not_found};
        {"loaded", "inactive"} -> {stopped, inactive};
        {"loaded", "failed"} -> {stopped, failed};
        {"loaded", State} when State =:= "active"; State =:= "activating";
                               State =:= "reloading"; State =:= "deactivating" ->
            {running, parse_pid(maps:get("MainPID", Values, "0"))};
        Other -> {error, {unexpected_mpv_unit_state, Other}}
    end.

parse_pid(Text) ->
    try list_to_integer(Text) of
        Pid when Pid > 0 -> Pid;
        _ -> undefined
    catch _:_ -> undefined end.

run(Command, Args) -> erm_dm_ops:run(Command, Args, ?COMMAND_TIMEOUT).
