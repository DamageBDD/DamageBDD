%% Transport tests use the same framed client/server on loopback when the
%% execution sandbox denies AF_UNIX. The real local-socket cases remain here
%% and run automatically on ordinary Linux hosts.
-module(erm_cli_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

catalog_works_without_desktop_test() ->
    with_env([{"ERM_USER_RUNTIME_DIR", false}, {"XDG_RUNTIME_DIR", false}], fun() ->
        {0, Output} = erm_cli:run(["apps"]),
        Text = iolist_to_binary(Output),
        ?assertNotEqual(nomatch, binary:match(Text, <<"erm NAME">>)),
        ?assertNotEqual([], erm_cli_apps:list()),
        ?assertNotEqual(nomatch, binary:match(Text, <<"games-ecai">>)),
        ?assertMatch({73, _}, erm_cli:run(["open", "games-ecai"])),
        lists:foreach(fun({Name, Description}) ->
            ?assert(is_list(Name)),
            ?assertNotEqual([], Description),
            ?assertNotEqual(nomatch, binary:match(Text, list_to_binary(Name)))
        end, erm_cli_apps:list())
    end).

unknown_app_is_rejected_before_connect_test() ->
    with_env([{"ERM_USER_RUNTIME_DIR", false}, {"XDG_RUNTIME_DIR", false}], fun() ->
        ?assertMatch({64, _}, erm_cli:run(["open", "not-an-erm-app"])),
        ?assertMatch({64, _}, erm_cli:run(["open", "lens", "extra"])),
        ?assertMatch({64, _}, erm_cli:run(["open", "games-ecai", "/tmp/game"])),
        ?assertMatch({64, _}, erm_cli:run(["locate", "reload", "extra"])),
        ?assertMatch({64, _}, erm_cli:run(["locate", "status\nreload"])),
        ?assertMatch({64, _}, erm_cli:run(["eval", "erlang:halt()."]))
    end).

actual_vm_entrypoint_test_() ->
    {timeout, 20, fun() ->
        %% OTP -run with no arguments calls main/0. Calling run/1 directly
        %% would miss a broken packaged entrypoint even if all wire tests pass.
        {0, Catalog} = cli_vm(["apps"]),
        ?assertNotEqual(nomatch, binary:match(Catalog, <<"ERM apps">>)),
        ?assertNotEqual(nomatch, binary:match(Catalog, <<"lens">>)),
        {64, Unknown} = cli_vm(["open", "not-an-erm-app;erlang:halt()."]),
        ?assertNotEqual(nomatch, binary:match(Unknown, <<"Unknown ERM app">>))
    end}.

runtime_environment_validation_test() ->
    with_env([{"ERM_USER_RUNTIME_DIR", false}, {"XDG_RUNTIME_DIR", false}], fun() ->
        ?assertEqual({error, missing_runtime_directory}, erm_cli:socket_path()),
        os:putenv("ERM_USER_RUNTIME_DIR", "relative/runtime"),
        ?assertEqual({error, runtime_directory_must_be_absolute}, erm_cli:socket_path()),
        os:putenv("ERM_USER_RUNTIME_DIR", ""),
        ?assertEqual({error, runtime_directory_must_be_absolute}, erm_cli:socket_path())
    end).

runtime_override_and_xdg_fallback_test() ->
    with_directory(fun(Directory) ->
        Fallback = filename:join(Directory, "erm-user"),
        ok = file:make_dir(Fallback),
        ok = file:change_mode(Fallback, 8#700),
        with_env([{"ERM_USER_RUNTIME_DIR", false}, {"XDG_RUNTIME_DIR", Directory}], fun() ->
            ?assertEqual({ok, filename:join(Fallback, "cli.sock")}, erm_cli:socket_path()),
            os:putenv("ERM_USER_RUNTIME_DIR", Directory),
            ?assertEqual({ok, filename:join(Directory, "cli.sock")}, erm_cli:socket_path())
        end)
    end).

client_does_not_create_missing_runtime_test() ->
    with_directory(fun(Directory) ->
        Missing = filename:join(Directory, "absent"),
        with_env([{"ERM_USER_RUNTIME_DIR", Missing}], fun() ->
            ?assertEqual({error, unavailable}, erm_cli:request(<<"ping">>)),
            ?assertMatch({69, _}, erm_cli:run(["locate", "status"])),
            ?assertMatch({69, _}, erm_cli:run(["locate", "reload"])),
            ?assertEqual({error, enoent}, file:read_link_info(Missing))
        end)
    end).

public_runtime_directory_is_not_repaired_test() ->
    with_directory(fun(Directory) ->
        ok = file:change_mode(Directory, 8#755),
        with_env([{"ERM_USER_RUNTIME_DIR", Directory}], fun() ->
            ?assertEqual({error, unsafe_runtime_directory}, erm_cli:socket_path()),
            {ok, #file_info{mode = Mode}} = file:read_link_info(Directory),
            ?assertEqual(8#755, Mode band 8#777)
        end)
    end).

runtime_file_and_symlink_are_rejected_test() ->
    with_directory(fun(Directory) ->
        File = filename:join(Directory, "regular"),
        Link = filename:join(Directory, "link"),
        ok = file:write_file(File, <<"keep">>),
        ok = file:change_mode(File, 8#600),
        ok = file:make_symlink(Directory, Link),
        lists:foreach(fun(Path) ->
            with_env([{"ERM_USER_RUNTIME_DIR", Path}], fun() ->
                ?assertEqual({error, unsafe_runtime_directory}, erm_cli:socket_path())
            end)
        end, [File, Link]),
        ?assertEqual({ok, <<"keep">>}, file:read_file(File))
    end).

runtime_socket_length_is_checked_in_bytes_test() ->
    with_directory(fun(Directory) ->
        Long = filename:join(Directory, lists:duplicate(90, $x)),
        ok = file:make_dir(Long),
        ok = file:change_mode(Long, 8#700),
        with_env([{"ERM_USER_RUNTIME_DIR", Long}], fun() ->
            ?assertEqual({error, runtime_socket_path_too_long}, erm_cli:socket_path())
        end)
    end).

unsafe_socket_paths_are_rejected_without_modification_test() ->
    with_directory(fun(Directory) ->
        File = filename:join(Directory, "regular"),
        Link = filename:join(Directory, "link"),
        ok = file:write_file(File, <<"keep">>),
        ok = file:change_mode(File, 8#600),
        ok = file:make_symlink(File, Link),
        lists:foreach(fun(Path) ->
            ?assertEqual({error, unsafe_runtime_socket}, erm_cli:socket_info(Path))
        end, [Directory, File, Link]),
        ?assertEqual({ok, <<"keep">>}, file:read_file(File)),
        ?assertEqual({ok, File}, file:read_link(Link)),
        ?assertEqual({error, enoent}, erm_cli:socket_info(filename:join(Directory, "missing")))
    end).

server_rejects_regular_socket_path_before_listening_test() ->
    with_directory(fun(Directory) ->
        Path = filename:join(Directory, "cli.sock"),
        ok = file:write_file(Path, <<"do not unlink">>),
        ok = file:change_mode(Path, 8#600),
        with_env([{"ERM_USER_RUNTIME_DIR", Directory}], fun() ->
            ?assertEqual({error, unsafe_runtime_socket}, start_unlinked()),
            ?assertEqual({ok, <<"do not unlink">>}, file:read_file(Path))
        end)
    end).

framed_client_ping_and_unknown_commands_test() ->
    with_tcp_server(fun(_Server, Port) ->
        ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>)),
        lists:foreach(fun(Command) ->
            ?assertEqual({ok, <<"error invalid_command">>}, erm_cli:test_connect(Port, Command))
        end, [<<>>, <<"eval erlang:halt().">>, <<"ping\nopen lens">>, <<255, 0, 1>>,
              <<"locate">>, <<"locate stop">>, <<"locate status\n">>, <<"locate reload /tmp">>]),
        ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>))
    end).

framed_locate_reload_and_status_test() ->
    with_directory(fun(Directory) ->
        with_env([{"XDG_CONFIG_HOME", filename:absname(Directory)}], fun() ->
            %% Exercise the real worker without ever launching a scan.
            Config = #{enabled => false, interval => 300, rescan_at => <<>>},
            ok = erm_locate_schedule:save(Config),
            {ok, Watch} = erm_locate_watch:start_link(),
            unlink(Watch),
            try
                with_tcp_server(fun(_, Port) ->
                    Status = fun() -> erm_cli:test_connect(Port, <<"locate status">>) end,
                    Reload = fun() -> erm_cli:test_connect(Port, <<"locate reload">>) end,
                    ?assertEqual({ok, <<"ok state=disabled enabled=false interval=300 rescan_at=off last_scan=never">>},
                                 Status()),
                    %% A delayed watcher call should occupy only one reader.
                    with_raw_client(Port, fun(Socket) ->
                        ok = inet:setopts(Socket, [{packet, 4}]),
                        ok = sys:suspend(Watch),
                        try
                            ok = gen_tcp:send(Socket, <<"locate reload">>),
                            ?assertEqual({error, timeout}, gen_tcp:recv(Socket, 0, 100)),
                            Began = erlang:monotonic_time(millisecond),
                            ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>)),
                            ?assert(erlang:monotonic_time(millisecond) - Began < 1500)
                        after sys:resume(Watch) end,
                        ?assertEqual({ok, <<"ok">>}, gen_tcp:recv(Socket, 0, 1000))
                    end),
                    ok = erm_locate_schedule:save(Config#{interval := 600, rescan_at := <<"03:45">>}),
                    ?assertEqual({ok, <<"ok">>}, Reload()),
                    ?assertEqual({ok, <<"ok state=disabled enabled=false interval=600 rescan_at=03:45 last_scan=never">>},
                                 Status()),
                    ok = file:write_file(erm_locate_schedule:path(), <<"/private/invalid">>),
                    ?assertEqual({ok, <<"error invalid_schedule">>}, Reload()),
                    ?assertEqual({ok, <<"ok state=error enabled=false interval=600 rescan_at=03:45 last_scan=never">>},
                                 Status())
                end)
            after stop(Watch) end
        end)
    end).

unknown_remote_app_does_not_create_atoms_test() ->
    with_tcp_server(fun(_Server, Port) ->
        Unknown = list_to_binary("cli_unknown_" ++ integer_to_list(erlang:unique_integer([positive]))),
        ?assertError(badarg, binary_to_existing_atom(Unknown, utf8)),
        ?assertMatch({ok, <<"error ", _/binary>>},
            erm_cli:test_connect(Port, <<"open ", Unknown/binary>>)),
        ?assertError(badarg, binary_to_existing_atom(Unknown, utf8)),
        ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>))
    end).

oversized_frame_closes_only_the_client_test() ->
    with_tcp_server(fun(Server, Port) ->
        with_raw_client(Port, fun(Socket) ->
            ok = gen_tcp:send(Socket, <<257:32, 0:2056>>),
            assert_closed(gen_tcp:recv(Socket, 0, 3000))
        end),
        ?assert(is_process_alive(Server)),
        ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>))
    end).

idle_peer_does_not_block_another_request_test() ->
    with_tcp_server(fun(_Server, Port) ->
        with_raw_client(Port, fun(Socket) ->
            ok = gen_tcp:send(Socket, <<4:32, "p">>),
            Began = erlang:monotonic_time(millisecond),
            ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>)),
            ?assert(erlang:monotonic_time(millisecond) - Began < 1500)
        end)
    end).

pending_launch_replies_busy_without_blocking_ping_test() ->
    with_tcp_server(fun(Server, Port) ->
        Worker = spawn(fun() -> receive stop -> ok end end),
        Monitor = erlang:monitor(process, Worker),
        Token = make_ref(),
        Timer = erlang:send_after(25000, Server, {launch_timeout, Token}),
        Pending = {Token, Worker, Monitor, Timer, {self(), make_ref()}},
        _ = sys:replace_state(Server, fun(State) -> State#{pending := Pending} end),
        try
            Began = erlang:monotonic_time(millisecond),
            ?assertEqual({ok, <<"error busy">>}, erm_cli:test_connect(Port, <<"open lens">>)),
            ?assertMatch({ok, <<"ok state=", _/binary>>}, erm_cli:test_connect(Port, <<"locate status">>)),
            ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>)),
            ?assert(erlang:monotonic_time(millisecond) - Began < 1500),
            ?assert(is_process_alive(Worker))
        after
            _ = sys:replace_state(Server, fun(State) -> State#{pending := undefined} end),
            erlang:cancel_timer(Timer),
            exit(Worker, kill),
            erlang:demonitor(Monitor, [flush])
        end
    end).

reader_limit_recovers_after_clients_disconnect_test() ->
    with_tcp_server(fun(Server, Port) ->
        Sockets = [begin
            {ok, Socket} = raw_client(Port), Socket
        end || _ <- lists:seq(1, 16)],
        try
            wait_for_readers(Server, 16, 1000),
            case erm_cli:test_connect(Port, <<"ping">>) of
                {ok, <<"error busy">>} -> ok;
                %% Closing with an unread request may reset a TCP peer
                %% after the server has sent its framed overload reply.
                {error, econnreset} -> ok;
                Other -> ?assertEqual({ok, <<"error busy">>}, Other)
            end,
            ?assert(is_process_alive(Server)),
            #{readers := Readers} = sys:get_state(Server),
            ?assertEqual(16, map_size(Readers))
        after lists:foreach(fun gen_tcp:close/1, Sockets) end,
        wait_for_readers(Server, 0, 1000),
        ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>))
    end).

partial_and_idle_client_deadlines_test_() ->
    {timeout, 15, fun() ->
        with_tcp_server(fun(Server, Port) ->
            lists:foreach(fun(Bytes) ->
                with_raw_client(Port, fun(Socket) ->
                    Began = erlang:monotonic_time(millisecond),
                    ok = gen_tcp:send(Socket, Bytes),
                    assert_closed(gen_tcp:recv(Socket, 0, 4000)),
                    Elapsed = erlang:monotonic_time(millisecond) - Began,
                    ?assert(Elapsed >= 1500),
                    ?assert(Elapsed < 4000)
                end),
                ?assert(is_process_alive(Server)),
                ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>))
            end, [<<>>, <<0, 0>>, <<4:32, "pi">>])
        end)
    end}.

shutdown_stops_acceptor_and_closes_peer_test() ->
    with_tcp_server(fun(Server, Port) ->
        #{acceptor := Acceptor} = sys:get_state(Server),
        Monitor = erlang:monitor(process, Acceptor),
        ?assertEqual({ok, <<"ok">>}, erm_cli:test_connect(Port, <<"ping">>)),
        with_raw_client(Port, fun(Socket) ->
            %% Leave a partial request open while the service shuts down.
            ok = gen_tcp:send(Socket, <<4:32, "p">>),
            wait_for_readers(Server, 1, 1000),
            #{readers := Readers} = sys:get_state(Server),
            ReaderMonitors = [{Pid, erlang:monitor(process, Pid)} || Pid <- maps:values(Readers)],
            ok = gen_server:stop(Server, normal, 3000),
            receive
                {'DOWN', Monitor, process, Acceptor, _} -> ok
            after 1000 -> error(acceptor_survived_shutdown)
            end,
            lists:foreach(fun({Pid, ReaderMonitor}) ->
                receive
                    {'DOWN', ReaderMonitor, process, Pid, _} -> ok
                after 1000 -> error(reader_survived_shutdown)
                end
            end, ReaderMonitors),
            assert_closed(gen_tcp:recv(Socket, 0, 1000))
        end),
        ?assertNot(is_process_alive(Acceptor))
    end).

%% This suite is not silently reported as passing when the host forbids local
%% sockets. Loopback tests above still exercise the exact production framing.
unix_transport_test_() ->
    case unix_available() of
        ok -> [{timeout, 10, fun unix_roundtrip_and_cleanup/0},
               {timeout, 10, fun unix_refuses_live_socket/0},
               {timeout, 10, fun unix_recovers_stale_socket/0},
               {timeout, 10, fun unix_preserves_replaced_path/0}];
        {error, Reason} when Reason =:= eperm; Reason =:= eacces ->
            io:format(standard_error,
                "SKIP: ERM CLI AF_UNIX integration is denied by this host (~p); loopback framing tests remain enabled.~n",
                [Reason]),
            [];
        Other -> [{"AF_UNIX probe must succeed or be explicitly denied", fun() -> ?assertEqual(ok, Other) end}]
    end.

unix_roundtrip_and_cleanup() ->
    with_directory(fun(Directory) ->
        with_env([{"ERM_USER_RUNTIME_DIR", Directory}], fun() ->
            {ok, Server} = erm_cli_server:start_link(),
            unlink(Server),
            Path = filename:join(Directory, "cli.sock"),
            try
                ?assertMatch({ok, _}, erm_cli:socket_info(Path)),
                ?assertMatch({0, [<<"state=", _/binary>>, "\n"]}, erm_cli:run(["locate", "status"])),
                ?assertEqual({ok, <<"ok">>}, erm_cli:request(<<"ping">>))
            after stop(Server) end,
            ?assertEqual({error, enoent}, file:read_link_info(Path)),
            ?assertEqual({error, unavailable}, erm_cli:request(<<"ping">>))
        end)
    end).

unix_refuses_live_socket() ->
    with_directory(fun(Directory) ->
        Path = filename:join(Directory, "cli.sock"),
        {ok, Listener} = local_listener(Path),
        ok = file:change_mode(Path, 8#600),
        {ok, Before} = file:read_link_info(Path),
        try
            with_env([{"ERM_USER_RUNTIME_DIR", Directory}], fun() ->
                ?assertEqual({error, already_listening}, start_unlinked()),
                {ok, After} = file:read_link_info(Path),
                ?assertEqual(Before#file_info.inode, After#file_info.inode)
            end)
        after gen_tcp:close(Listener) end
    end).

unix_recovers_stale_socket() ->
    with_directory(fun(Directory) ->
        Path = filename:join(Directory, "cli.sock"),
        {ok, Listener} = local_listener(Path),
        ok = file:change_mode(Path, 8#600),
        ok = gen_tcp:close(Listener),
        ?assertMatch({ok, _}, erm_cli:socket_info(Path)),
        with_env([{"ERM_USER_RUNTIME_DIR", Directory}], fun() ->
            {ok, Server} = erm_cli_server:start_link(), unlink(Server),
            try ?assertEqual({ok, <<"ok">>}, erm_cli:request(<<"ping">>))
            after stop(Server) end
        end)
    end).

unix_preserves_replaced_path() ->
    with_directory(fun(Directory) ->
        with_env([{"ERM_USER_RUNTIME_DIR", Directory}], fun() ->
            {ok, Server} = erm_cli_server:start_link(), unlink(Server),
            Path = filename:join(Directory, "cli.sock"),
            try
                ok = file:delete(Path),
                ok = file:write_file(Path, <<"replacement must survive">>),
                ok = file:change_mode(Path, 8#600)
            after stop(Server) end,
            ?assertEqual({ok, <<"replacement must survive">>}, file:read_file(Path))
        end)
    end).

unix_available() ->
    with_directory(fun(Directory) ->
        case local_listener(filename:join(Directory, "probe.sock")) of
            {ok, Listener} -> gen_tcp:close(Listener), ok;
            Error -> Error
        end
    end).

local_listener(Path) ->
    gen_tcp:listen(0, [{inet_backend, inet}, {ifaddr, {local, Path}}, binary,
                       {active, false}, {packet, 4}, {packet_size, 256}]).

with_tcp_server(Fun) ->
    {ok, Listener} = gen_tcp:listen(0, [{inet_backend, inet}, {ip, {127, 0, 0, 1}},
        binary, {active, false}, {packet, 4}, {packet_size, 256}, {send_timeout, 2000}]),
    {ok, Port} = inet:port(Listener),
    {ok, Server} = erm_cli_server:test_start_link(Listener),
    unlink(Server),
    try Fun(Server, Port)
    after stop(Server), gen_tcp:close(Listener) end.

with_raw_client(Port, Fun) ->
    {ok, Socket} = raw_client(Port),
    try Fun(Socket) after gen_tcp:close(Socket) end.

raw_client(Port) ->
    gen_tcp:connect({127, 0, 0, 1}, Port,
        [{inet_backend, inet}, binary, {active, false}, {packet, raw}], 2000).

wait_for_readers(Server, Count, Timeout) ->
    wait_for_readers_until(Server, Count, erlang:monotonic_time(millisecond) + Timeout).
wait_for_readers_until(Server, Count, Deadline) ->
    #{readers := Readers} = sys:get_state(Server),
    case map_size(Readers) of
        Count -> ok;
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> timer:sleep(5), wait_for_readers_until(Server, Count, Deadline);
                false -> error({reader_count_timeout, Count, map_size(Readers)})
            end
    end.

assert_closed({error, Reason}) when Reason =:= closed; Reason =:= econnreset -> ok;
assert_closed(Other) -> ?assertEqual({error, closed}, Other).

%% Failed start_link signals must not kill the EUnit test process.
start_unlinked() ->
    Parent = self(),
    Ref = make_ref(),
    {Worker, Monitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        Result = erm_cli_server:start_link(),
        case Result of {ok, Server} -> unlink(Server); _ -> ok end,
        Parent ! {Ref, Result}
    end),
    receive
        {Ref, Result} -> erlang:demonitor(Monitor, [flush]), Result;
        {'DOWN', Monitor, process, Worker, Reason} -> error({start_worker_failed, Reason})
    after 3000 -> exit(Worker, kill), error(start_worker_timeout)
    end.

stop(Server) ->
    case is_process_alive(Server) of
        true -> gen_server:stop(Server, normal, 3000);
        false -> ok
    end.

with_directory(Fun) ->
    Directory = filename:join(os:getenv("TMPDIR", "/tmp"),
        "erm-cli-test-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Directory),
    ok = file:change_mode(Directory, 8#700),
    try Fun(Directory)
    after file:del_dir_r(Directory) end.

with_env(Values, Fun) ->
    Saved = [{Key, os:getenv(Key)} || {Key, _} <- Values],
    lists:foreach(fun({Key, Value}) -> set_env(Key, Value) end, Values),
    try Fun()
    after lists:foreach(fun({Key, Value}) -> set_env(Key, Value) end, Saved) end.

set_env(Key, false) -> os:unsetenv(Key);
set_env(Key, Value) -> os:putenv(Key, Value).

cli_vm(Arguments) ->
    Erl = case os:find_executable("erl") of
        false -> error(erl_executable_not_found);
        Executable -> Executable
    end,
    Ebin = filename:dirname(code:which(erm_cli)),
    Port = open_port({spawn_executable, Erl}, [binary, exit_status, use_stdio,
        stderr_to_stdout,
        {env, [{"ERL_FLAGS", false}, {"ERL_AFLAGS", false}, {"ERL_ZFLAGS", false}, {"ERL_LIBS", false}]},
        {args, ["+S", "2:2", "-noshell", "-noinput", "-pa", Ebin,
            "-start_epmd", "false", "-run", "erm_cli", "main", "-extra" | Arguments]}]),
    try cli_vm_output(Port, <<>>, erlang:monotonic_time(millisecond) + 8000)
    after try port_close(Port) catch error:badarg -> ok end end.

cli_vm_output(Port, Output, Deadline) ->
    receive
        {Port, {data, Bytes}} when byte_size(Output) + byte_size(Bytes) =< 32768 ->
            cli_vm_output(Port, <<Output/binary, Bytes/binary>>, Deadline);
        {Port, {data, _}} -> error(cli_output_exceeded_limit);
        {Port, {exit_status, Status}} -> {Status, Output}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        error(cli_vm_timeout)
    end.
