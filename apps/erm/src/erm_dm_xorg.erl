%%% Xorg lifecycle without startx/xinit shell wrappers.
-module(erm_dm_xorg).

-include_lib("kernel/include/file.hrl").
-export([start_user_display/0, start_greeter_display/0, cleanup/1]).
-ifdef(ERM_DM_TEST).
-export([display_available/1]).
-endif.

start_user_display() -> start_display(desktop).
start_greeter_display() -> start_display(greeter).

start_display(Role) ->
    case erm_dm_config:get(display_source, owned) of
        {phone_lease, Authority} -> phone_display(Authority);
        _ -> start(display_number(), Role)
    end.

phone_display(Authority) ->
    %% Managed detection validates private ownership, rejects symlinks and
    %% probes only the inherited pair. Never search for a different login or
    %% launch a replacement Xorg if the seat or its cookie is unavailable.
    case {erm_dm_config:pinephone(), erm_dm_config:get(mode, disabled),
          os:getenv("DISPLAY"), os:getenv("XAUTHORITY")} of
        {true, Mode, ":0", Authority} when Mode =:= greeter; Mode =:= session_host ->
            %% The greeter also needs the validated pair in the GTK cache.
            Result = case Mode of
                greeter -> erm_display:refresh();
                session_host -> erm_display:detect()
            end,
            checked_lease(Result, Authority);
        _ -> {error, invalid_phone_display}
    end.

checked_lease({ok, Env}, Authority) ->
    case {proplists:get_value(display, Env), proplists:get_value(xauthority, Env)} of
        {":0", Authority} ->
            {ok, #{port => undefined, owned => false, display => <<":0">>,
                   xauthority => list_to_binary(Authority)}};
        _ -> {error, invalid_phone_display}
    end;
checked_lease({error, _}, _) -> {error, phone_display_unavailable}.

start(N, Role) when is_integer(N), N >= 0, N =< 65535 ->
    case {launcher(), os:find_executable("xauth"),
          os:find_executable("xdpyinfo")} of
        {{error, _} = Error, _, _} -> Error;
        {_, false, _} -> {error, xauth_not_found};
        {_, _, false} -> {error, xdpyinfo_not_found};
        {{ok, Launcher}, Xauth, Probe} ->
            case display_available(socket_path(N)) of
                true -> prepare(N, Role, Launcher, Xauth, Probe);
                false -> {error, {display_in_use, N}};
                {error, Reason} -> {error, {display_socket, Reason}}
            end
    end;
start(_, _) -> {error, invalid_display_number}.

%% A killed Xorg can leave both its socket inode and .X<N>-lock behind.
%% Let Xorg check the PID lock and reclaim the socket under its own lock.
%% Unlinking here could remove a replacement server's files.
display_available(Path) ->
    case file:read_link_info(Path) of
        {error, enoent} -> true;
        {ok, #file_info{mode = Mode}} when Mode band 8#170000 =:= 8#140000 ->
            unused_socket(Path) andalso unused_socket([0 | Path]);
        {ok, _} -> false;
        Error -> Error
    end.

%% Check both the filesystem and Linux abstract X11 listeners. A timeout
%% or a permission failure cannot establish that the display is unused.
unused_socket(Path) ->
    case socket:open(local, stream, default) of
        {ok, Socket} ->
            try socket:connect(Socket, #{family => local, path => list_to_binary(Path)}, 250) of
                {error, econnrefused} -> true;
                {error, enoent} -> true;
                _ -> false
            after socket:close(Socket)
            end;
        _ -> false
    end.

launcher() ->
    case erm_dm_config:get(xorg_launcher, broker) of
        broker ->
            Helper = erm_dm_config:get(tty_helper, default_tty_helper()),
            case {os:getenv("ERM_DM_TTY_SOCKET"), filelib:is_regular(Helper)} of
                {false, _} -> {error, tty_owner_required};
                {"", _} -> {error, tty_owner_required};
                {_, false} -> {error, tty_helper_missing};
                {_, true} -> {ok, {broker, Helper}}
            end;
        direct ->
            %% Isolated command-process tests only. Ordinary Erlang ports may
            %% call setsid(), losing the controlling VT needed by rootless Xorg.
            case os:find_executable("Xorg") of
                false -> {error, xorg_not_found};
                Path -> {ok, {direct, Path}}
            end;
        _ -> {error, invalid_xorg_launcher}
    end.

default_tty_helper() ->
    case code:priv_dir(erm) of
        {error, _} -> "apps/erm/priv/erm_tty_owner";
        Dir -> filename:join(Dir, "erm_tty_owner")
    end.

prepare(N, Role, Xorg, Xauth, Probe) ->
    Prefix = case Role of greeter -> "erm-greeter-x11-"; desktop -> "erm-x11-" end,
    case private_authority(Prefix) of
        {ok, XA} ->
            Display = ":" ++ integer_to_list(N),
            Cookie = hex(crypto:strong_rand_bytes(16)),
            %% Keep the cookie out of process listings and diagnostic argv.
            Input = iolist_to_binary(["add ", Display, " . ", Cookie, "\nexit\n"]),
            case erm_dm_ops:run(Xauth, ["-q", "-f", XA], 3000, #{input => Input}) of
                {ok, _} -> launch(N, Display, XA, Xorg, Probe, Role);
                _ -> cleanup(XA), {error, xauthority_setup_failed}
            end;
        Error -> Error
    end.

launch(N, Display, XA, {Mode, Executable}, Probe, Role) ->
    try
        Args = launcher_args(Mode, Display, XA),
        Port = open_port({spawn_executable, Executable},
                        [binary, exit_status, stderr_to_stdout, {args, Args}]),
        %% Connect alongside the display probe, before WM or GTK startup.
        %% Each cover knows only this X server's newly generated authority.
        Cover = start_cover(Mode, Role, Display, XA),
        Deadline = erlang:monotonic_time(millisecond) +
                   erm_dm_config:get(xorg_timeout_ms, 15000),
        case wait_display(N, Port, Display, XA, Probe, Deadline) of
            ok ->
                {ok, #{port => Port, display => list_to_binary(Display),
                       xauthority => list_to_binary(XA)}};
            Error ->
                close_cover(Cover),
                erm_dm_ops:stop_port(Port), cleanup(XA), Error
        end
    catch
        error:Reason -> cleanup(XA), {error, {xorg_launch_failed, Reason}}
    end.

start_cover(broker, Role, Display, XA) ->
    case {erm_dm_config:pinephone(), os:getenv("XDG_VTNR")} of
        {true, "1"} ->
            %% The helper watches stdin for owner exit and has its own
            %% deadline. An optional visual effect must never block login.
            try open_port({spawn_executable, "/opt/erm-user/bin/erm-phone-cover"},
                          [binary, exit_status, {args, [atom_to_list(Role)]},
                           {env, [{"DISPLAY", Display}, {"XAUTHORITY", XA}]}])
            catch error:_ -> undefined end;
        _ -> undefined
    end;
start_cover(_, _, _, _) -> undefined.

close_cover(undefined) -> ok;
close_cover(Port) ->
    try port_close(Port) catch error:badarg -> ok end.

launcher_args(broker, Display, XA) ->
    %% The pre-BEAM tty owner forks Xorg inside the original greetd terminal
    %% session. This client is only its control/log channel; closing it reaps X.
    ["--xorg", Display, XA, vt_number()];
launcher_args(direct, Display, XA) ->
    [Display, "-auth", XA, "-nolisten", "tcp", "-keeptty", "-novtswitch", "vt" ++ vt_number()].

authority_suffix("erm-greeter-x11-") ->
    case {erm_dm_config:pinephone(), os:getenv("ERM_PHONE_X11_ID")} of
        {true, Id} when length(Id) =:= 8 ->
            case re:run(Id, "^[a-zA-Z0-9]{8}$", [{capture, none}]) of
                match -> Id;
                nomatch -> hex(crypto:strong_rand_bytes(12))
            end;
        _ -> hex(crypto:strong_rand_bytes(12))
    end;
authority_suffix(_) -> hex(crypto:strong_rand_bytes(12)).

private_authority(Prefix) ->
    case runtime_dir() of
        {ok, Runtime} ->
            Dir = filename:join(Runtime, Prefix ++ authority_suffix(Prefix)),
            case file:make_dir(Dir) of
                ok ->
                    case file:change_mode(Dir, 8#700) of
                        ok -> create_file(filename:join(Dir, "Xauthority"));
                        Error -> file:del_dir(Dir), Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

create_file(Path) ->
    case file:open(Path, [write, binary, raw, exclusive]) of
        {ok, File} ->
            ok = file:close(File),
            case file:change_mode(Path, 8#600) of
                ok -> {ok, Path};
                Error -> cleanup(Path), Error
            end;
        Error -> file:del_dir(filename:dirname(Path)), Error
    end.

runtime_dir() ->
    case os:getenv("XDG_RUNTIME_DIR") of
        false -> {error, xdg_runtime_dir_missing};
        Dir ->
            %% Refuse shared, symlinked, or foreign runtime directories.
            case {filename:pathtype(Dir), file:read_link_info(Dir),
                  file:read_file_info("/proc/self")} of
                {absolute, {ok, #file_info{type = directory, uid = Uid, mode = Mode}},
                 {ok, #file_info{uid = Uid}}} when Mode band 8#077 =:= 0 ->
                    {ok, Dir};
                _ -> {error, invalid_xdg_runtime_dir}
            end
    end.

vt_number() ->
    case os:getenv("XDG_VTNR") of
        false -> error(missing_vt);
        Value ->
            try list_to_integer(Value) of
                N when N > 0, N =< 63 -> integer_to_list(N);
                _ -> error(invalid_vt)
            catch error:badarg -> error(invalid_vt) end
    end.

display_number() ->
    %% The tty broker derives XDG_VTNR from the controlling terminal. Keep the
    %% administrator's primary display for both roles, and reserve a different
    %% display for the companion even on upgrades with the old role configs.
    Primary = erm_dm_config:get(display_number, 0),
    case {os:getenv("XDG_VTNR"), Primary} of
        {"8", N} when is_integer(N), N >= 0, N =< 65535 -> (N + 8) rem 65536;
        _ -> Primary
    end.
socket_path(N) -> filename:join("/tmp/.X11-unix", "X" ++ integer_to_list(N)).

wait_display(N, Port, Display, XA, Probe, Deadline) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    case Remaining =< 0 of
        true -> {error, xorg_start_timeout};
        false ->
            receive
                {Port, {exit_status, Status}} -> {error, {xorg_exit, Status}};
                {'EXIT', Port, Reason} -> {error, {xorg_exit, Reason}};
                {Port, {data, _}} -> wait_display(N, Port, Display, XA, Probe, Deadline)
            after 50 ->
                case file:read_link_info(socket_path(N)) of
                    {ok, #file_info{type = other}} ->
                        case erm_dm_ops:run(Probe, ["-display", Display], min(1000, Remaining),
                                           #{env => [{"DISPLAY", Display}, {"XAUTHORITY", XA}]}) of
                            {ok, _} -> ok;
                            _ -> wait_display(N, Port, Display, XA, Probe, Deadline)
                        end;
                    _ -> wait_display(N, Port, Display, XA, Probe, Deadline)
                end
            end
    end.

cleanup(undefined) -> ok;
cleanup(XA) when is_binary(XA) -> cleanup(binary_to_list(XA));
cleanup(XA) ->
    _ = file:delete(XA),
    _ = file:del_dir(filename:dirname(XA)),
    ok.
hex(Bin) -> lists:flatten([io_lib:format("~2.16.0b", [B]) || <<B>> <= Bin]).
