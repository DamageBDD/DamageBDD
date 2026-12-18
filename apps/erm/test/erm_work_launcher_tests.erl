%% Exercise the installed argv boundary in a clean, disposable release layout.
-module(erm_work_launcher_tests).
-include_lib("eunit/include/eunit.hrl").

work_launcher_test_() -> {timeout, 30, fun work_launcher/0}.

work_launcher() ->
    Tmp = <<"/tmp/erm launcher (test) $literal ", (erm_work_os:key())/binary>>,
    ok = file:make_dir(Tmp),
    try
        ok = file:change_mode(Tmp, 8#700),
        Exe = release(Tmp),
        Repo = filename:join(Tmp, <<"repo">>),
        Example = filename:join(Repo, <<"apps/erm/example">>),
        ok = filelib:ensure_dir(Example),
        ok = file:write_file(Example, <<"original\n">>),
        Git = fun(Args) -> erm_work_git:git(Repo, Args) end,
        Git(["init", "-q", "-b", "main"]),
        Git(["add", "apps"]),
        Git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "base"]),
        Env = [{"HOME", Tmp}, {"XDG_STATE_HOME", filename:join(Tmp, <<"state">>)},
               {"ERM_WORK_MODEL", false}, {"ERM_WORK_ECAI", false},
               {"ERL_FLAGS", "-eval halt(42)."}, {"ERL_AFLAGS", "-eval halt(43)."}],
        Title = <<"chat $(touch injected) & panel -eval halt(44).">>,
        {0, Out} = erm_work_os:run(Exe, ["work", "new", Title, "--scope", "apps/erm", "--json"],
                                  #{cwd => Repo, env => Env, timeout => 20000}),
        ?assertMatch(#{<<"title">> := Title, <<"state">> := <<"active">>}, json:decode(Out)),
        ?assertNot(filelib:is_file(filename:join(Repo, <<"injected">>)))
    after file:del_dir_r(Tmp) end.

release(Tmp) ->
    Root = code:root_dir(),
    Ver = erlang:system_info(version),
    Dir = "erts-" ++ Ver,
    ok = file:make_symlink(filename:join(Root, Dir), filename:join(Tmp, Dir)),
    Lib = filename:join(Tmp, <<"lib">>),
    ok = file:make_dir(Lib),
    lists:foreach(fun(App) ->
        Src = code:lib_dir(App),
        ok = file:make_symlink(Src, filename:join(Lib, filename:basename(Src)))
    end, [kernel, stdlib, crypto]),
    Ebin = filename:join(Lib, <<"erm-test/ebin">>),
    ok = filelib:ensure_dir(Ebin),
    ok = file:make_symlink(filename:dirname(code:which(erm_work)), Ebin),
    Meta = filename:join(Tmp, <<"releases/start_erl.data">>),
    Boot = filename:join(Tmp, <<"releases/test">>),
    ok = filelib:ensure_path(Boot),
    ok = file:write_file(Meta, [Ver, " test"]),
    lists:foreach(fun(Name) ->
        {ok, _} = file:copy(filename:join(Root, "bin/no_dot_erlang.boot"), filename:join(Boot, Name))
    end, ["start.boot", "desktop_clean.boot"]),
    AppDir = filename:dirname(filename:dirname(filename:absname(?FILE))),
    Exe = filename:join(Tmp, <<"bin/erm">>),
    ok = filelib:ensure_dir(Exe),
    {ok, _} = file:copy(filename:join(AppDir, "packaging/userspace/erm"), Exe),
    ok = file:change_mode(Exe, 8#700),
    Link = filename:join(Tmp, <<"erm">>),
    ok = file:make_symlink("bin/erm", Link),
    Link.
