-module(erm_work_verify_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-import(filename,[join/2]).

with_repo(Fun) ->
    Repo = <<"/tmp/erm verify ", (erm_work_os:key())/binary>>,
    ok = erm_work_os:mkdir(Repo),
    try
        git(Repo, ["init", "-q", "-b", "main"]),
        ok = file:write_file(join(Repo, "sample"), <<"original\n">>),
        Fun(Repo, commit(Repo))
    after
        file:del_dir_r(Repo)
    end.

git(Repo, Args) -> erm_work_git:git(Repo, Args).

commit(Repo) ->
    git(Repo, ["add", "-A"]),
    git(Repo, ["-c", "user.name=Test", "-c", "user.email=test@example.org",
               "-c", "commit.gpgsign=false", "commit", "-qm", "fixture"]),
    git(Repo, ["rev-parse", "HEAD"]).

exact_object_and_log_test() ->
    with_repo(fun(Repo, Head) ->
        Log = join(Repo, "evidence"),
        ok = file:write_file(join(Repo, "sample"), <<"bad  \n">>),
        Bad = commit(Repo),
        ok = file:write_file(join(Repo, "sample"), <<"private edit\n">>),
        ?assert(erm_work_verify:run(Repo, Head, <<"check">>, Log)),
        ?assertNot(erm_work_verify:run(Repo, Bad, <<"check">>, join(Repo, "bad"))),
        ?assertEqual({ok, <<"private edit\n">>}, file:read_file(join(Repo, "sample"))),
        {ok, #file_info{mode = Mode}} = file:read_file_info(Log),
        ?assertEqual(8#600, Mode band 8#777),
        {ok, Before} = file:read_file(Log),
        ?assertNotEqual(nomatch, binary:match(Before, <<"Structural check only">>)),
        ?assertThrow({work_error, _}, erm_work_verify:run(Repo, Head, <<"check">>, Log)),
        ?assertEqual({ok, Before}, file:read_file(Log)),
        lists:foreach(fun({C, P}) ->
            ?assertThrow({work_error, _}, erm_work_verify:run(Repo, C, P, join(Repo, "invalid")))
        end, [{<<"HEAD">>, <<"check">>}, {Head, <<"unknown">>}, {Head, <<"eunit other">>},
              {binary:copy(<<"1">>, 40), <<"check">>}])
    end).

merge_delta_test() ->
    with_repo(fun(Repo, Base) ->
        ok = file:write_file(join(Repo, "sample"), <<"bad  \n">>),
        Other = commit(Repo),
        Merge = git(Repo, ["-c", "user.name=Test", "-c", "user.email=test@example.org",
                           "commit-tree", "HEAD^{tree}", "-p", Base, "-p", Other, "-m", "merge"]),
        ?assertNot(erm_work_verify:run(Repo, Merge, <<"check">>, join(Repo, "merge")))
    end).

-ifdef(TEST).
snapshot_test() ->
    with_repo(fun(Repo, _) ->
        ok = file:write_file(join(Repo, ".gitattributes"), <<"sample export-ignore\n">>),
        ok = file:make_symlink("sample", join(Repo, "link")),
        ok = file:change_mode(join(Repo, "sample"), 8#700),
        Head = commit(Repo),
        ok = file:write_file(join(Repo, "sample"), <<"local edit">>),
        ok = file:write_file(join(Repo, "secret"), <<"local secret">>),
        Dest = join(Repo, "archive"),
        ok = erm_work_verify:snapshot(Repo, Head, Dest),
        ?assertEqual({ok, <<"original\n">>}, file:read_file(join(Dest, "link"))),
        {ok, #file_info{mode = Mode}} = file:read_file_info(join(Dest, "sample")),
        ?assertEqual(8#700, Mode band 8#777),
        ?assertNot(filelib:is_file(join(Dest, "secret"))),
        ?assertNot(filelib:is_dir(join(Dest, ".git")))
    end).

reject_external_link_and_gitlink_test() ->
    with_repo(fun(Repo, _) ->
        ok = file:make_symlink("../outside", join(Repo, "outside")),
        Head = commit(Repo),
        ?assertThrow({work_error, <<"External link", _/binary>>},
                     erm_work_verify:snapshot(Repo, Head, join(Repo, "out"))),
        git(Repo, ["update-index", "--add", "--cacheinfo", "160000", Head, "sub"]),
        git(Repo, ["-c", "user.name=Test", "-c", "user.email=test@example.org",
                   "-c", "commit.gpgsign=false", "commit", "-qm", "gitlink"]),
        ?assertThrow({work_error, <<"Unsupported", _/binary>>},
                     erm_work_verify:snapshot(Repo, git(Repo, ["rev-parse", "HEAD"]), join(Repo, "out2")))
    end).

isolation_test() ->
    Args = erm_work_verify:sandbox(<<"/snapshot">>, <<"/beam">>, <<"/deps">>),
    lists:foreach(fun(Arg) -> ?assert(lists:member(Arg, Args)) end,
                  ["--unshare-all", "--disable-userns", "--clearenv", "--die-with-parent",
                   "REBAR_OFFLINE", "ERM_NATIVE_VOICE", "2147483648", "/dependencies"]),
    lists:foreach(fun(Arg) -> ?assertNot(lists:member(Arg, Args)) end,
                  ["--share-net", "--bind", "--dev-bind"]),
    ?assertEqual(3, length([ok || "--ro-bind" <- Args])),
    {"/usr/bin/systemd-run", Scope} = erm_work_verify:scoped(true, <<"/beam">>, Args),
    ?assert(lists:member("--property=TasksMax=2048", Scope)),
    ?assert(lists:member("--expand-environment=no", Scope)),
    ?assert(lists:member("scope", Scope)),
    {"/usr/bin/prlimit", Legacy} = erm_work_verify:scoped(false, <<"/beam">>, Args),
    ?assert(lists:member("/usr/bin/bwrap", Legacy)).

cap_test() ->
    Current = <<"Max core file size    unlimited unlimited bytes\n"
                "Max cpu time          200       600       seconds\n"
                "Max file size         unlimited unlimited bytes\n"
                "Max processes         1200      9000      processes\n">>,
    Limits = ["--core=0:0", "--cpu=200:600", "--fsize=134217728:134217728"],
    ?assertEqual(Limits, erm_work_verify:limits(true, Current)),
    ?assertEqual(Limits ++ ["--nproc=1200:2048"], erm_work_verify:limits(false, Current)).

scope_validation_test() ->
    with_repo(fun(Root, _) ->
        Group = <<"0::/user.slice/app.slice/run-1.scope\n">>,
        Dir = join(Root, "user.slice/app.slice/run-1.scope"),
        ok = filelib:ensure_path(Dir),
        ok = file:write_file(join(Dir, "cgroup.procs"), <<"101\n202\n">>),
        lists:foreach(fun({Cap, Valid}) ->
            ok = file:write_file(join(Dir, "pids.max"), Cap),
            ?assertEqual(Valid, erm_work_verify:checked_group(Group, Root, <<"101">>))
        end, [{<<"max">>, false}, {<<"2049">>, false}, {<<"0">>, false},
              {<<"512">>, true}, {<<"2048\n">>, true}]),
        ?assertNot(erm_work_verify:checked_group(Group, Root, <<"10">>)),
        ?assertNot(erm_work_verify:checked_group(<<"0::/../user.slice/app.slice/run-1.scope">>,
                                                 Root, <<"101">>)),
        ?assertNot(erm_work_verify:checked_group(<<Group/binary,"1:cpu:/">>, Root, <<"101">>))
    end).
-endif.
