%% -------------------------------------------------------------------
%% damage_priv.erl
%% Privileged command runner with platform UI elevation.
%%  - Linux: uses ERM Pinentry for sudo -A or the system pkexec dialog
%%  - macOS: uses osascript (admin privileges dialog)
%%  - Windows: noop (return {error, unsupported}) — adjust if needed
%% -------------------------------------------------------------------
-module(damage_priv).
-define(ASKPASS, "/usr/local/libexec/erm-askpass").
-export([sudo_ui/1, permission_denied/1]).

%% @doc Linux accepts only the two sysctls issued by damage_sys_tune.
sudo_ui(Cmd) when is_list(Cmd) ->
    case os:type() of
        {unix, linux} -> linux_elevate(Cmd);
        {unix, darwin} -> macos_elevate(Cmd);
        {win32, _} -> {error, unsupported};
        _ -> {error, unsupported}
    end.

%% @doc True if stderr/stdout contains a clear “permission denied” marker
permission_denied(Out) when is_binary(Out) -> permission_denied(binary_to_list(Out));
permission_denied(Out) when is_list(Out) ->
    Lower = string:lowercase(iolist_to_binary(Out)),
    binary:match(Lower, [<<"permission denied">>, <<"not permitted">>, <<"eperm">>]) =/= nomatch.

%% No shell, temporary scripts or passwords in the VM. The package UI has a
%% separate interactive reviewer and never routes user input through here.
linux_elevate(Cmd) ->
    case re:run(Cmd,
        "^((?:/usr)?/s?bin/sysctl) -w ((?:net[.]core[.]somaxconn|fs[.]file-max)=[0-9]{1,20})$",
        [dollar_endonly, {capture, [1,2], list}]) of
        {match, [Sysctl, Assignment]} -> elevate([Sysctl, "-w", Assignment]);
        nomatch -> {error, unsupported}
    end.

elevate(Args) ->
    case {filelib:is_regular(?ASKPASS), filelib:is_regular("/usr/bin/sudo"),
          filelib:is_regular("/usr/bin/pkexec")} of
        {true, true, _} ->
            exec:run(["/usr/bin/sudo", "-A", "-k", "--" | Args],
                [sync, stdout, stderr, {env, [{"SUDO_ASKPASS", ?ASKPASS}]}]);
        {_, _, true} ->
            exec:run(["/usr/bin/pkexec" | Args], [sync, stdout, stderr]);
        _ ->
            {error, no_askpass}
    end.

%% ---- macOS ---------------------------------------------------------

macos_elevate(Cmd) ->
    case os:find_executable("osascript") of
        false ->
            {error, no_osascript};
        _Osa ->
            Apple =
                "osascript -e 'do shell script " ++
                    "\"" ++ escape_applescript(Cmd) ++ "\"" ++
                    " with administrator privileges'",
            exec:run(Apple, [sync, stdout, stderr])
    end.

escape_applescript(S) ->
    %% escape \" and \\
    re:replace(S, "[\\\\\"]", "\\\\&", [global, {return, list}]).
