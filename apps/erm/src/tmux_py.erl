%%% Erlang workspace facade. Native tmux owns terminals; ERM only reconciles
%%% missing sessions/windows and uses short-lived control clients for queries.
-module(tmux_py).
-export([start/2, start/3, initialize/1, connection_opts/2, attach_args/3,
         kill/2, kill/3, list/1, list/2, attach/2, attach/3, default_opts/0]).
-include_lib("kernel/include/file.hrl").
-ifdef(TEST).
-export([yaml_value/1, workspace_plan/2, select_socket/3]).
-endif.
-define(DEFAULT_YAML, "~/.tmux/configs/default.yml").
-define(TIMEOUT, 5000).

default_opts() ->
    #{detached => false, remote => false, windows_config => ?DEFAULT_YAML,
      tmux_path => "/usr/bin/tmux", tmpdir => "/tmp", min_windows => 10,
      outer_server => "outer", inner_server => "inner",
      terminal_path => "st", terminal_args => []}.

start(Server, Session) -> start(Server, Session, #{}).
start(Server0, Session0, Opts0) ->
    guarded(fun() ->
        Opts = options(Opts0), Server = server_name(Server0), Session = session_name(Session0),
        Host = host_config(Opts),
        Ctl = case Server =:= server_name(maps:get(outer_server, Opts)) of
            true ->
                Outer = outer_plan(Session, maps:get(Session, Host, #{}), Opts),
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

%% One resolver serves startup, queries, native nested commands and terminals.
%% Explicit socket_path always wins. A custom tmpdir never falls back into a
%% standard named server. The default resolver can adopt an existing -L server.
connection_opts(Server0, Opts0) ->
    guarded(fun() -> {ok, connection(server_name(Server0), options(Opts0))} end).
connection(Server, Opts) ->
    Tmux = executable(maps:get(tmux_path, Opts)),
    Socket = socket_path(Server, Opts),
    Conf = case maps:find(config_file, Opts) of
        {ok, undefined} -> undefined;
        {ok, false} -> undefined;
        {ok, F} -> find_config(F, true);
        error -> find_config(Server ++ ".conf", false)
    end,
    #{tmux_path => Tmux, socket_path => Socket, config_file => Conf,
      windows_config => windows_config(Opts)}.

attach_args(Server0, Session0, Opts0) ->
    guarded(fun() ->
        C = connection(server_name(Server0), options(Opts0)),
        Session = session_name(Session0),
        {ok, #{executable => maps:get(tmux_path, C),
               args => connection_args(C) ++ ["attach-session", "-E", "-t", "=" ++ Session]}}
    end).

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
        fun() -> ensure_locked(C, Plan, Opts) end, [node()]),
    case Result of aborted -> fail(workspace_lock_failed); Other -> Other end.

ensure_locked(C, Plan, Opts) ->
    Session = maps:get(name, Plan), [First | _] = maps:get(windows, Plan),
    Env = environment(Opts),
    Boot = C#{bootstrap_session => Session,
              bootstrap_window => maps:get(name, First),
              bootstrap_directory => maps:get(directory, First),
              environment => Env},
    Boot1 = case maps:get(command, First, undefined) of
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
            Args1 = append_command(Args, maps:get(command, W, undefined)),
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
    _ = checked(Ctl, ["set-option", "-t", "=" ++ Session, "status-right", Right]),
    _ = checked(Ctl, ["set-option", "-t", "=" ++ Session, "status-left", Left]),
    _ = checked(Ctl, ["set-option", "-g", "automatic-rename", "on"]),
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
        error -> case maps:keys(Host) of [] -> ["main"]; Ns -> lists:sort(Ns) end
    end,
    Outers = [outer_plan(N, maps:get(N, Host, #{}), Opts) || N <- lists:usort(Names)],
    #{outer => Outers, inner => collect_inners(Outers)}.

outer_plan(Name, Config0, Opts) ->
    Config = as_map(Config0), Dir = directory(maps:get("start_directory", Config, "~/")),
    Windows0 = as_map(maps:get("windows", Config, #{})),
    Windows = case maps:to_list(Windows0) of
        [] -> [{Name, maps:with(["shell_command"], Config)}];
        Ws -> lists:sort(Ws)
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
                Leaf = leaf_plan(InnerName, IC, Opts),
                Command = nested_command(InnerName, Opts),
                {#{name => WName, directory => maps:get(directory, Leaf), command => Command}, [Leaf]}
        end
    end || {W0, WC0} <- Windows]),
    pad_plan(#{name => Name, directory => Dir, windows => Out,
               inner => lists:append(Inner)}, Opts).

leaf_plan(Name, Config0, Opts) ->
    Config = as_map(Config0), Dir = directory(maps:get("start_directory", Config, "~/")),
    Raw = as_map(maps:get("windows", Config, #{})),
    Ws = case maps:to_list(Raw) of
        [] -> [#{name => window_name(Name), directory => Dir,
                 command => configured_command(maps:get("shell_command", Config, undefined))}];
        Entries -> [begin
            WC = as_map(V),
            #{name => window_name(K),
              directory => directory(maps:get("start_directory", WC, Dir)),
              command => configured_command(maps:get("shell_command", WC, undefined))}
        end || {K, V} <- lists:sort(Entries)]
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
connection_args(#{config_file := undefined, socket_path := S}) -> ["-S", S];
connection_args(#{config_file := C, socket_path := S}) -> ["-f", C, "-S", S].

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
            M = as_map(yaml_value(Document)),
            Host = as_map(maps:get("windows", M, #{})),
            maps:from_list([{session_name(K), as_map(V)} || {K, V} <- maps:to_list(Host)])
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
        F -> find_config(F, text(F) =/= ?DEFAULT_YAML)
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
                    Named = filename:join([Base, "tmux-" ++ integer_to_list(uid()), Server]),
                    select_socket(Custom, socket_state(Custom), {Named, socket_state(Named)})
            end
    end.
select_socket(Custom, present, {_Named, absent}) -> Custom;
select_socket(_Custom, absent, {Named, present}) -> Named;
select_socket(Custom, absent, {_Named, absent}) -> Custom;
select_socket(Custom, present, {Named, present}) ->
    case same_file(Custom, Named) of
        true -> Custom;
        false -> fail({ambiguous_tmux_servers, Custom, Named})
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
