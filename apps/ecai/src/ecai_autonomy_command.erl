%% Bounded argv execution. No shell interpolation and no inherited credentials.
-module(ecai_autonomy_command).
-export([run/3]).

run(Executable, Args, Opts) when is_list(Args), is_map(Opts) ->
    try
        Exe = filename:absname(str(Executable)),
        true = filelib:is_regular(Exe),
        Timeout = maps:get(timeout_ms, Opts, 60000),
        true = is_integer(Timeout) andalso Timeout > 0,
        Limit = maps:get(max_output_bytes, Opts, 1048576),
        Env = environment(maps:get(env, Opts, [])),
        Base = [binary, exit_status, use_stdio, stderr_to_stdout, hide,
                {args, [str(A) || A <- Args]}, {env, Env}],
        PortOpts = case maps:get(cwd, Opts, undefined) of
            undefined -> Base; Cwd -> [{cd, str(Cwd)} | Base]
        end,
        Port = open_port({spawn_executable, Exe}, PortOpts),
        Deadline = erlang:monotonic_time(millisecond) + Timeout,
        collect(Port, Deadline, Limit, [], 0)
    catch Class:Why -> {error, {command_start_failed, Class, Why}} end;
run(_, _, _) -> {error, invalid_command}.

collect(Port, Deadline, Limit, Acc, Size) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} ->
            NewSize = Size + byte_size(Data),
            case NewSize =< Limit of
                true -> collect(Port, Deadline, Limit, [Data | Acc], NewSize);
                false -> stop(Port), {error, output_limit}
            end;
        {Port, {exit_status, Code}} ->
            Output = iolist_to_binary(lists:reverse(Acc)),
            case Code of 0 -> {ok, Output}; _ -> {error, {exit_status, Code, Output}} end
    after Left ->
        stop(Port), {error, timeout}
    end.

stop(Port) ->
    %% port_close closes the Erlang port; it does not prove the OS process or
    %% its children stopped. Git side effects therefore require remote-state
    %% reconciliation after timeout. Builder invocations additionally run
    %% in a systemd service: KillMode=control-group + RuntimeMaxSec bound *all*
    %% build children even if the caller or this VM disappears.
    try erlang:port_close(Port) catch _:_ -> ok end,
    receive {Port, {exit_status, _}} -> ok after 0 -> ok end,
    ok.

environment(Overrides) ->
    %% Explicitly remove every inherited variable, including secrets and SSH
    %% agents. The trusted configuration may supply a credential helper for Git.
    Cleared = [{hd(string:split(E, "=", leading)), false} || E <- os:getenv()],
    maps:to_list(maps:merge(maps:from_list(Cleared),
        maps:from_list([{"PATH", "/usr/bin:/bin"}, {"LANG", "C.UTF-8"},
                       {"GIT_TERMINAL_PROMPT", "0"} | Overrides]))).
str(B) when is_binary(B) -> binary_to_list(B);
str(L) when is_list(L) -> L.
