-module(steps_docker_script_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

-define(BUILDER, <<"damagebdd/manjaro-arm-builder:aarch64-v4">>).
-define(CID, <<"QmSPtNLe1cJQ9hYei1vxJuAV4wNRGTZoW3sJHgVLN3BEDg">>).

with_work_dir(Test) ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:absname(filename:join(Root, "damage-test-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))))),
    ok = file:make_dir(Dir),
    try
        ok = file:change_mode(Dir, 8#700),
        Test(Dir)
    after
        ok = file:del_dir_r(Dir)
    end.

assert_mode(Path, Type, Expected) ->
    {ok, #file_info{type = Type, mode = Mode}} = file:read_link_info(Path),
    ?assertEqual(Expected, Mode band 8#777).

assert_scrubbed(Path) ->
    assert_mode(Path, regular, 8#600),
    ?assertEqual({ok, <<>>}, file:read_file(Path)).

private_script_test() ->
    with_work_dir(fun(Dir) ->
        Script = <<"printf 'private example'\n">>,
        Out = filename:join(Dir, "out"),
        {ok, Staged} = steps_docker:with_run_script(Dir, Script, fun(Path) ->
            ?assertNotEqual(Dir, filename:dirname(Path)),
            assert_mode(filename:dirname(Path), directory, 8#700),
            assert_mode(Path, regular, 8#644),
            ?assertEqual({ok, Script}, file:read_file(Path)),
            Args = steps_docker:run_args(Out, Path, <<"job">>, <<"damage">>, <<"builder">>),
            ?assert(lists:suffix([
                "--user", "damage", "--security-opt", "no-new-privileges:true",
                "--cap-drop", "ALL", "-v", Out ++ ":/out/",
                "-v", Path ++ ":/tmp/damagebdd-script.sh:ro",
                "-w", "/opt/workspace", "builder", "/bin/sh", "/tmp/damagebdd-script.sh"
            ], Args)),
            ?assertNot(lists:member(binary_to_list(Script), Args)),
            ok
        end),
        assert_scrubbed(Staged),
        {failed, Next} = steps_docker:with_run_script(Dir, Script, fun(_) -> failed end),
        ?assertNotEqual(Staged, Next),
        assert_scrubbed(Next)
    end).

exception_scrubs_script_test() ->
    with_work_dir(fun(Dir) ->
        ?assertError(simulated_failure, steps_docker:with_run_script(
            Dir, <<"test">>, fun(_) -> error(simulated_failure) end)),
        [Path] = filelib:wildcard(filename:join([Dir, "script-*", "*.sh"])),
        assert_scrubbed(Path)
    end).

specific_script_diagnostic_test() ->
    Msg = <<"/bin/sh: 0: cannot open /tmp/damagebdd-script.sh: permission denied">>,
    Hint = steps_docker:docker_error_hint(Msg),
    ?assertMatch({_, _}, binary:match(Hint, <<"/tmp/damagebdd-script.sh">>)),
    ?assertEqual(nomatch, binary:match(Hint, <<"socket">>)),
    ?assertNotEqual(Hint, steps_docker:docker_error_hint(<<"open docker.sock: permission denied">>)).

pinephone_step_requires_admin_test() ->
    Parts = damage_step_tokenizer:tokenize(
        <<"I run docker image tagged \"", ?BUILDER/binary, "\" with PinePhone build cache">>
    ),
    Context = steps_docker:record_build(?CID, ?BUILDER, #{}),
    ?assertThrow(unauthorized, steps_docker:step([], Context, <<"Then">>, 1, Parts, <<>>)).

pinephone_pinned_build_test() ->
    Ctx = steps_docker:record_build(?CID, ?BUILDER, #{}),
    ?assertMatch(#{docker_image_tag := ?BUILDER, docker_pinephone_cid := ?CID}, Ctx),
    lists:foreach(fun(Other) ->
        ?assertNot(maps:is_key(docker_pinephone_cid, Other))
    end, [
        steps_docker:record_build(<<"other">>, ?BUILDER, Ctx),
        steps_docker:record_build(?CID, <<"other">>, Ctx),
        steps_docker:record_build(?CID, ?BUILDER, Ctx#{fail => <<"build failed">>})
    ]).

inspection(Output) ->
    #{cmd_result => {ok, [{stdout, [Output]}]}}.

pinephone_cache_args_test() ->
    Hex = binary:copy(<<"a1">>, 32),
    Id = <<"sha256:", Hex/binary>>,
    Inspect = inspection(<<"linux/arm64 ", Id/binary, "\n">>),
    ?assertEqual({ok, Id}, steps_docker:pinephone_image(Inspect)),
    Mount = "type=volume,src=damage-pinephone-develop-" ++ binary_to_list(Hex) ++
        ",dst=/home/damage/.cache",
    ["run" | Generic] = steps_docker:run_args("out", "script", <<"job">>, <<"damage">>, Id),
    ?assertNot(lists:member("--mount", Generic)),
    ?assertNot(lists:member("--rm", Generic)),
    ?assert(lists:suffix([binary_to_list(Id), "/bin/sh", "/tmp/damagebdd-script.sh"], Generic)),
    ?assertEqual(["run", "--pull=never", "--platform", "linux/arm64", "--mount", Mount,
        "-e", "PHONE_CACHE_IMAGE=" ++ binary_to_list(Id) | Generic],
        steps_docker:run_args("out", "script", <<"job">>, <<"damage">>, {pinephone, Id})).

pinephone_bad_inspect_test() ->
    Hex = binary:copy(<<"ab">>, 32),
    Line = <<"linux/arm64 sha256:", Hex/binary>>,
    Failed = (inspection(Line))#{fail => <<"docker image inspect failed">>},
    ?assertEqual(Failed, steps_docker:pinephone_image(Failed)),
    lists:foreach(fun(Output) ->
        ?assertMatch(#{fail := _}, steps_docker:pinephone_image(inspection(Output)))
    end, [
        <<>>, <<"linux/amd64 sha256:", Hex/binary>>, <<"linux/arm64 sha256:00">>,
        <<"linux/arm64 sha256:", (string:uppercase(Hex))/binary>>,
        <<Line/binary, ",dst=/tmp">>, <<Line/binary, "\n", Line/binary, "\n">>
    ]).

%% Optional local integration test. Never pull an image or run the build.
%% Exercise both the named builder user and a guaranteed different numeric UID.
docker_bind_test_() ->
    case os:getenv("DAMAGE_DOCKER_TEST_IMAGE") of
        false -> [];
        "" -> [];
        Image -> {timeout, 90, fun() -> smoke(Image) end}
    end.

smoke(Image) ->
    with_work_dir(fun(Dir) ->
        Script = <<"set -eu\ntest \"$(id -u)\" -ne 0\ntest ! -w \"$0\"\necho script-readable\n">>,
        {ok, Staged} = steps_docker:with_run_script(Dir, Script, fun(Path) ->
            {ok, #file_info{uid = Owner}} = file:read_file_info(Path),
            Alt = case Owner of 65534 -> "65533:65533"; _ -> "65534:65534" end,
            lists:foreach(fun(User) ->
                Args = ["run", "--rm", "--pull=never", "--network=none",
                        "--user", User, "--security-opt", "no-new-privileges:true",
                        "--cap-drop", "ALL", "-v", Path ++ ":/tmp/damagebdd-script.sh:ro",
                        "--entrypoint", "/bin/sh", Image, "/tmp/damagebdd-script.sh"],
                Port = open_port({spawn_executable, os:find_executable("docker")},
                    [binary, exit_status, use_stdio, stderr_to_stdout, {args, Args}]),
                {Status, Output} = collect(Port, <<>>),
                ?assertEqual({0, true}, {Status, binary:match(Output, <<"script-readable">>) =/= nomatch})
            end, ["damage", Alt])
        end),
        assert_scrubbed(Staged)
    end).

collect(Port, Output) ->
    receive
        {Port, {data, Chunk}} -> collect(Port, <<Output/binary, Chunk/binary>>);
        {Port, {exit_status, Status}} -> {Status, Output}
    after 30000 ->
        port_close(Port),
        error(docker_smoke_timeout)
    end.
