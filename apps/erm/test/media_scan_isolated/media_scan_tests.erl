-module(media_scan_tests).
-include_lib("eunit/include/eunit.hrl").

directory_cycles_stop_and_file_aliases_remain_test() -> with_root(fun(D) ->
    Song = write_file(D, "song.flac"),
    Sub = filename:join(D, "sub"), ok = file:make_dir(Sub),
    Child = write_file(Sub, "child.ogg"),
    Alias = filename:join(D, "alias.flac"),
    ok = file:make_symlink(Song, Alias),
    ok = file:make_symlink(D, filename:join(D, "loop")),
    ok = file:make_symlink(D, filename:join(Sub, "parent")),
    ?assertEqual([Alias, Song, Child], media_scan:discover(D)),
    ?assertEqual([Alias, Song], media_scan:discover(D, false))
end).

directory_alias_to_another_source_is_followed_test() -> with_root(fun(D) ->
    Root = filename:join(D, "music"), ok = file:make_dir(Root),
    Other = filename:join(D, "collection"), ok = file:make_dir(Other),
    _ = write_file(Other, "song.flac"),
    Alias = filename:join(Root, "album"),
    ok = file:make_symlink(Other, Alias),
    ?assertEqual([filename:join(Alias, "song.flac")], media_scan:discover(Root))
end).

unknown_extension_uses_literal_argv_test() -> with_root(fun(D) ->
    Log = filename:join(D, "argv"),
    true = os:putenv("ERM_SCAN_TEST_ARGV", Log),
    fake_probe(D, "printf '%s\\0' \"$@\" > \"$ERM_SCAN_TEST_ARGV\"\nprintf 'audio\\n'\n"),
    Path = write_file(D, "quote' $(printf injected) ;.unknown"),
    ?assertEqual([Path], media_scan:discover(Path)),
    {ok, Data} = file:read_file(Log),
    Args = binary:split(Data, <<0>>, [global, trim_all]),
    ?assertEqual([<<"-v">>, <<"quiet">>, <<"-protocol_whitelist">>, <<"file">>,
                  <<"-show_entries">>, <<"stream=codec_type">>, <<"-of">>, <<"csv=p=0">>,
                  <<"-i">>, unicode:characters_to_binary(Path)], Args)
end).

unknown_video_extension_is_discovered_test() -> with_root(fun(D) ->
    fake_probe(D, "printf 'subtitle\\nvideo\\n'\n"),
    Path = write_file(D, "video.unknown"),
    ?assert(media_scan:is_media(Path))
end).

failed_probe_does_not_accept_output_test() -> with_root(fun(D) ->
    fake_probe(D, "printf 'audio\\n'\nexit 1\n"),
    Path = write_file(D, "broken.unknown"),
    ?assertNot(media_scan:is_media(Path))
end).

hung_probe_is_bounded_test_() -> {timeout, 5, fun() -> with_root(fun(D) ->
    PidFile = filename:join(D, "probe.pid"),
    true = os:putenv("ERM_SCAN_TEST_PID", PidFile),
    fake_probe(D, "echo $$ > \"$ERM_SCAN_TEST_PID\"\nexec /bin/sleep 30\n"),
    Path = write_file(D, "blocked.unknown"),
    Started = erlang:monotonic_time(millisecond),
    ?assertNot(media_scan:is_media(Path)),
    Elapsed = erlang:monotonic_time(millisecond) - Started,
    ?assert(Elapsed >= 1900),
    ?assert(Elapsed < 3500),
    ?assert(wait_stopped(read_pid(PidFile), 1000))
end) end}.

cancelled_scan_terminates_external_probe_test() -> with_root(fun(D) ->
    PidFile = filename:join(D, "probe.pid"),
    true = os:putenv("ERM_SCAN_TEST_PID", PidFile),
    fake_probe(D, "echo $$ > \"$ERM_SCAN_TEST_PID\"\nexec /bin/sleep 30\n"),
    Path = write_file(D, "blocked.unknown"),
    {Worker, Monitor} = spawn_monitor(fun() -> media_scan:is_media(Path) end),
    ?assert(wait_file(PidFile, 1000)),
    Pid = read_pid(PidFile), exit(Worker, kill),
    receive {'DOWN', Monitor, process, Worker, killed} -> ok after 1000 -> error(worker_alive) end,
    ?assert(wait_stopped(Pid, 1000))
end).

output_limit_terminates_external_probe_test() -> with_root(fun(D) ->
    PidFile = filename:join(D, "probe.pid"),
    true = os:putenv("ERM_SCAN_TEST_PID", PidFile),
    fake_probe(D, ["echo $$ > \"$ERM_SCAN_TEST_PID\"\nprintf '", lists:duplicate(64, $x),
                   "'\nexec /bin/sleep 30\n"]),
    ?assertEqual({error, output_limit}, media_scan:probe([], 16)),
    ?assert(wait_stopped(read_pid(PidFile), 1000))
end).

missing_ffprobe_is_reported_test() -> with_root(fun(D) ->
    true = os:putenv("PATH", D),
    ?assertEqual({error, ffprobe_not_found}, media_scan:probe([], 1024))
end).

read_pid(Path) ->
    {ok, Data} = file:read_file(Path), binary_to_list(string:trim(Data)).
wait_file(Path, Timeout) ->
    wait_until(fun() -> filelib:is_file(Path) end, erlang:monotonic_time(millisecond) + Timeout).
wait_stopped(Pid, Timeout) ->
    wait_until(fun() ->
        case file:read_file("/proc/" ++ Pid ++ "/stat") of
            {error, enoent} -> true;
            {ok, Stat} ->
                %% A zombie has exited and is waiting for its OS parent to reap
                %% it. Erlang's port driver can process that event a tick later.
                case binary:split(Stat, <<") ">>) of [_, <<"Z ", _/binary>>] -> true; _ -> false end;
            _ -> false
        end
    end, erlang:monotonic_time(millisecond) + Timeout).
wait_until(Check, Deadline) ->
    case Check() of
        true -> true;
        false -> case erlang:monotonic_time(millisecond) >= Deadline of
            true -> false;
            false -> timer:sleep(10), wait_until(Check, Deadline)
        end
    end.

write_file(D, Name) ->
    Path = filename:join(D, Name), ok = file:write_file(Path, <<"fixture">>), Path.

fake_probe(D, Body) ->
    Bin = filename:join(D, "bin"), ok = file:make_dir(Bin),
    Probe = filename:join(Bin, "ffprobe"),
    ok = file:write_file(Probe, ["#!/bin/sh\n", Body]),
    ok = file:change_mode(Probe, 8#700),
    true = os:putenv("PATH", Bin ++ ":" ++ os:getenv("PATH", "")), ok.

with_root(F) ->
    D = filename:join("/tmp", "erm-media-scan-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(D),
    OldPath = os:getenv("PATH"), OldLog = os:getenv("ERM_SCAN_TEST_ARGV"),
    OldPid = os:getenv("ERM_SCAN_TEST_PID"),
    try F(D)
    after
        restore("PATH", OldPath), restore("ERM_SCAN_TEST_ARGV", OldLog),
        restore("ERM_SCAN_TEST_PID", OldPid), file:del_dir_r(D)
    end.
restore(K, false) -> os:unsetenv(K);
restore(K, V) -> os:putenv(K, V).
