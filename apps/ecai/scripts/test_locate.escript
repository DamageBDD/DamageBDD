#!/usr/bin/env escript
%%! +S 2:2 +A 2
%% SPDX-License-Identifier: Apache-2.0
%% Build and run the locate suites without touching a user's index or ERM node.
-mode(compile).

main([]) ->
    Scripts = filename:dirname(filename:absname(escript:script_name())),
    Apps = filename:dirname(filename:dirname(Scripts)),
    Suffix = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Work = filename:absname(filename:join(os:getenv("TMPDIR", "/tmp"), "locate-test-" ++ Suffix)),
    ok = file:make_dir(Work),
    try
        ok = file:change_mode(Work, 8#700),
        os:putenv("ERL_CRASH_DUMP", filename:join(Work, "erl_crash.dump")),
        [os:unsetenv(Key) || Key <- ["ERM_USER_SERVICE", "ERM_USER_DESKTOP_HOME",
                                     "DISPLAY", "WAYLAND_DISPLAY", "MIR_SOCKET"]],
        Lib = filename:join(Work, "ecai-0.1"),
        Native = filename:join([Lib, "priv", "locate", "elocate"]),
        setup_native(Scripts, Work, Native),
        os:putenv("LOCATE_NATIVE_BIN", Native),
        ok = file:set_cwd(Apps),
        Ebin = filename:join(Lib, "ebin"),
        ok = file:make_dir(Ebin),
        true = code:add_patha(Ebin),
        Tests = filelib:wildcard("ecai/test/ecai_locate*tests.erl"),
        compile_files(Ebin, [], Tests ++ filelib:wildcard("ecai/src/ecai_locate*.erl") ++
            ["ecai/src/ecai_learning_store.erl", "ecai/src/ecai_code_paths.erl",
             "ecai/src/ecai_learning_segments.erl", "ecai/src/ecai_learning_legacy.erl",
             "ecai/src/ecai_relation.erl"]),
        maybe_nif(Lib, Ebin),
        Recovery = filename:join(Work, "elocate-recovery"),
        run(os:getenv("CC","cc"), ["-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
            "-o", Recovery, "ecai/test/elocate_recovery.c", "-lzstd", "-lsqlite3", "-pthread", "-ldl"]),
        run(Recovery, [Work]),
        compile_desktop(Ebin),
        run("escript", [filename:join(Scripts, "benchmark_postings.escript"), "--self-test"]),
        run("escript", ["erm/test/locate_isolated/stage_test.escript"]),
        suite(Work, Ebin, "ecai", [list_to_atom(filename:basename(F, ".erl")) || F <- Tests]),
        suite(Work, Ebin, "gui", [erm_locate_tests]),
        suite(Work, Ebin, "watch", [hlwm_events, erm_locate_watch_tests])
    after
        file:del_dir_r(Work)
    end;
main(_) ->
    io:format(standard_error, "usage: test_locate.escript~n", []),
    halt(64).

setup_native(Scripts, Work, Native) ->
    Path = case os:getenv("LOCATE_NATIVE_BIN", "") of
        "" -> install_test(filename:join(Scripts, "build_locate.escript"), Work);
        Override -> filename:absname(Override)
    end,
    true = os:find_executable(Path) =/= false,
    ok = filelib:ensure_dir(Native),
    ok = file:make_symlink(Path, Native).

%% Exercise the same managed upgrade path used on desktops. Build only once.
install_test(Builder, Work) ->
    Home = filename:join(Work, "test home"),
    Path = filename:join([Home, ".local", "bin", "elocate"]),
    ok = filelib:ensure_dir(Path),
    Env = [{"HOME", Home}],
    ok = file:write_file(Path, <<"other">>),
    rejected(Builder, Path, Env, <<"unmanaged_destination">>),
    {ok, <<"other">>} = file:read_file(Path),
    ok = file:delete(Path),
    ok = file:make_symlink("missing", Path),
    rejected(Builder, Path, Env, <<"unsafe_destination">>),
    {ok, "missing"} = file:read_link(Path),
    ok = file:delete(Path),
    {ok, Path} = zip:create(Path, [{"legacy", <<>>}], [{comment, "ecai-locate/user-install/v1"}]),
    run("escript", [Builder, "--install"], Env),
    {ok, <<127, "ELF", _/binary>> = Installed} = file:read_file(Path),
    rejected(Builder, Path, [{"CC", filename:join(Work, "missing compiler")} | Env],
             <<"compiler_missing">>),
    {ok, Installed} = file:read_file(Path),
    io:put_chars("Installer checks passed.\n"),
    Path.

rejected(Builder, Path, Env, Reason) ->
    {1, Message} = command("escript", [Builder, "--output", Path], Env),
    true = binary:match(Message, Reason) =/= nomatch.

maybe_nif(Lib, Ebin) ->
    case os:getenv("LOCATE_TEST_NIF") of
        "1" ->
            Include = filename:join([code:root_dir(), "usr", "include"]),
            run(os:getenv("CC", "cc"), ["-O2", "-fPIC", "-shared", "-I" ++ Include,
                "-o", filename:join([Lib, "priv", "ecai.so"]),
                "ecai/c_src/ecai_nif.c", "-lcrypto", "-lgmp"]),
            {ok, ecai} = compile:file("ecai/src/ecai.erl",
                [{i, "ecai/include"}, {outdir, Ebin}, report_errors, report_warnings]),
            ok;
        _ -> ok
    end.

compile_desktop(Ebin) ->
    compile_files(Ebin, [], ["erm/src/gtknode4_backend.erl"]),
    Defs = [{d, 'ERM_LOCATE_ISOLATED'}],
    compile_files(Ebin, Defs, [
        "erm/src/erm_log.erl", "erm/src/gtknode4.erl", "erm/src/gtknode4_fake.erl",
        "erm/src/gtknode4_sup.erl", "erm/src/gtkgs.erl", "erm/src/gtkgs_motion.erl",
        "erm/test/erm_games_ui_fake.erl", "erm/src/erm_locate.erl",
        "erm/src/erm_locate_schedule.erl", "erm/src/erm_locate_watch.erl", "erm/src/erm_sup.erl",
        "erm/src/erm_optional_services.erl", "erm/src/erm_share.erl", "erm/src/erm_subsonic.erl",
        "erm/src/erm_dev_reload.erl", "erm/test/locate_isolated/erm_locate_tests.erl",
        "erm/test/locate_isolated/erm_locate_watch_tests.erl"]),
    compile_files(Ebin, [{d, 'TEST'} | Defs], ["erm/src/hlwm_events.erl"]).

compile_files(Ebin, Defs, Files) ->
    Options = [{outdir, Ebin}, warnings_as_errors, report_errors, report_warnings | Defs],
    lists:foreach(fun(F) -> {ok, _} = compile:file(F, Options) end, Files).

%% Distinct VMs isolate the fake backend, named supervisors and reloader.
suite(Work, Ebin, Name, Tests) ->
    Base = filename:join(Work, Name),
    os:putenv("ECAI_LOCATE_HOME", filename:join(Base, "index")),
    os:putenv("XDG_STATE_HOME", filename:join(Base, "state")),
    os:putenv("XDG_CONFIG_HOME", filename:join(Base, "config")),
    Eval = io_lib:format(
        "application:set_env(erm, log_to_file, false), "
        "application:set_env(ecai, locate_script, os:getenv(\"LOCATE_NATIVE_BIN\")), "
        "case eunit:test(~p, [verbose]) of ok -> halt(0); _ -> halt(1) end.", [Tests]),
    run("erl", ["+S", "2:2", "-noshell", "-pa", Ebin, "-eval", lists:flatten(Eval)]).

run(Command, Args) -> run(Command, Args, []).

run(Command, Args, Env) ->
    {Code, Data} = command(Command, Args, Env),
    io:put_chars(Data),
    case Code of
        0 -> ok;
        _ -> error({failed, Command, Code})
    end.

command(Command, Args, Env) ->
    case os:find_executable(Command) of
        false -> error({missing_executable, Command});
        Exe -> result(open_port({spawn_executable, Exe},
                       [binary, exit_status, stderr_to_stdout, {args, Args}, {env, Env}]), [])
    end.

result(Port, Acc) ->
    receive
        {Port, {data, Bytes}} -> result(Port, [Bytes | Acc]);
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(lists:reverse(Acc))}
    end.
