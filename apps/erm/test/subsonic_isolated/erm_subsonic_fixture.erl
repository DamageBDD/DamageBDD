%% Only the catalog and media source are substituted. The service, protocol,
%% authentication, persistence and Cowboy network stack are production modules.
-module(erm_subsonic_fixture).
-export([serve/0, probe_configuration/0, load/0, resolve/1, cover/1]).

serve() ->
    Dir = os:getenv("ERM_SUBSONIC_TEST_DIR"),
    application:set_env(erm, subsonic_test_tracks, tracks(Dir)),
    application:set_env(erm, subsonic_test_controller, self()),
    case erm_subsonic:start_link(options(Dir)) of
        {ok, _Pid} ->
            Status = erm_subsonic:status(),
            Port = maps:get(port, Status),
            ok = file:write_file(filename:join(Dir, "ready.json"),
                jsx:encode(#{port => Port})),
            control_loop(Dir, undefined);
        Other ->
            io:format("Subsonic fixture startup failed: ~p~n", [Other]),
            halt(1)
    end.

probe_configuration() ->
    process_flag(trap_exit, true),
    Dir = os:getenv("ERM_SUBSONIC_TEST_DIR"),
    Result = erm_subsonic:start_link(options(Dir)),
    Accepted = case Result of {ok, Pid} when is_pid(Pid) -> true; _ -> false end,
    Listening = try ranch:get_port(erm_subsonic_listener) of
        Port when is_integer(Port) -> true;
        _ -> false
    catch _:_ -> false end,
    Report = #{accepted => Accepted, listener => Listening,
        service => is_pid(whereis(erm_subsonic))},
    ok = file:write_file(filename:join(Dir, "probe.json"), jsx:encode(Report)),
    halt().

options(Dir) ->
    Base = #{enabled => true, bind => {127, 0, 0, 1}, port => 0,
      username => <<"mobile">>,
      password_file => filename:join(Dir, "password"),
      state_file => filename:join(Dir, "user-state.term"),
      library_module => ?MODULE, media_module => ?MODULE,
      refresh_ms => 3600000},
    case os:getenv("ERM_SUBSONIC_TEST_TLS") of
        "1" -> Base#{tls => #{certfile => filename:join(Dir, "cert.pem"),
                              keyfile => filename:join(Dir, "key.pem")}};
        _ -> Base
    end.

load() ->
    case application:get_env(erm, subsonic_test_hold_refresh, false) of
        true ->
            Controller = application:get_env(erm, subsonic_test_controller, undefined),
            Controller ! {held_refresh, self()},
            receive release -> ok end;
        false -> ok
    end,
    {ok, erm_subsonic_library:build(
        application:get_env(erm, subsonic_test_tracks, []))}.

%% This local test-only control channel never enters the production listener.
control_loop(Dir, Worker) ->
    receive
        stop -> ok;
        {held_refresh, Pid} ->
            ok = file:write_file(filename:join(Dir, "refresh-held.json"),
                jsx:encode(#{held => true})),
            control_loop(Dir, Pid)
    after 20 ->
        CommandPath = filename:join(Dir, "control"),
        case file:read_file(CommandPath) of
            {ok, Command} ->
                ok = file:delete(CommandPath),
                handle_control(Command, Dir, Worker),
                control_loop(Dir, Worker);
            _ -> control_loop(Dir, Worker)
        end
    end.

handle_control(<<"block_refresh">>, _Dir, _Worker) ->
    application:set_env(erm, subsonic_test_hold_refresh, true),
    ok = erm_subsonic:refresh();
handle_control(<<"kill_refresh">>, Dir, Worker) when is_pid(Worker) ->
    Service = whereis(erm_subsonic),
    Mon = monitor(process, Worker),
    exit(Worker, kill),
    receive {'DOWN', Mon, process, Worker, killed} -> ok after 1000 -> error(worker_did_not_exit) end,
    application:set_env(erm, subsonic_test_hold_refresh, false),
    Status = await_refresh_failure(100),
    Report = #{same_service => is_pid(Service) andalso Service =:= whereis(erm_subsonic),
        loading => maps:get(loading, Status, true), tracks => maps:get(tracks, Status, 0),
        failure_recorded => maps:get(last_error, Status, undefined) =:= library_refresh_failed},
    ok = file:write_file(filename:join(Dir, "refresh-killed.json"), jsx:encode(Report));
handle_control(_, _, _) -> error(invalid_test_command).

await_refresh_failure(0) -> erm_subsonic:status();
await_refresh_failure(N) ->
    case erm_subsonic:status() of
        #{last_error := library_refresh_failed, loading := false} = Status -> Status;
        _ -> timer:sleep(10), await_refresh_failure(N - 1)
    end.

resolve(Track) ->
    %% The only valid media paths are those attached to the fixture's catalog.
    Tracks = application:get_env(erm, subsonic_test_tracks, []),
    Id = maps:get(id, Track, undefined),
    case [T || T <- Tracks, maps:get(id, T) =:= Id] of
        [T] -> {ok, maps:get(path, T), <<"audio/wav">>};
        _ -> {error, not_found}
    end.

cover(_Track) ->
    file:read_file(filename:join(os:getenv("ERM_SUBSONIC_TEST_DIR"), "cover.jpg")).

tracks(Dir) ->
    [track(Dir, 1, <<"Drift & <Glow>">>, <<"Aether & Co">>, <<"Glass <City>">>,
        <<"Ambient">>, 1, 2024),
     track(Dir, 2, <<"Night 'Path'">>, <<"Aether & Co">>, <<"Glass <City>">>,
        <<"Ambient">>, 2, 2024),
     track(Dir, 3, <<"Drift & <Glow>">>, <<"Björk Demo"/utf8>>, <<"Víðá"/utf8>>,
        <<"Electronic">>, 1, 2025)].

track(Dir, N, Title, Artist, Album, Genre, Number, Year) ->
    Path = filename:join(Dir, "tone-" ++ integer_to_list(N) ++ ".wav"),
    #{id => list_to_binary("local:" ++ integer_to_list(N)),
      source => playlist, playlist_id => N,
      path => unicode:characters_to_binary(Path),
      title => Title, artist => Artist, album => Album,
      tags => [Genre], genre => Genre, duration => 1,
      track_number => Number, year => Year,
      bytes => filelib:file_size(Path), media_format => <<"wav">>,
      mtime => 1700000000 + N}.
