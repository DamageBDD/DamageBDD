%%% Fixed operational actions. No shell, no caller supplied command text.
-module(erm_dm_ops).

-export([logout/0, restart_erm/0, poweroff/0, reboot/0, suspend/0,
         systemctl_user/1, loginctl/1, run/3, run/4, stop_port/1, stop_port/2,
         port_identity/1, process_alive/1]).

logout() ->
    case os:getenv("XDG_SESSION_ID") of
        false -> {error, no_session_id};
        Id -> loginctl(["terminate-session", Id])
    end.
restart_erm() -> systemctl_user(["--no-block", "restart", erm_dm_config:user_unit()]).
poweroff() -> loginctl(["poweroff"]).
reboot() -> loginctl(["reboot"]).
suspend() -> loginctl(["suspend"]).

systemctl_user(Args) -> run("systemctl", ["--user" | Args], 10000).
loginctl(Args) -> run("loginctl", Args, 10000).

run(Name, Args, Timeout) -> run(Name, Args, Timeout, #{}).
run(Name, Args, Timeout, Options) ->
    case os:find_executable(Name) of
        false -> {error, {executable_not_found, Name}};
        Exec ->
            try
                Port = open_port({spawn_executable, Exec},
                    [binary, exit_status, stderr_to_stdout, {args, Args},
                     {env, maps:get(env, Options, [])}]),
                case maps:get(input, Options, undefined) of
                    undefined -> ok;
                    Input -> true = port_command(Port, Input)
                end,
                collect(Port, <<>>, erlang:monotonic_time(millisecond) + Timeout,
                        maps:get(timeout_cleanup, Options, terminate))
            catch
                error:Reason -> {error, {spawn_failed, Name, Reason}}
            end
    end.

collect(Port, Acc, Deadline, Cleanup) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} -> collect(Port, bounded_append(Acc, Data), Deadline, Cleanup);
        {Port, {exit_status, 0}} -> {ok, string:trim(Acc)};
        {Port, {exit_status, Status}} -> {error, {exit_status, Status, Acc}};
        {'EXIT', Port, Reason} -> {error, {port_exit, Reason}}
    after Remaining ->
        case Cleanup of
            close -> close(Port);
            _ -> stop_port(Port)
        end,
        {error, timeout}
    end.

bounded_append(Acc, Data) ->
    Space = max(0, 4096 - byte_size(Acc)),
    <<Acc/binary, (binary:part(Data, 0, min(Space, byte_size(Data))))/binary>>.

%% Xorg and the WM do not necessarily read stdin, so merely closing an Erlang
%% port can leave them alive. Signal only the OS process owned by this port,
%% allow a short orderly shutdown, then reap/close the port before handoff.
stop_port(undefined) -> ok;
stop_port(Port) when is_port(Port) ->
    stop_port(Port, port_identity(Port)).

stop_port(undefined, _) -> ok;
stop_port(Port, Identity) when is_port(Port) ->
    case port_matches(Port, Identity) of
        true ->
            {Pid, _Started} = Identity,
            _ = signal(Pid, "-TERM"),
            case await_exit(Port, erlang:monotonic_time(millisecond) + 1500) of
                true -> ok;
                false ->
                    case port_matches(Port, Identity) of
                        true ->
                            _ = signal(Pid, "-KILL"),
                            _ = await_exit(Port, erlang:monotonic_time(millisecond) + 1000),
                            ok;
                        false -> ok
                    end
            end;
        false -> ok
    end,
    close(Port).

port_identity(Port) ->
    case erlang:port_info(Port, os_pid) of
        {os_pid, Pid} -> process_identity(Pid);
        _ -> undefined
    end.

process_identity(Pid) ->
    case file:read_file(filename:join(["/proc", integer_to_list(Pid), "stat"])) of
        {ok, Stat} ->
            try
                {Pos, _} = lists:last(binary:matches(Stat, <<")">>)),
                Rest = binary:part(Stat, Pos + 1, byte_size(Stat) - Pos - 1),
                Fields = string:lexemes(binary_to_list(Rest), " \n"),
                %% State is field 3, start time is field 22. A zombie has
                %% already exited even if its /proc entry has not been reaped.
                case hd(Fields) of
                    "Z" -> undefined;
                    "X" -> undefined;
                    "x" -> undefined;
                    _ -> {Pid, list_to_integer(lists:nth(20, Fields))}
                end
            catch error:_ -> undefined end;
        _ -> undefined
    end.

process_alive(undefined) -> false;
process_alive({Pid, _} = Identity) -> process_identity(Pid) =:= Identity.

port_matches(_Port, undefined) -> false;
port_matches(Port, {Pid, _} = Identity) ->
    erlang:port_info(Port, os_pid) =:= {os_pid, Pid} andalso process_alive(Identity).

signal(Pid, Signal) ->
    %% A failed/stalled signal helper must not recursively start more signal
    %% helpers while trying to time itself out. Its port gets a bounded close.
    run("kill", [Signal, "--", integer_to_list(Pid)], 1000,
        #{timeout_cleanup => close}).

await_exit(Port, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {exit_status, _}} -> true;
        {'EXIT', Port, _} -> true;
        {Port, {data, _}} -> await_exit(Port, Deadline)
    after Remaining -> erlang:port_info(Port) =:= undefined
    end.

close(Port) ->
    try port_close(Port) catch error:badarg -> ok end,
    ok.
