%% Keep stdout byte-exact. Never interpret arguments as code, mix stderr
%% into data, or include a command line or partial output in an error.
-module(erm_menu_exec).
-export([run/4, status/3]).

run(Name, Args, Timeout, Limit) ->
    execute(Name, Args, Timeout, Limit, []).

%% A GUI or selection owner can outlive the launcher. Explicitly detach
%% inherited descriptors before exec, or BEAM waits for all descendants.
%% The redirection is constant. Every argument travels as a separate word.
status(Name, Args, Timeout) ->
    case os:find_executable(Name) of
        false -> {error, not_found};
        Path ->
            Redirect = "exec \"$@\" </dev/null >/dev/null 2>&1",
            Env = [{"BASH_ENV",false},{"ENV",false}|child_env(Name)],
            case execute("/bin/sh", ["-c", Redirect, "erm-menu", Path | Args], Timeout, 0, Env) of
                {ok, _} -> ok;
                Error -> Error
            end
    end.

%% Do not leak the desktop boot variables to launched apps or unset crash
%% dump protection in the resident picker.
child_env("gio") ->
    [{Key,false} || Key <- ["ROOTDIR","BINDIR","EMU","PROGNAME","ERM_DESKTOP_RELEASE",
                            "ERL_EPMD_ADDRESS","ERL_CRASH_DUMP"]];
child_env(_) -> [].

execute(Name, Args, Timeout, Limit, Env) ->
    case os:find_executable(Name) of
        false -> {error, not_found};
        Path ->
            try
                Port = open_port({spawn_executable, Path},
                    [binary, in, exit_status, {args, Args}, {env, Env}]),
                collect(Port, erlang:monotonic_time(millisecond) + Timeout, Limit, <<>>)
            catch error:_ -> {error, unavailable} end
    end.

collect(Port, Deadline, Limit, Data) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    receive
        {Port, {data, Part}} when byte_size(Data) + byte_size(Part) > Limit ->
            erm_dm_ops:stop_port(Port),
            {error, too_large};
        {Port, {data, Part}} when Left > 0 ->
            collect(Port, Deadline, Limit, <<Data/binary, Part/binary>>);
        {Port, {exit_status, 0}} -> {ok, Data};
        {Port, {exit_status, Exit}} -> {error, {exit_status, Exit}};
        {'EXIT', Port, _} -> {error, closed}
    after max(0, Left) ->
        erm_dm_ops:stop_port(Port),
        {error, timeout}
    end.
