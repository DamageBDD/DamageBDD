%%% Erlang workspace facade. Native tmux owns terminals; ERM only reconciles
%%% missing sessions/windows and uses short-lived control clients for queries.
-module(tmux_py).
-export([start/2, start/3, initialize/1, ensure_console/2, connection_opts/2, attach_args/3,
         kill/2, kill/3, list/1, list/2, attach/2, attach/3, default_opts/0]).
-include_lib("kernel/include/file.hrl").
-ifdef(TEST).
-export([yaml_value/1, workspace_plan/2, select_socket/3, pane_command/1]).
-endif.
-define(DEFAULT_YAML, "~/.tmux/configs/default.yml").
-define(TIMEOUT, 5000).

default_opts() ->
    #{detached => false, remote => false, windows_config => ?DEFAULT_YAML,
      tmux_path => "/usr/bin/tmux", tmpdir => "/tmp", min_windows => 10,
      outer_server => "outer", inner_server => "inner",
      terminal_path => default_terminal(), terminal_args => [], use_bundled_config => true,
      console_enabled => auto, console_session => auto, console_window => "erm",
      systemd_servers => auto, systemd_run_path => "systemd-run",
      systemctl_path => "systemctl"}.

start(Server, Session) -> start(Server, Session, #{}).
start(Server0, Session0, Opts0) ->
    guarded(fun() ->
        Opts = options(Opts0), Server = server_name(Server0), Session = session_name(Session0),
        Host = host_config(Opts),
        Ctl = case Server =:= server_name(maps:get(outer_server, Opts)) of
            true ->
                Outer = outer_plan(Session, maps:get(Session, Host, #{}), Opts, Host),
                Inners = collect_inners([Outer]),
                ensure_many(server_name(maps:get(inner_server, Opts)), maps:values(Inners),
                            nested_opts(Opts)),
                ensure_one(Server, Outer, Opts);
            false ->
                Plan = workspace_plan(Host, Opts),
                Inner = maps:get(Session, maps:get(inner, Plan),
                                 leaf_plan(Session, maps:get(Session, Host, #{}), Opts)),
                ensure_one(Server, Inner, Opts)
        end,
        case maps:get(detached, Opts) of
            true -> {ok, Ctl};
            false ->
                close(Ctl),
                attach(Server, Session, Opts)
        end
    end).

%% No terminal is launched here. Dependencies are all ready before an outer
%% pane can execute its native attachment command. Each control client closes.
initialize(Opts0) ->
    guarded(fun() ->
        Opts = options(Opts0), Host = host_config(Opts), Plan = workspace_plan(Host, Opts),
        Inners = maps:get(inner, Plan), Outers = maps:get(outer, Plan),
        ensure_many(server_name(maps:get(inner_server, Opts)), maps:values(Inners),
                    nested_opts(Opts)),
        ensure_many(server_name(maps:get(outer_server, Opts)), Outers, Opts),
        {ok, #{outer_sessions => [maps:get(name, O) || O <- Outers],
               inner_sessions => lists:sort(maps:keys(Inners))}}
    end).

%% The console belongs to the already-running per-user VM.  A named, tagged
%% pane keeps it separate from the user's YAML windows and survives VM restart.
%% Raw tmux workspace callers remain unchanged; erm_tmux invokes this only
%% after all configured sessions exist.
ensure_console(Plan, Opts0) ->
    guarded(fun() ->
        Opts = options(Opts0),
        case console_enabled(Opts) of
            false -> {ok, #{phase => disabled}};
            true ->
                Session = console_session(Plan, Opts),
                Server = server_name(maps:get(outer_server, Opts)),
                C = connection(Server, Opts),
                Launcher = executable(maps:get(console_launcher, Opts,
                    os:getenv("ERM_USER_LAUNCHER", "/opt/erm-user/bin/erm-user"))),
                Args = [Launcher, "shell", "--reconnect"],
                Result = global:trans({{?MODULE, maps:get(socket_path, C), Session}, self()},
                    fun() ->
                        with_existing(C#{session => "=" ++ Session}, fun(Ctl) ->
                            console_pane(Ctl, Session, Args, Opts)
                        end)
                    end, [node()]),
                case Result of
                    aborted -> fail(workspace_lock_failed);
                    Pane -> {ok, Pane#{phase => ready, server => Server, session => Session}}
                end
        end
    end).

console_enabled(Opts) ->
    case maps:get(console_enabled, Opts) of
        auto -> user_service();
        true -> true;
        false -> false;
        _ -> fail(invalid_console_enabled_option)
    end.
nonempty_env(Name) ->
    case os:getenv(Name) of false -> false; "" -> false; _ -> true end.
user_service() ->
    os:getenv("ERM_USER_SERVICE") =:= "1" andalso
        nonempty_env("ERM_USER_LAUNCHER") andalso nonempty_env("ERM_USER_RUNTIME_DIR").
console_session(Plan, Opts) ->
    Sessions = maps:get(outer_sessions, Plan),
    Selected = case maps:get(console_session, Opts) of
        auto ->
            case lists:member("term0", Sessions) of
                true -> "term0";
                false -> case Sessions of [First | _] -> First; [] -> fail(no_console_session) end
            end;
        Name -> session_name(Name)
    end,
    case lists:member(Selected, Sessions) of
        true -> Selected;
        false -> fail({console_session_not_configured, Selected})
    end.

console_pane(Ctl, Session, Args, Opts) ->
    %% list-panes still parses a window target even with -s. Keep the exact
    %% session name in the session component and select its current window.
    Listing = checked(Ctl, ["list-panes", "-s", "-t", "=" ++ Session ++ ":", "-F",
        "#{pane_id}\t#{window_id}\t#{window_name}\t#{pane_dead}\t#{@erm_console}"]),
    Panes = [parse_console_pane(L) || L <- maps:get(stdout, Listing, [])],
    Owned = [P || P = #{marker := <<"erm-user-shell-v1">>} <- Panes],
    case Owned of
        [] -> create_console_pane(Ctl, Session, Args, Opts);
        [Pane] ->
            Id = maps:get(pane_id, Pane),
            case maps:get(dead, Pane) of
                true ->
                    %% Never use -k: a live user process is never killed here.
                    _ = checked(Ctl, ["respawn-pane", "-t", Id] ++ Args), ok;
                false -> ok
            end,
            maps:without([marker, dead], Pane);
        _ -> fail({multiple_console_panes, [maps:get(pane_id, P) || P <- Owned]})
    end.
parse_console_pane(Line) ->
    case binary:split(line_binary(Line), <<"\t">>, [global]) of
        [Pane, Window, Name, Dead, Marker] when Dead =:= <<"0">>; Dead =:= <<"1">> ->
            #{pane_id => Pane, window_id => Window, window => unicode:characters_to_list(Name),
              dead => Dead =:= <<"1">>, marker => Marker};
        _ -> fail(invalid_pane_listing)
    end.
create_console_pane(Ctl, Session, Args, Opts) ->
    Existing = existing_windows(Ctl, Session),
    Base = window_name(maps:get(console_window, Opts)),
    Name = free_console_name(Base, [N || {_, N} <- Existing], 0),
    Result = checked(Ctl, ["new-window", "-d", "-P", "-F", "#{pane_id}\t#{window_id}",
        "-t", "=" ++ Session ++ ":", "-n", Name, "-c", directory("~/")] ++ Args),
    {PaneId, WindowId} = case maps:get(stdout, Result, []) of
        [Line] ->
            case binary:split(line_binary(Line), <<"\t">>, [global]) of
                [P, W] -> {P, W};
                _ -> fail(invalid_console_creation_response)
            end;
        _ -> fail(invalid_console_creation_response)
    end,
    _ = checked(Ctl, ["set-option", "-p", "-t", PaneId, "remain-on-exit", "on"]),
    _ = checked(Ctl, ["set-option", "-p", "-t", PaneId, "@erm_console", "erm-user-shell-v1"]),
    _ = checked(Ctl, ["set-option", "-w", "-t", WindowId, "automatic-rename", "off"]),
    #{pane_id => PaneId, window_id => WindowId, window => Name}.
free_console_name(Base, Existing, N) ->
    Name = window_name(case N of
        0 -> Base;
        1 -> Base ++ "-console";
        _ -> Base ++ "-console-" ++ integer_to_list(N)
    end),
    case lists:member(Name, Existing) of
        true -> free_console_name(Base, Existing, N + 1);
        false -> Name
    end.

%% One resolver serves startup, queries, native nested commands and terminals.
%% Explicit socket_path always wins. A custom tmpdir never falls back into a
%% standard named server. The default resolver can adopt an existing -L server.
connection_opts(Server0, Opts0) ->
    guarded(fun() -> {ok, connection(server_name(Server0), options(Opts0))} end).
connection(Server, Opts0) ->
    Opts = server_opts(Server, Opts0),
    Tmux = executable(maps:get(tmux_path, Opts)),
    Socket = socket_path(Server, Opts),
    Conf = case maps:find(config_file, Opts) of
        {ok, undefined} -> undefined;
        {ok, false} -> undefined;
        {ok, F} -> find_config(F, true);
        error -> preferred_config(Server ++ ".conf", Server ++ ".conf", Opts)
    end,
    #{tmux_path => Tmux, socket_path => Socket, config_file => Conf,
      windows_config => windows_config(Opts), no_start_server => systemd_servers(Opts)}.

attach_args(Server0, Session0, Opts0) ->
    guarded(fun() ->
        C = connection(server_name(Server0), options(Opts0)),
        Session = session_name(Session0),
        {ok, #{executable => maps:get(tmux_path, C),
               args => connection_args(C) ++ ["attach-session", "-E", "-t", "=" ++ Session]}}
    end).

%% Keep an installed/custom st first; fresh packages provide distro xterm.
default_terminal() ->
    case os:find_executable("st") of false -> "xterm"; _ -> "st" end.

attach(Server, Session) -> attach(Server, Session, #{}).
attach(Server, Session, Opts0) ->
    guarded(fun() ->
        Opts = options(Opts0),
        {ok, #{executable := Tmux, args := Args}} = attach_args(Server, Session, Opts),
        Terminal = executable(maps:get(terminal_path, Opts)),
        TerminalArgs = [text(A) || A <- maps:get(terminal_args, Opts)],
        Port = open_port({spawn_executable, Terminal},
                         [binary, exit_status, stderr_to_stdout,
                          {args, TerminalArgs ++ ["-e", Tmux | Args]},
                          {env, [{"TMUX", false}, {"TMUX_PANE", false} |
                                 environment(Opts)]}]),
        {ok, Port}
    end).

list(Server) -> list(Server, #{}).
list(Server0, Opts0) ->
    guarded(fun() ->
        C = connection(server_name(Server0), options(Opts0)),
        case socket_state(maps:get(socket_path, C)) of
            absent -> {ok, #{stdout => [], stderr => []}};
            present -> with_existing(C, fun(Ctl) ->
                tmux_control:cmd(Ctl, "list-sessions -F '#{session_name}'", ?TIMEOUT)
            end)
        end
    end).

kill(Server, Session) -> kill(Server, Session, #{}).
kill(Server0, Session0, Opts0) ->
    guarded(fun() ->
        C = connection(server_name(Server0), options(Opts0)), Session = session_name(Session0),
        case socket_state(maps:get(socket_path, C)) of
            absent -> {error, server_not_running};
            present -> with_existing(C#{session => "=" ++ Session}, fun(Ctl) ->
                tmux_control:cmd(Ctl, command(["kill-session", "-t", "=" ++ Session]), ?TIMEOUT)
            end)
        end
    end).

with_existing(C, Fun) ->
    Ctl = controller(C),
    try Fun(Ctl) after close(Ctl) end.

ensure_many(Server, Plans, Opts) ->
    lists:foreach(fun(P) ->
        try Ctl = ensure_one(Server, P, Opts), close(Ctl)
        catch throw:{tmux_py, Reason} ->
            fail({workspace_initialization_failed,
                  #{server => Server, session => maps:get(name, P), cause => Reason}})
        end
    end, lists:sort(fun(A, B) -> maps:get(name, A) < maps:get(name, B) end, Plans)).

ensure_one(Server, Plan, Opts) ->
    C = connection(Server, Opts), Session = maps:get(name, Plan),
    %% Local lock prevents duplicate new-window requests from simultaneous
    %% startup reconciliation and terminal-launch callbacks in the same VM.
    Result = global:trans({{?MODULE, maps:get(socket_path, C), Session}, self()},
        fun() -> ensure_server(C, Opts), ensure_locked(C, Plan, Opts) end, [node()]),
    case Result of aborted -> fail(workspace_lock_failed); Other -> Other end.

ensure_locked(C, Plan, Opts) ->
    Session = maps:get(name, Plan), [First | _] = maps:get(windows, Plan),
    Env = environment(Opts),
    Boot = C#{bootstrap_session => Session,
              bootstrap_window => maps:get(name, First),
              bootstrap_directory => maps:get(directory, First),
              environment => Env},
    Boot1 = case pane_command(First) of
        undefined -> Boot;
        Cmd -> Boot#{bootstrap_command => Cmd}
    end,
    Ctl = controller(Boot1),
    try
        refresh_environment(Ctl, Session, Env),
        Existing = existing_windows(Ctl, Session),
        _ = lists:foldl(fun(W, Acc) -> reconcile_window(Ctl, Session, W, Acc, Plan) end,
                        Existing, maps:get(windows, Plan)),
        setup_session(Ctl, Session, Opts),
        Ctl
    catch Class:Reason:Stack -> close(Ctl), erlang:raise(Class, Reason, Stack) end.

controller(C) ->
    case tmux_control:start(C) of
        {ok, Ctl} ->
            case tmux_control:await_ready(Ctl, ?TIMEOUT) of
                ok -> Ctl;
                {error, Reason} -> close(Ctl), fail({control_start_failed, Reason})
            end;
        {error, Reason} -> fail({control_start_failed, Reason})
    end.

existing_windows(Ctl, Session) ->
    Result = checked(Ctl, ["list-windows", "-t", "=" ++ Session,
                           "-F", "#{window_id}\t#{window_name}"]),
    [case binary:split(line_binary(Line), <<"\t">>) of
         [Id, Name] -> {Id, unicode:characters_to_list(Name)};
         _ -> fail(invalid_window_listing)
     end || Line <- maps:get(stdout, Result, [])].

reconcile_window(Ctl, Session, W, Existing, Plan) ->
    Name = maps:get(name, W), Filler = maps:get(filler, W, false),
    HasName = lists:any(fun({_Id, N}) -> N =:= Name end, Existing),
    AtMinimum = length(Existing) >= maps:get(target, Plan),
    case HasName orelse (Filler andalso AtMinimum) of
        true -> Existing;
        false ->
            Args = ["new-window", "-d", "-P", "-F", "#{window_id}",
                    "-t", "=" ++ Session ++ ":", "-n", Name,
                    "-c", maps:get(directory, W)],
            Args1 = append_command(Args, pane_command(W)),
            Result = checked(Ctl, Args1),
            Id = case maps:get(stdout, Result, []) of
                [I | _] -> line_binary(I);
                [] -> <<>>
            end,
            [{Id, Name} | Existing]
    end.

refresh_environment(Ctl, Session, Env) ->
    lists:foreach(fun({Name, Value}) ->
        lists:foreach(fun(Scope) ->
            Args = case Value of
                false -> ["set-environment"] ++ Scope ++ ["-u", Name];
                _ -> ["set-environment"] ++ Scope ++ [Name, Value]
            end,
            _ = checked(Ctl, Args)
        end, [["-g"], ["-t", "=" ++ Session]])
    end, Env).

%% Preserve the launcher's session presentation and local/remote SSH markers
%% without replaying commands in any existing pane or changing window names.
setup_session(Ctl, Session, Opts) ->
    {Fg, Bg} = case maps:get(remote, Opts) of
        true -> {"white", "red"};
        false -> {"black", "green"}
    end,
    Right = "#[fg=" ++ Fg ++ ",bg=" ++ Bg ++ ",bold] #h %H:%M:%S",
    Left = "#[fg=" ++ Fg ++ ",bg=" ++ Bg ++
           ",bold] #S #[fg=colour238,bg=colour234,nobold]",
    %% set-option uses pane-target parsing even for a session option. A bare
    %% =name is not an exact session component there; =name: is unambiguous.
    Target = "=" ++ Session ++ ":",
    _ = checked(Ctl, ["set-option", "-t", Target, "status-right", Right]),
    _ = checked(Ctl, ["set-option", "-t", Target, "status-left", Left]),
    %% Respect outer.conf / inner.conf. Forcing automatic-rename here used
    %% to override the outer policy and made name-based reconciliation unstable.
    case maps:get(remote, Opts) of
        true -> ok;
        false ->
            lists:foreach(fun(Key) ->
                _ = checked(Ctl, ["set-environment", "-g", "-u", Key]),
                _ = checked(Ctl, ["set-environment", "-t", "=" ++ Session, "-u", Key])
            end, ["SSH_HOST_STR", "SSH_TTY_SET"])
    end.

environment(Opts) ->
    Names = ["DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
             "SSH_AUTH_SOCK", "SSH_AGENT_PID", "LANG", "LC_ALL"],
    Inherited = maps:from_list([{N, os:getenv(N)} || N <- Names]),
    Override = case maps:get(environment, Opts, #{}) of
        M when is_map(M) -> M;
        L when is_list(L) -> maps:from_list(L);
        _ -> fail(invalid_environment)
    end,
    Env = maps:fold(fun(K0, V, Acc) ->
        K = text(K0),
        case lists:member(K, Names) of
            true -> maps:put(K, case V of false -> false; _ -> text(V) end, Acc);
            false -> fail({forbidden_environment_variable, K})
        end
    end, Inherited, Override),
    [{N, case maps:get(N, Env) of false -> false; V -> text(V) end} || N <- Names].

workspace_plan(Host, Opts) ->
    Names = case maps:find(sessions, Opts) of
        {ok, List} when is_list(List) -> [session_name(N) || N <- List];
        {ok, _} -> fail(invalid_session_list);
        error -> root_sessions(Host)
    end,
    Outers = [outer_plan(N, maps:get(N, Host, #{}), Opts, Host) || N <- unique(Names)],
    #{outer => Outers, inner => collect_inners(Outers)}.

outer_plan(Name, Config0, Opts, Host) ->
    Config = as_map(Config0), Dir = directory(maps:get("start_directory", Config, "~/")),
    Windows0 = as_map(maps:get("windows", Config, #{})),
    Windows = case mapping_entries(Windows0) of
        [] -> [{Name, maps:with(["shell_command"], Config)}];
        Ws -> Ws
    end,
    {Out, Inner} = lists:unzip([begin
        WName = window_name(W0), WC = as_map(WC0),
        IC = case maps:is_key("start_directory", WC) of
            true -> WC;
            false -> maps:put("start_directory", Dir, WC)
        end,
        case maps:find("shell_command", WC) of
            {ok, DirectCommand} ->
                %% An explicit outer command keeps its original placement.
                %% Only an omitted command requests the default inner wrapper.
                {#{name => WName, directory => directory(maps:get("start_directory", IC)),
                   command => configured_command(DirectCommand)}, []};
            error ->
                InnerName = session_name(maps:get("session_name", WC, WName)),
                %% tmux.py resolves an omitted outer command by the named
                %% top-level definition. Inline nested windows may override it.
                Base = as_map(maps:get(InnerName, Host, #{})),
                Merged = maps:merge(Base, WC),
                InnerConfig = case maps:is_key("start_directory", Merged) of
                    true -> Merged;
                    false -> Merged#{"start_directory" => Dir}
                end,
                Leaf = leaf_plan(InnerName, InnerConfig, Opts),
                Command = nested_command(InnerName, Opts),
                {#{name => WName, directory => maps:get(directory, Leaf), command => Command}, [Leaf]}
        end
    end || {W0, WC0} <- Windows]),
    pad_plan(#{name => Name, directory => Dir, windows => Out,
               inner => lists:append(Inner)}, Opts).

leaf_plan(Name, Config0, Opts) ->
    Config = as_map(Config0), Dir = directory(maps:get("start_directory", Config, "~/")),
    Raw = as_map(maps:get("windows", Config, #{})),
    Ws = case mapping_entries(Raw) of
        [] -> [#{name => window_name(Name), directory => Dir,
                 command => configured_command(maps:get("shell_command", Config, undefined))}];
        Entries -> [begin
            WC = as_map(V),
            #{name => window_name(K),
              directory => directory(maps:get("start_directory", WC, Dir)),
              command => configured_command(maps:get("shell_command", WC, undefined))}
        end || {K, V} <- Entries]
    end,
    pad_plan(#{name => Name, directory => Dir, windows => Ws}, Opts).

pad_plan(Plan, Opts) ->
    Ws = maps:get(windows, Plan), Target = max(maps:get(min_windows, Opts), length(Ws)),
    Names = [maps:get(name, W) || W <- Ws],
    Fill = filler_windows(Target - length(Ws), maps:get(name, Plan), maps:get(directory, Plan),
                          Names, 1, []),
    Plan#{windows := Ws ++ Fill, target => Target}.
filler_windows(0, _Session, _Dir, _Names, _N, Acc) -> lists:reverse(Acc);
filler_windows(Need, Session, Dir, Names, N, Acc) ->
    Name = case N of 1 -> Session; _ -> Session ++ "-" ++ integer_to_list(N) end,
    case lists:member(Name, Names) of
        true -> filler_windows(Need, Session, Dir, Names, N + 1, Acc);
        false -> filler_windows(Need - 1, Session, Dir, [Name | Names], N + 1,
                                [#{name => Name, directory => Dir, filler => true,
                                   command => undefined} | Acc])
    end.

collect_inners(Outers) ->
    lists:foldl(fun(Outer, Acc0) ->
        lists:foldl(fun(Inner, Acc) ->
            Name = maps:get(name, Inner),
            case maps:find(Name, Acc) of
                error -> maps:put(Name, Inner, Acc);
                {ok, Inner} -> Acc;
                {ok, _Different} -> fail({conflicting_inner_session, Name})
            end
        end, Acc0, maps:get(inner, Outer, []))
    end, #{}, Outers).

nested_command(Session, Opts) ->
    C = connection(server_name(maps:get(inner_server, Opts)), nested_opts(Opts)),
    Args = ["env", "-u", "TMUX", "-u", "TMUX_PANE", maps:get(tmux_path, C)] ++
           connection_args(C) ++ ["attach-session", "-E", "-t", "=" ++ Session],
    string:join([shell_quote(A) || A <- Args], " ").

%% Explicit shared socket/config options describe the requested outer server;
%% an inner endpoint can be supplied separately without reusing that socket.
nested_opts(Opts) ->
    O0 = maps:without([socket_path, config_file], Opts),
    O1 = case maps:find(inner_socket_path, Opts) of
        {ok, S} -> O0#{socket_path => S}; error -> O0
    end,
    case maps:find(inner_config_file, Opts) of
        {ok, F} -> O1#{config_file => F}; error -> O1
    end.
connection_args(C) ->
    Flags = case maps:get(no_start_server, C, false) of true -> ["-N"]; false -> [] end,
    Config = case maps:get(config_file, C) of undefined -> []; F -> ["-f", F] end,
    Flags ++ Config ++ ["-S", maps:get(socket_path, C)].

%% Packaged-user-runtime servers live in their own user-manager cgroups. A restart of
%% erm-user must not kill them; stopping graphical-session.target at logout
%% does stop newly owned servers. Adopt a live socket without mutation; an
%% owned socket inode alone may be left behind after its server has exited.
systemd_servers(Opts) ->
    case maps:get(systemd_servers, Opts, auto) of
        auto -> os:getenv("ERM_MANAGED_SESSION") =:= "1" orelse user_service();
        true -> true;
        false -> false;
        _ -> fail(invalid_systemd_servers_option)
    end.
ensure_server(#{no_start_server := false}, _Opts) -> ok;
ensure_server(C, Opts) ->
    Socket = maps:get(socket_path, C),
    Result = global:trans({{?MODULE, server_owner, Socket}, self()}, fun() ->
        case server_liveness(Socket, Opts) of
            live -> ok;
            absent -> start_owned_server(C, Opts);
            stale -> start_owned_server(C, Opts)
        end
    end, [node()]),
    case Result of aborted -> fail(server_owner_lock_failed); Other -> Other end.
start_owned_server(C, Opts) ->
    SystemdRun = executable(maps:get(systemd_run_path, Opts)),
    Helper = server_helper(Opts),
    Socket = maps:get(socket_path, C),
    Digest = binary:encode_hex(crypto:hash(sha256, unicode:characters_to_binary(Socket))),
    Unit = "erm-tmux-" ++ string:lowercase(binary_to_list(binary:part(Digest, 0, 16))),
    Env = environment(Opts),
    Unset = lists:usort(["TMUX", "TMUX_PANE"] ++ [K || {K, false} <- Env]),
    SetEnv = ["--setenv=" ++ K ++ "=" ++ V || {K, V} <- Env, V =/= false],
    PathEnv = case os:getenv("PATH") of false -> []; Path -> ["--setenv=PATH=" ++ Path] end,
    Config = case maps:get(config_file, C) of undefined -> []; F -> ["--config", F] end,
    Command = [Helper, "--tmux", maps:get(tmux_path, C), "--socket", Socket] ++ Config,
    Settings = ["--property=Type=exec", "--property=UMask=0077",
            "--property=KillMode=control-group", "--property=PartOf=graphical-session.target",
            "--property=UnsetEnvironment=" ++ string:join(Unset, " ")] ++
            lists:sort(SetEnv ++ PathEnv),
    Profile = owner_digest(["erm-tmux-owner-v2"] ++ Command ++ ["<settings>"] ++ Settings),
    Description = owner_description(Command, Profile),
    Args = ["--user", "--quiet", "--collect", "--unit=" ++ Unit,
            "--description=" ++ Description] ++ Settings ++
           %% The helper serializes ERM starters with a separate owner lock.
           %% tmux -D must acquire its own native .lock without the helper
           %% holding it. This independent unit owns startup and cleanup.
           %% systemd-run resolves the executable path before expansion.
           %% Keep that path literal; only ExecStart arguments need $$.
           ["--", Helper] ++ [owner_literal(A) || A <- tl(Command)],
    Owner = #{unit => Unit, command => Command, args => Args,
              runner => SystemdRun, connection => C, options => Opts,
              recreate => true, reset_done => false,
              base_unit => Unit, profile => Profile, description => Description,
              migrated => false, start_attempted => false,
              until => erlang:monotonic_time(millisecond) + owner_recovery_ms(Opts)},
    case guard_owner_family(Owner) of
        live -> ok;
        clear ->
            case run_owner_command(SystemdRun, Args) of
                {ok, _} ->
                    wait_owned_socket(Socket, Opts, erlang:monotonic_time(millisecond) + ?TIMEOUT + 1000);
                {error, Reason} ->
                    %% --collect does not replace a still-loaded unit. Check
                    %% both the socket and the exact owner before recovery.
                    recover_owned_server(Owner#{start_error => Reason,
                        until => erlang:monotonic_time(millisecond) + owner_recovery_ms(Opts)})
            end
    end.

owner_description(Command) ->
    "ERM tmux server owner v1 " ++ owner_digest(Command).
owner_description(Command, Profile) ->
    "ERM tmux server owner v2 " ++ owner_digest(Command) ++ " " ++ Profile.
owner_digest(Parts) ->
    Digest = crypto:hash(sha256, unicode:characters_to_binary(lists:join([0], Parts))),
    string:lowercase(binary_to_list(binary:encode_hex(Digest))).

%% systemd expands dollars in ExecStart even though argv came over D-Bus.
%% Escape them without requiring systemd 254's --expand-environment option.
owner_literal(Arg) -> lists:flatten(string:replace(Arg, "$", "$$", all)).

recover_owned_server(Owner = #{connection := C, options := Opts}) ->
    case server_liveness(maps:get(socket_path, C), Opts) of
        live -> ok;
        _ ->
            case owner_unit(Owner) of
                {ok, #{"LoadState" := "not-found"}} -> recreate_owned_server(Owner);
                {ok, State} -> recover_owner_state(State, Owner);
                {error, Reason} -> owner_failed({unit_query_failed, Reason}, #{}, Owner)
            end
    end.

recover_owner_state(State, Owner) ->
    case matching_owner(State, Owner) of
        false -> owner_failed(unit_identity_mismatch, State, Owner);
        true ->
            case maps:get("ActiveState", State) of
                Active when Active =:= "active"; Active =:= "activating";
                            Active =:= "reloading" ->
                    wait_owner_recovery(owner_unit_not_ready, State, Owner);
                "deactivating" -> owner_failed(owner_unit_stopping, State, Owner);
                "failed" -> reset_failed_owner(State, Owner);
                "inactive" ->
                    case quiescent_owner(State) andalso maps:get("SubState", State) =:= "dead" of
                        true -> reuse_inactive_owner(State, Owner);
                        false -> owner_failed(owner_unit_busy, State, Owner)
                    end;
                _ -> owner_failed(unexpected_owner_unit_state, State, Owner)
            end
    end.

reset_failed_owner(State, Owner = #{reset_done := false, recreate := true, start_attempted := false}) ->
    case quiescent_owner(State) of
        false -> owner_failed(owner_unit_busy, State, Owner);
        true ->
            %% Recheck after the unit query: a competing starter may now
            %% have a usable socket. Resetting is never a stop or restart.
            C = maps:get(connection, Owner), Opts = maps:get(options, Owner),
            case server_liveness(maps:get(socket_path, C), Opts) of
                live -> ok;
                _ ->
                    Result = owner_systemctl(Owner,
                        ["--user", "reset-failed", "--", maps:get(unit, Owner) ++ ".service"]),
                    case Result of
                        {ok, _} ->
                            wait_owner_recovery(owner_unit_retained, State, Owner#{reset_done => true});
                        {error, Reason} ->
                            owner_failed({unit_reset_failed, Reason}, State, Owner)
                    end
            end
    end;
reset_failed_owner(State, Owner) -> owner_failed(owner_unit_failed, State, Owner).

reuse_inactive_owner(State, Owner = #{description := Description}) ->
    case maps:get("Description", State) =:= Description of
        true -> start_existing_owner(State, Owner);
        false -> migrate_inactive_owner(State, Owner)
    end.

start_existing_owner(State, Owner = #{start_attempted := true}) ->
    owner_failed(owner_unit_start_failed, State, Owner);
start_existing_owner(_State, Owner = #{connection := C, options := Opts}) ->
    Socket = maps:get(socket_path, C),
    case guard_owner_family(Owner) of
        live -> ok;
        clear ->
            %% start is idempotent if another starter wins; fail mode refuses
            %% to replace a stop job queued after the preceding state query.
            Args = ["--user", "--job-mode=fail", "start", "--", maps:get(unit, Owner) ++ ".service"],
            Next = Owner#{start_attempted => true},
            case owner_systemctl(Next, Args) of
                {ok, _} ->
                    wait_owned_socket(Socket, Opts, erlang:monotonic_time(millisecond) + ?TIMEOUT + 1000);
                {error, Reason} ->
                    %% GC can remove an inactive unit between show and start.
                    %% Recreate only when a fresh query explicitly says absent.
                    recover_owned_server(Next#{reuse_error => Reason})
            end
    end.

migrate_inactive_owner(State, Owner = #{migrated := true}) ->
    owner_failed(owner_launch_profile_mismatch, State, Owner);
migrate_inactive_owner(State, Owner = #{connection := C, options := Opts}) ->
    case server_liveness(maps:get(socket_path, C), Opts) of
        live -> ok;
        _ ->
            %% A legacy or older-profile unit has immutable captured execution
            %% settings. Confirm it is still quiescent before selecting one
            %% deterministic unit for the current settings. Never bypass an
            %% active/stopping owner or create a fresh name on every retry.
            case owner_unit(Owner) of
                {ok, State} -> create_profile_owner(Owner);
                {ok, #{"LoadState" := "not-found"}} -> recreate_owned_server(Owner);
                {ok, Changed} -> recover_owner_state(Changed, Owner);
                {error, Reason} -> owner_failed({unit_query_failed, Reason}, State, Owner)
            end
    end.

create_profile_owner(Owner = #{base_unit := Base, profile := Profile, args := Args}) ->
    Unit = Base ++ "-" ++ lists:sublist(Profile, 16),
    NewArgs = [case lists:prefix("--unit=", Arg) of
                  true -> "--unit=" ++ Unit;
                  false -> Arg
              end || Arg <- Args],
    Next = Owner#{unit => Unit, args => NewArgs, migrated => true,
                  reset_done => false, start_attempted => false},
    %% Inspect before creating: this stable profile unit may itself have
    %% survived a prior restart. A matching inactive one is started in place.
    recover_owned_server(Next).

%% A prior login may have left another profile unit for this same endpoint.
%% Its socket can disappear while its process or stop job is still alive.
%% Check siblings before every create/start; the helper lock covers startup,
%% not the whole lifetime of an already-running server.
guard_owner_family(Owner = #{connection := C, options := Opts}) ->
    case server_liveness(maps:get(socket_path, C), Opts) of
        live -> live;
        _ ->
            case owner_family(Owner) of
                {ok, Units} ->
                    Target = maps:get(unit, Owner) ++ ".service",
                    check_owner_siblings([U || U <- Units, U =/= Target], Owner);
                {error, Reason} -> owner_family_failed({owner_family_query_failed, Reason}, #{}, Owner)
            end
    end.

owner_family(Owner = #{base_unit := Base}) ->
    Args = ["--user", "list-units", "--all", "--plain", "--no-legend", "--no-pager",
            "--full", "--type=service", "--", Base ++ ".service", Base ++ "-*.service"],
    case owner_systemctl(Owner, Args) of
        {ok, Output} ->
            try
                Rows = [string:lexemes(Row, " \t\r") || Row <-
                    string:split(unicode:characters_to_list(Output), "\n", all)],
                Names = [case Row of
                             [Name, _Load, _Active, _Sub | _] -> Name;
                             _ -> throw(invalid_owner_family_output)
                         end || Row <- Rows, Row =/= []],
                %% Pattern matching only discovers candidates. Each accepted
                %% unit is subsequently checked by its exact properties.
                {ok, lists:usort([Name || Name <- Names,
                    re:run(Name, "^" ++ Base ++ "(-[0-9a-f]{16})?\\.service$",
                           [{capture, none}]) =:= match])}
            catch _:_ -> {error, invalid_owner_family_output} end;
        Error -> Error
    end.

check_owner_siblings([], #{connection := C, options := Opts}) ->
    case server_liveness(maps:get(socket_path, C), Opts) of live -> live; _ -> clear end;
check_owner_siblings([Unit | Rest], Owner) ->
    Sibling = Owner#{unit => filename:rootname(Unit, ".service")},
    case owner_unit(Sibling) of
        {ok, #{"LoadState" := "not-found"}} -> check_owner_siblings(Rest, Owner);
        {ok, State} ->
            case matching_owner(State, Sibling) of
                false -> owner_family_failed(unit_identity_mismatch, State, Sibling);
                true ->
                    QuietState = lists:member(
                        {maps:get("ActiveState", State), maps:get("SubState", State)},
                        [{"inactive", "dead"}, {"failed", "failed"}]),
                    case QuietState andalso quiescent_owner(State) of
                        true -> check_owner_siblings(Rest, Owner);
                        false -> owner_family_failed(owner_sibling_not_quiescent, State, Sibling)
                    end
            end;
        {error, Reason} -> owner_family_failed({unit_query_failed, Reason}, #{}, Sibling)
    end.

owner_family_failed(Reason, State, Owner = #{connection := C, options := Opts}) ->
    %% A competing owner may have published its listener during inspection.
    case server_liveness(maps:get(socket_path, C), Opts) of
        live -> live;
        _ -> owner_failed(Reason, State, Owner)
    end.

quiescent_owner(State) ->
    maps:get("MainPID", State) =:= "0" andalso
    maps:get("ControlPID", State) =:= "0" andalso
    lists:member(maps:get("Job", State), ["", "0"]).

wait_owner_recovery(Reason, State, Owner = #{until := Until}) ->
    Remaining = Until - erlang:monotonic_time(millisecond),
    case Remaining =< 100 of
        true -> owner_failed(Reason, State, Owner);
        false ->
            receive after min(100, Remaining div 2) -> recover_owned_server(Owner) end
    end.

recreate_owned_server(Owner = #{recreate := false}) ->
    owner_failed(owner_unit_creation_failed, #{"LoadState" => "not-found"}, Owner);
recreate_owned_server(Owner = #{connection := C, options := Opts}) ->
    case erlang:monotonic_time(millisecond) < maps:get(until, Owner) of
        true -> ok;
        false -> owner_failed(owner_recovery_timeout, #{"LoadState" => "not-found"}, Owner)
    end,
    Socket = maps:get(socket_path, C),
    case guard_owner_family(Owner) of
        live -> ok;
        clear ->
            case run_owner_command(maps:get(runner, Owner), maps:get(args, Owner)) of
                {ok, _} ->
                    wait_owned_socket(Socket, Opts, erlang:monotonic_time(millisecond) + ?TIMEOUT + 1000);
                {error, Reason} ->
                    recover_owned_server(Owner#{recreate => false, retry_error => Reason})
            end
    end.

owner_properties() ->
    ["Id", "LoadState", "ActiveState", "SubState", "Transient", "FragmentPath",
     "Description", "MainPID", "ControlPID", "Job", "Result", "ExecMainStatus"].

owner_unit(Owner) ->
    Unit = maps:get(unit, Owner) ++ ".service",
    Args = ["--user", "show", "--all"] ++
           ["--property=" ++ P || P <- owner_properties()] ++ ["--", Unit],
    case owner_systemctl(Owner, Args) of
        {ok, Output} -> parse_owner_unit(Output, Unit);
        {error, {exit_status, _, Output}} = Error ->
            case parse_owner_unit(Output, Unit) of
                {ok, #{"LoadState" := "not-found"}} = Missing -> Missing;
                _ -> Error
            end;
        {error, _} = Error -> Error
    end.

parse_owner_unit(Output, Unit) ->
    try
        Rows = string:split(unicode:characters_to_list(Output), "\n", all),
        Pairs = [case string:split(Row, "=", leading) of
                     [Key, Value] -> {Key, Value};
                     _ -> throw(invalid_unit_output)
                 end || Row <- Rows, Row =/= ""],
        State = maps:from_list(Pairs),
        true = length(Pairs) =:= map_size(State),
        Unit = maps:get("Id", State),
        case maps:get("LoadState", State) of
            "not-found" -> {ok, State};
            _ ->
                true = lists:all(fun(P) -> maps:is_key(P, State) end, owner_properties()),
                {ok, State}
        end
    catch _:_ -> {error, invalid_unit_output} end.

matching_owner(State, #{unit := Unit, command := Command}) ->
    Runtime = os:getenv("XDG_RUNTIME_DIR", "/run/user/" ++ integer_to_list(uid())),
    Fragment = filename:join([Runtime, "systemd", "transient", Unit ++ ".service"]),
    Description = maps:get("Description", State),
    maps:get("LoadState", State) =:= "loaded" andalso
    maps:get("Transient", State) =:= "yes" andalso
    maps:get("FragmentPath", State) =:= Fragment andalso
    (Description =:= owner_description(Command) orelse
     profile_owner_description(Description, Command) orelse
     legacy_owner_description(Description, Command)).

profile_owner_description(Description, Command) ->
    Prefix = "ERM tmux server owner v2 " ++ owner_digest(Command) ++ " ",
    case lists:prefix(Prefix, Description) of
        true -> re:run(lists:nthtail(length(Prefix), Description), "^[0-9a-f]{64}$",
                       [{capture, none}]) =:= match;
        false -> false
    end.

legacy_owner_description(Description, Command) ->
    %% Older packages used systemd-run's generated description. Only accept
    %% unambiguous unquoted arguments; do not guess its shell escaping.
    Simple = lists:all(fun(A) -> re:run(A, "^[A-Za-z0-9_./-]+$", [{capture, none}]) =:= match end,
                       Command),
    Joined = string:join(Command, " "),
    Simple andalso (Description =:= Joined orelse Description =:= "[systemd-run] " ++ Joined).

owner_systemctl(#{options := Opts, until := Until}, Args) ->
    Remaining = max(0, Until - erlang:monotonic_time(millisecond)),
    %% Manager output is parsed as data, even when the desktop forces ANSI
    %% colors or terminal hyperlinks for interactive commands.
    Env = [{"SYSTEMD_COLORS", "0"}, {"SYSTEMD_URLIFY", "0"}],
    try run_owner_command(executable(maps:get(systemctl_path, Opts)), Args,
                          min(?TIMEOUT, Remaining), Env)
    catch
        throw:{tmux_py, Reason} -> {error, Reason};
        Class:Reason -> {error, {Class, Reason}}
    end.

owner_failed(Reason, State, Owner) ->
    Details = (maps:with([start_error, retry_error, reuse_error], Owner))#{cause => Reason,
                unit_state => maps:without(["Description"], State)},
    fail({tmux_server_owner_failed, maps:get(unit, Owner), Details}).

-ifdef(TEST).
owner_recovery_ms(Opts) -> maps:get(test_owner_recovery_ms, Opts, 3000).
-else.
owner_recovery_ms(_Opts) -> 3000.
-endif.

server_helper(Opts) ->
    case maps:find(server_helper_path, Opts) of
        {ok, Path} -> executable(Path);
        error ->
            case code:priv_dir(erm) of
                {error, Reason} -> fail({tmux_server_helper_unavailable, Reason});
                Priv -> executable(filename:join([Priv, "bin", "erm_tmux_server"]))
            end
    end.

server_liveness(Socket, Opts) ->
    case socket_state(Socket) of
        absent -> absent;
        present ->
            case socket_probe(Socket, Opts) of
                ok -> live;
                {error, econnrefused} -> stale;
                {error, enoent} -> absent;
                {error, Reason} -> fail({tmux_socket_probe_failed, Socket, Reason})
            end
    end.

%% Tests run where AF_UNIX may be denied. Only a TEST build can substitute
%% the transport; no release option or environment variable bypasses probing.
-ifdef(TEST).
socket_probe(Socket, Opts) ->
    case maps:find(test_socket_probe, Opts) of
        {ok, Probe} when is_function(Probe, 1) -> Probe(Socket);
        error -> connect_socket(Socket)
    end.
-else.
socket_probe(Socket, _Opts) -> connect_socket(Socket).
-endif.
connect_socket(Socket) ->
    %% The socket backend does not support local addresses on every OTP.
    case gen_tcp:connect({local, Socket}, 0,
                         [{inet_backend, inet}, binary, {active, false}], 1000) of
        {ok, Peer} -> gen_tcp:close(Peer), ok;
        {error, _} = Error -> Error
    end.
run_owner_command(Exe, Args) ->
    run_owner_command(Exe, Args, ?TIMEOUT).
run_owner_command(Exe, Args, Timeout) ->
    run_owner_command(Exe, Args, Timeout, []).
run_owner_command(_Exe, _Args, Timeout, _Env) when Timeout =< 0 -> {error, timeout};
run_owner_command(Exe, Args, Timeout, Env) ->
    Port = open_port({spawn_executable, Exe},
                     [binary, exit_status, stderr_to_stdout, {args, Args}, {env, Env}]),
    try wait_owner_command(Port, erlang:monotonic_time(millisecond) + Timeout, <<>>)
    after try port_close(Port) catch error:badarg -> ok end end.
wait_owner_command(_Port, _Until, Output) when byte_size(Output) > 65536 ->
    {error, output_too_large};
wait_owner_command(Port, Until, Output) ->
    Remaining = max(0, Until - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Chunk}} -> wait_owner_command(Port, Until, <<Output/binary, Chunk/binary>>);
        {Port, {exit_status, 0}} -> {ok, Output};
        {Port, {exit_status, Status}} -> {error, {exit_status, Status, Output}}
    after Remaining -> {error, timeout}
    end.
wait_owned_socket(Socket, Opts, Until) ->
    case server_liveness(Socket, Opts) of
        live -> ok;
        _ ->
            case erlang:monotonic_time(millisecond) >= Until of
                true -> fail({tmux_server_owner_not_ready, Socket});
                false -> receive after 20 -> wait_owned_socket(Socket, Opts, Until) end
            end
    end.


host_config(Opts) ->
    case windows_config(Opts) of
        undefined -> #{};
        File ->
            Documents = try yamerl_constr:file(File)
                        catch C:R -> fail({yaml_error, C, R}) end,
            Document = case Documents of
                [D] -> D;
                {ok, [D]} -> D;
                _ -> fail(expected_one_yaml_document)
            end,
            M = as_map(ordered_yaml_value(Document)),
            Host = as_map(maps:get("windows", M, #{})),
            Entries = [{session_name(K), as_map(V)} || {K, V} <- mapping_entries(Host)],
            (maps:from_list(Entries))#{'$erm_order' => [K || {K, _} <- Entries]}
    end.

%% Only mapping-shaped lists become maps. Scalar charlists and sequences keep
%% their representation instead of becoming empty maps through a comprehension.
yaml_value(M) when is_map(M) ->
    maps:from_list([{text(K), yaml_value(V)} || {K, V} <- maps:to_list(M)]);
yaml_value([]) -> [];
yaml_value(L) when is_list(L) ->
    case lists:all(fun({_, _}) -> true; (_) -> false end, L) of
        true -> maps:from_list([{text(K), yaml_value(V)} || {K, V} <- L]);
        false -> [yaml_value(V) || V <- L]
    end;
yaml_value(V) -> V.
as_map(M) when is_map(M) -> M;
as_map([]) -> #{};
as_map(_) -> fail(expected_yaml_mapping).

windows_config(Opts) ->
    case maps:get(windows_config, Opts, ?DEFAULT_YAML) of
        undefined -> undefined;
        false -> undefined;
        F ->
            case text(F) =:= ?DEFAULT_YAML of
                true -> preferred_config(F, "configs/default.yml", Opts);
                false -> find_config(F, true)
            end
    end.
%% A user file always wins. Bundled files are a fallback, never copied over
%% an existing ~/.tmux tree. An explicitly supplied missing file is an error.
preferred_config(File, BundledRelative, Opts) ->
    case find_config(File, false) of
        undefined -> bundled_config(BundledRelative, Opts);
        Found -> Found
    end.
bundled_config(Relative, Opts) ->
    case maps:get(use_bundled_config, Opts, true) of
        false -> undefined;
        true ->
            Base = case maps:find(bundled_config_dir, Opts) of
                {ok, Dir} -> absolute_path(Dir);
                error -> case code:priv_dir(erm) of
                    {error, _} -> undefined;
                    Priv -> filename:join(Priv, "tmux")
                end
            end,
            case Base of
                undefined -> undefined;
                _ ->
                    Path = filename:join(Base, Relative),
                    case filelib:is_regular(Path) of true -> Path; false -> undefined end
            end;
        _ -> fail(invalid_use_bundled_config)
    end.

%% yamerl's default mapping representation retains insertion order, unlike an
%% Erlang map. Keep that order privately so numeric window shortcuts match
%% tmux.py. Scalar strings and the public yaml_value/1 contract are unchanged.
ordered_yaml_value(M) when is_map(M) ->
    ordered_yaml_value(lists:sort(maps:to_list(M)));
ordered_yaml_value([]) -> [];
ordered_yaml_value(L) when is_list(L) ->
    case lists:all(fun({_, _}) -> true; (_) -> false end, L) of
        true ->
            Pairs = [{text(K), ordered_yaml_value(V)} || {K, V} <- L],
            (maps:from_list(Pairs))#{'$erm_order' => [K || {K, _} <- Pairs]};
        false -> [ordered_yaml_value(V) || V <- L]
    end;
ordered_yaml_value(V) -> yaml_value(V).
mapping_entries(M) ->
    Keys = maps:get('$erm_order', M, lists:sort(maps:keys(M))),
    [{K, maps:get(K, M)} || K <- unique(Keys), K =/= '$erm_order', maps:is_key(K, M)].
unique(Names) ->
    lists:reverse(lists:foldl(fun(N, Acc) ->
        case lists:member(N, Acc) of true -> Acc; false -> [N | Acc] end
    end, [], Names)).
root_sessions(Host) ->
    Names = [K || {K, _} <- mapping_entries(Host)],
    Referenced = lists:append([begin
        Windows = as_map(maps:get("windows", Config, #{})),
        [session_name(maps:get("session_name", as_map(W), K))
         || {K, W} <- mapping_entries(Windows),
            not maps:is_key("shell_command", as_map(W)),
            session_name(maps:get("session_name", as_map(W), K)) =/= ParentName]
    end || {ParentName, Config} <- mapping_entries(Host)]),
    case [N || N <- Names, not lists:member(N, Referenced)] of
        [] when Names =:= [] -> ["main"];
        [] -> fail(cyclic_workspace_roots);
        Roots -> Roots
    end.

%% The same options work for public inner queries and nested attachments;
%% config_file/socket_path always describe the outer side of the pair.
server_opts(Server, Opts) ->
    Outer = server_name(maps:get(outer_server, Opts)),
    Inner = server_name(maps:get(inner_server, Opts)),
    case Outer =:= Inner of true -> fail(identical_tmux_servers); false -> ok end,
    case Server =:= Inner of
        true -> nested_opts(Opts);
        false -> Opts
    end.

find_config(F0, Required) ->
    F = expand(text(F0)), Base = filename:basename(F),
    %% Search order is intentionally the existing launcher's order.
    Search = [F, expand("~/.tmux/" ++ Base), expand("~/.tmuxpy/" ++ Base),
              expand("~/.local/etc/tmuxpy/" ++ Base),
              "/usr/local/etc/tmuxpy/" ++ Base, "/etc/tmuxpy/" ++ Base],
    case [filename:absname(P) || P <- Search, filelib:is_regular(P)] of
        [Found | _] -> Found;
        [] when Required -> fail({tmux_config_not_found, F});
        [] -> undefined
    end.

socket_path(Server, Opts) ->
    case maps:find(socket_path, Opts) of
        {ok, S0} -> S = absolute_path(S0), _ = socket_state(S), S;
        error ->
            Tmp = absolute_path(maps:get(tmpdir, Opts)),
            Custom = filename:join(Tmp, "tmux_" ++ Server ++ "_socket"),
            case Tmp =:= "/tmp" of
                false -> _ = socket_state(Custom), Custom;
                true ->
                    Base = case os:getenv("TMUX_TMPDIR") of
                        false -> "/tmp"; [] -> "/tmp"; B -> absolute_path(B)
                    end,
                    Private = filename:join(Base, "tmux-" ++ integer_to_list(uid())),
                    ensure_private_directory(Private),
                    Named = filename:join(Private, Server),
                    select_socket(Custom, legacy_socket_state(Custom), {Named, socket_state(Named)})
            end
    end.
select_socket(Custom, present, {_Named, absent}) -> Custom;
select_socket(_Custom, absent, {Named, present}) -> Named;
select_socket(_Custom, absent, {Named, absent}) -> Named;
select_socket(Custom, present, {Named, present}) ->
    case same_file(Custom, Named) of
        true -> Custom;
        false -> fail({ambiguous_tmux_servers, Custom, Named})
    end.
%% Legacy /tmp sockets are shared names. Another Unix account's legacy
%% server must not prevent this user's login, and must never be adopted.
legacy_socket_state(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{uid = Owner}} ->
            case Owner =:= uid() of true -> socket_state(Path); false -> absent end;
        _ -> socket_state(Path)
    end.
ensure_private_directory(Path) ->
    case file:make_dir(Path) of
        ok ->
            case file:change_mode(Path, 8#700) of
                ok -> verify_private_directory(Path);
                {error, Reason} -> fail({tmux_directory_unavailable, Path, Reason})
            end;
        {error, eexist} -> verify_private_directory(Path);
        {error, Reason} -> fail({tmux_directory_unavailable, Path, Reason})
    end.
verify_private_directory(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = directory, uid = Owner, mode = Mode}} ->
            case Owner =:= uid() andalso (Mode band 8#077) =:= 0 of
                true -> ok;
                false -> fail({unsafe_tmux_directory, Path})
            end;
        _ -> fail({unsafe_tmux_directory, Path})
    end.

same_file(A, B) ->
    {ok, IA} = file:read_file_info(A), {ok, IB} = file:read_file_info(B),
    IA#file_info.inode =:= IB#file_info.inode andalso
    IA#file_info.major_device =:= IB#file_info.major_device andalso
    IA#file_info.minor_device =:= IB#file_info.minor_device.
socket_state(Path) ->
    case file:read_link_info(Path) of
        {error, enoent} -> absent;
        {ok, #file_info{type = other, uid = Owner, mode = Mode}} ->
            case Owner =:= uid() andalso (Mode band 8#170000) =:= 8#140000 of
                true -> present;
                false -> fail({unsafe_tmux_socket, Path})
            end;
        {ok, _} -> fail({unsafe_tmux_socket, Path});
        {error, Reason} -> fail({tmux_socket_unreadable, Path, Reason})
    end.
uid() ->
    case file:read_file_info("/proc/self") of
        {ok, #file_info{uid = U}} -> U;
        _ -> fail(cannot_determine_user_id)
    end.

options(O0) ->
    O = case O0 of M when is_map(M) -> M; L when is_list(L) -> maps:from_list(L);
                    _ -> fail(invalid_options) end,
    Opts = maps:merge(default_opts(), O),
    N = maps:get(min_windows, Opts),
    case is_integer(N) andalso N >= 1 andalso N =< 100 of
        true -> ok;
        false -> fail(invalid_min_windows)
    end,
    case is_boolean(maps:get(remote, Opts)) andalso is_boolean(maps:get(detached, Opts)) of
        true -> Opts;
        false -> fail(invalid_launch_mode)
    end.
server_name(S0) ->
    S = text(S0),
    case S =/= [] andalso length(S) =< 64 andalso S =/= "." andalso S =/= ".." andalso
         lists:all(fun(C) -> (C >= $a andalso C =< $z) orelse
                            (C >= $A andalso C =< $Z) orelse
                            (C >= $0 andalso C =< $9) orelse lists:member(C, "_.-") end, S) of
        true -> S;
        false -> fail(invalid_server_name)
    end.
session_name(S0) ->
    S = text(S0),
    case S =/= [] andalso length(S) =< 200 andalso
         not lists:any(fun(C) -> C =:= $: orelse C =:= $. end, S) of
        true -> S;
        false -> fail(invalid_session_name)
    end.
window_name(S0) ->
    S = text(S0),
    case S =/= [] andalso length(S) =< 200 andalso
         not lists:any(fun(C) -> C =:= $: end, S) of
        true -> S;
        false -> fail(invalid_window_name)
    end.
configured_command(undefined) -> undefined;
configured_command(false) -> undefined;
configured_command([]) -> undefined;
configured_command(C) -> text(C).

%% Decide in ERM before new-session or new-window. An existing tmux server
%% can predate this login and does not inherit the launcher's environment.
pane_command(#{command := Cmd, directory := Dir}) when is_list(Cmd) ->
    case string:lexemes(Cmd, " \t") =:= ["rebar3", "shell"] andalso
         filelib:is_regular(filename:join([Dir, "apps", "damage", "src", "damage.app.src"])) of
        true ->
            case os:getenv("ERM_UNIFIED_SESSION") of
                %% Only the system service owns Damage, even when offline.
                "1" -> undefined;
                _ -> damage_shell_command()
            end;
        false -> Cmd
    end;
pane_command(W) -> maps:get(command, W, undefined).

damage_shell_command() ->
    case code:priv_dir(erm) of
        {error, Why} -> fail({damage_shell_launcher_unavailable, Why});
        Priv -> "exec sh " ++ shell_quote(filename:join([Priv, "bin", "erm_damage_shell"]))
    end.

append_command(Args, undefined) -> Args;
append_command(Args, C) -> Args ++ [C].
directory(D) -> absolute_path(D).
absolute_path(P0) ->
    P = expand(text(P0)),
    case filename:pathtype(P) of absolute -> P; _ -> fail({relative_path, P}) end.
expand([$~, $/ | Rest]) ->
    case os:getenv("HOME") of false -> fail(home_unavailable); H -> filename:join(H, Rest) end;
expand("~") -> expand("~/");
expand(P) -> P.
executable(P0) ->
    P = text(P0),
    Found = case filename:pathtype(P) of
        absolute -> P;
        _ -> case os:find_executable(P) of false -> fail({executable_not_found, P}); E -> E end
    end,
    case file:read_file_info(Found) of
        {ok, #file_info{type = regular, mode = M}} when M band 8#111 =/= 0 -> Found;
        _ -> fail({executable_not_found, P})
    end.
text(B) when is_binary(B) -> text(unicode:characters_to_list(B));
text(A) when is_atom(A) -> text(atom_to_list(A));
text(L) when is_list(L) ->
    case lists:all(fun(C) -> is_integer(C) andalso C >= 32 andalso C =/= 127 end, L) of
        true -> L;
        false -> fail(invalid_text)
    end;
text(_) -> fail(invalid_text).
command(Args) -> iolist_to_binary(lists:join(" ", [tmux_control:quote(A) || A <- Args])).
shell_quote(S) -> "'" ++ lists:flatten(string:replace(text(S), "'", "'\"'\"'", all)) ++ "'".
checked(Ctl, Args) ->
    case tmux_control:cmd(Ctl, command(Args), ?TIMEOUT) of
        {ok, Map} -> Map;
        {error, Reason, Output} -> fail({tmux_command_failed, Reason, Output});
        {error, Reason} -> fail({tmux_command_failed, Reason})
    end.
line_binary(B) when is_binary(B) -> B;
line_binary(L) when is_list(L) -> unicode:characters_to_binary(L).
close(Ctl) ->
    try tmux_control:stop(Ctl) catch exit:_ -> ok end.
fail(Reason) -> throw({tmux_py, Reason}).
guarded(Fun) ->
    try Fun() catch
        throw:{tmux_py, Reason} -> {error, Reason};
        Class:Reason -> {error, {Class, Reason}}
    end.
