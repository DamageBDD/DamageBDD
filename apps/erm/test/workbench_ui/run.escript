#!/usr/bin/env escript
%%! +S 2:2 -noinput -start_epmd false
%% Exercise the native Workbench with a real repository and the test GTKGS backend.
-mode(compile).

main([]) ->
    Test = filename:dirname(filename:absname(escript:script_name())),
    App = filename:dirname(filename:dirname(Test)),
    Tmp = filename:join(os:getenv("TMPDIR", "/tmp"), "erm-gui-" ++
                        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))),
    ok = file:make_dir(Tmp),
    Result = try
        ok = file:change_mode(Tmp, 8#700),
        setup(Tmp, App),
        application:set_env(erm, log_to_file, false),
        eunit:test(erm_workbench_ui_tests, [verbose])
    after
        file:del_dir_r(Tmp)
    end,
    case Result of ok -> ok; _ -> halt(1) end.

setup(Tmp, App) ->
    lists:foreach(fun os:unsetenv/1, ["ERM_WORK_REPO", "ERM_WORK_MODEL", "ERM_WORK_ECAI",
                                    "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"]),
    lists:foreach(fun({K,V}) -> true = os:putenv(K, filename:join(Tmp, V)) end,
        [{"HOME","home"}, {"XDG_STATE_HOME","state"}, {"XDG_CONFIG_HOME","config"},
         {"ERL_CRASH_DUMP","erl_crash.dump"}, {"WB_TEST_DIR","local repository"},
         {"WB_OTHER_DIR","second checkout"}]),
    true = os:putenv("GIT_CONFIG_NOSYSTEM", "1"),
    ok = file:make_dir(os:getenv("HOME")),
    Ebin = filename:join([Tmp, "erm-0.1", "ebin"]),
    ok = filelib:ensure_path(Ebin),
    ok = file:make_symlink(filename:join(App, "priv"), filename:join(Tmp, "erm-0.1/priv")),
    true = code:add_patha(Ebin),
    Sources = ["src/gtknode4_backend.erl", "src/erm_log.erl", "src/gtknode4.erl",
               "src/gtknode4_sup.erl", "src/gtknode4_fake.erl", "src/gtkgs.erl",
               "src/gtkgs_motion.erl", "src/erm_theme.erl", "test/erm_games_ui_fake.erl",
               "src/erm_work.erl", "src/erm_workbench.erl",
               "test/workbench_ui/erm_workbench_ui_tests.erl"] ++
              filelib:wildcard("src/erm_work_*.erl", App),
    lists:foreach(fun(Source) ->
        {ok, _} = compile:noenv_file(filename:join(App, Source),
            [report, warnings_as_errors, {outdir, Ebin}, {d, 'ERM_WORKBENCH_UI_ISOLATED'}])
    end, Sources),
    Repo = unicode:characters_to_binary(os:getenv("WB_TEST_DIR")),
    File = filename:join(Repo, <<"apps/erm/example.erl">>),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, <<"test\n">>),
    Git = fun(Args) -> erm_work_git:git(Repo, Args) end,
    Git(["init", "-q", "-b", "main"]),
    Git(["add", "apps"]),
    Git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "base"]),
    Git(["clone", "-q", Repo, os:getenv("WB_OTHER_DIR")]),
    ok.
