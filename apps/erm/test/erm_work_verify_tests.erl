-module(erm_work_verify_tests).
%% eunit.hrl also defines TEST when testing production BEAMs.
-ifdef(TEST).
-define(VERIFIER_TEST_EXPORTS, true).
-endif.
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

private_log_path_test() ->
    %% A regular file cannot be the parent directory of a new log.
    Path = join(?FILE, "private-job.log"),
    Commit = binary:copy(<<"a">>,40),
    try erm_work_verify:run_result(<<".">>,Commit,<<"eunit">>,Path) of
        _ -> error(expected_log_failure)
    catch
        throw:{work_error,Message} ->
            ?assertMatch(<<"Cannot create verification log (",_/binary>>,Message),
            ?assertEqual(nomatch,binary:match(Message,<<"private-job.log">>))
    end.

-ifdef(VERIFIER_TEST_EXPORTS).
unavailable_log_test() ->
    Reason = <<"Missing offline build tool">>,
    {ok,ReadOnly} = ram_file:open(<<>>,[read,binary]),
    try
        Expected = iolist_to_binary(["Cannot write verification log (",
                                     file:format_error(ebadf),"). ",Reason]),
        ?assertThrow({work_error,Expected},erm_work_verify:unavailable(ReadOnly,Reason))
    after file:close(ReadOnly) end,
    {ok,Writable} = ram_file:open(<<>>,[read,write,binary]),
    try
        ?assertThrow({work_error,Reason},erm_work_verify:unavailable(Writable,Reason)),
        ?assertEqual({ok,<<"\nVerification unavailable: ",Reason/binary,"\n">>},
                     ram_file:get_file(Writable))
    after file:close(Writable) end.
-endif.

exact_object_and_log_test() ->
    with_repo(fun(Repo, Head) ->
        Log = join(Repo, "evidence"),
        ok = file:write_file(join(Repo, "sample"), <<"bad  \n">>),
        Bad = commit(Repo),
        ok = file:write_file(join(Repo, "sample"), <<"private edit\n">>),
        ?assert(erm_work_verify:run(Repo, Head, <<"check">>, Log)),
        ?assertNot(erm_work_verify:run(Repo, Bad, <<"check">>, join(Repo, "bad"))),
        ?assertMatch({failed,<<"Structural diff check exited with status ",_/binary>>},
                     erm_work_verify:run_result(Repo, Bad, <<"eunit">>, join(Repo, "bad-eunit"))),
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

exit_result_test() ->
    lists:foreach(fun(Step) ->
        ?assertEqual(true,erm_work_verify:exit_result(Step,0))
    end,[structural,<<"compile">>,<<"eunit">>]),
    ?assertEqual({failed,<<"Structural diff check exited with status 2.">>},
                 erm_work_verify:exit_result(structural,2)),
    ?assertEqual({failed,<<"Sandboxed compile command exited with status 1.">>},
                 erm_work_verify:exit_result(<<"compile">>,1)),
    ?assertEqual({failed,<<"Sandboxed EUnit command exited with status 124.">>},
                 erm_work_verify:exit_result(<<"eunit">>,124)).

%% Exercise the public entry points against the same bad object. Structural
%% failures must stop before the sandbox starts and retain the stored scope.
scoped_failure_test() ->
    with_repo(fun(Repo, _) ->
        ok = file:write_file(join(Repo,"sample"),<<"trailing whitespace  \n">>),
        Bad = commit(Repo),
        Scope = <<"apps/erm,apps/ecai">>,
        Log = join(Repo,"scoped"),
        ?assertMatch({failed,<<"Structural diff check exited with status ",_/binary>>},
                     erm_work_verify:run_candidate_result(Repo,Bad,<<"eunit">>,Log,Scope)),
        {ok,Bytes} = file:read_file(Log),
        ?assertNotEqual(nomatch,binary:match(Bytes,<<"scope apps/erm,apps/ecai">>)),
        ?assertEqual(false,erm_work_verify:run_candidate(Repo,Bad,<<"eunit">>,join(Repo,"manual"),Scope)),
        ?assertEqual(false,erm_work_verify:run_clean(Repo,Bad,<<"eunit">>,join(Repo,"release"))),
        ?assertEqual(false,erm_work_verify:run_modules(Repo,Bad,<<"sample_tests">>,join(Repo,"modules"))),
        ?assertThrow({work_error,_},
                     erm_work_verify:run_candidate_result(Repo,Bad,<<"eunit">>,join(Repo,"invalid"),<<"apps/../x">>))
    end).

-ifdef(VERIFIER_TEST_EXPORTS).
%% Use two real commits off one base. Only the sandbox callback is replaced.
failure_stage_test_() ->
    {timeout,30,fun() -> with_repo(fun(Repo,Base) ->
        git(Repo,["config","user.name","Test"]),
        git(Repo,["config","user.email","test@example.invalid"]),
        git(Repo,["checkout","-qb","candidate"]),
        write(Repo,"apps/erm/example",<<"candidate\n">>),
        Candidate = commit(Repo),
        git(Repo,["checkout","-q","main"]),
        write(Repo,"sample",<<"advanced\n">>),
        Main = commit(Repo),
        W = join(Repo,"managed"),
        git(Repo,["worktree","add","-qb","managed",W,Base]),
        Log = join(Repo,"preview.log"),
        Job = #{<<"base">>=>Base,<<"candidate">>=>Candidate,<<"auto_log">>=>Log,
                <<"id">>=>erm_work_os:key(),<<"auto_profile">>=><<"eunit">>,
                <<"branch">>=><<"managed">>,<<"path">>=>W,<<"scope">>=><<"apps/erm">>,
                <<"preview_main">>=>Main,<<"preview">>=>null,
                <<"verification_strategy">>=><<"candidate_first">>},
        Run = fun(_,_,Profile,_) -> erm_work_verify:exit_result(Profile,91) end,
        Failure = <<"Candidate verification failed. Sandboxed EUnit command exited with status 91.">>,
        ?assertThrow({work_error,Failure},erm_work_auto:verify_candidate(Repo,Job,Main,Run)),
        ?assertEqual(Base,erm_work_auto:retry_baseline(Job#{<<"auto_error">>=>Failure})),
        ?assertEqual(Main,erm_work_auto:retry_baseline(Job#{<<"auto_error">>=><<"Verification aborted">>})),
        First = Job#{<<"verification_strategy">>:=<<"merge_first">>},
        {preview_failed,Why,Preview,Log} = erm_work_auto:verify_candidate(Repo,First,Main,Run),
        ?assertEqual(<<"Merged preview failed. Sandboxed EUnit command exited with status 91.">>,Why),
        ?assertEqual(Main,erm_work_auto:retry_baseline(First#{<<"auto_error">>=>Why})),
        ?assertEqual(Main,git(Repo,["rev-parse",<<Preview/binary,"^1">>])),
        ?assertEqual(Candidate,git(Repo,["rev-parse",<<Preview/binary,"^2">>])),
        ?assertEqual(Main,git(Repo,["rev-parse","HEAD"]))
    end) end}.

module_selector_test() ->
    Names = <<"one_tests,two_tests">>,
    ?assertEqual([<<"one_tests">>, <<"two_tests">>], erm_work_verify:module_names(Names)),
    ?assertEqual(["eunit", "--module=one_tests,two_tests"],
                 erm_work_verify:rebar_args("eunit", [binary_to_list(Names)])),
    ?assertEqual(["eunit"], erm_work_verify:rebar_args("eunit", [])),
    ?assertEqual(["compile"], erm_work_verify:rebar_args("compile", [])),
    ?assertThrow({work_error,_}, erm_work_verify:rebar_args("compile", ["a"])),
    ?assertThrow({work_error,_}, erm_work_verify:rebar_args("eunit", ["a","b"])),
    lists:foreach(fun(Value) ->
        ?assertThrow({work_error,_}, erm_work_verify:module_names(Value)),
        ?assertThrow({work_error,_}, erm_work_verify:rebar_args("eunit", [binary_to_list(Value)]))
    end, [<<>>, <<",">>, <<"a,">>, <<",b">>, <<"a,,b">>, <<"a,a">>, <<"a, b">>,
          <<"--app=erm">>, <<"a;echo">>, <<"a\n">>, <<"a",0>>, <<"a.erl">>, <<"a/b">>,
          binary:copy(<<"a">>,256), binary:copy(<<"a">>,16385)]),
    TooMany = lists:join(",", ["m" ++ integer_to_list(N) || N <- lists:seq(1,65)]),
    ?assertThrow({work_error,_}, erm_work_verify:module_names(iolist_to_binary(TooMany))).

application_selector_test() ->
    with_repo(fun(Root, _) ->
        Args = fun(App) -> erm_work_verify:application_args(binary_to_list(Root), App) end,
        lists:foreach(fun(App) -> ?assertThrow({work_error,_}, Args(App)) end,
            ["", "../ecai", "ecai,erm", "ecai\n", "--module=foo", "ecai"]),
        write(Root,"apps/ecai/src/ecai.app.src",<<>>),
        write(Root,"apps/ecai/src/ecai_worker.erl",<<>>),
        write(Root,"apps/ecai/test/ecai_worker_tests.erl",<<>>),
        write(Root,"apps/erm/test/other_tests.erl",<<>>),
        ?assertEqual(["eunit","--application=ecai"], Args("ecai")),
        write(Root,"apps/ecai/test/nested/independent_tests.erl",<<>>),
        write(Root,"apps/ecai/test/another_tests.erl",<<>>),
        ?assertEqual(["eunit","--application=ecai","--module=another_tests,independent_tests"],
                     Args("ecai")),
        write(Root,"apps/erm/src/erm.app.src",<<>>),
        ?assertEqual(["eunit","--application=ecai,erm","--module=another_tests,independent_tests,other_tests"],
                     Args("ecai,erm")),
        ?assertThrow({work_error,_},Args("erm,erm")),
        write(Root,"apps/ecai/test/other,unsafe.erl",<<>>),
        ?assertThrow({work_error,_}, Args("ecai"))
    end).

%% A real Rebar run catches both the missing standalone module problem
%% and duplicate execution of companion tests via --dir and --application.
application_rebar_test_() ->
    case os:find_executable("rebar3") of
        false -> [];
        Rebar -> {timeout,60,fun() -> with_repo(fun(Root, _) ->
            write(Root,"rebar.config","{project_app_dirs,[\"apps/*\"]}.\n"),
            lists:foreach(fun(App) ->
                write(Root,"apps/"++App++"/src/"++App++".app.src",
                      ["{application,",App,",[{description,\"fixture\"},{vsn,\"1\"},",
                       "{applications,[kernel,stdlib]},{modules,[]}]}.\n"])
            end,["ecai","erm"]),
            Test = fun(Path, Name, Body) ->
                write(Root,"apps/"++Path++"/"++Name++".erl",
                      ["-module(",Name,").\n-include_lib(\"eunit/include/eunit.hrl\").\n",
                       "example_test() -> ",Body,".\n"])
            end,
            Test("ecai/src","ecai_fixture","ok"),
            Test("ecai/test","ecai_fixture_tests","ok"),
            Test("ecai/test","independent_tests","ok"),
            Test("erm/src","other_fixture","error(unrelated_failure)"),
            Run = fun(Args) ->
                %% The fixture rewrites a test between invocations. Rebar may
                %% otherwise reuse a same-second BEAM or the outer build dir.
                %% Use a separate build root for every nested invocation,
                %% without depending on filesystem timestamp granularity.
                Build = join(Root, <<"rebar-fixture-", (erm_work_os:key())/binary>>),
                ?assertNot(filelib:is_dir(Build)),
                Result = erm_work_os:run(Rebar,Args,#{cwd=>Root,timeout=>18000,max=>1 bsl 20,
                    env=>[{"HOME",Root},{"REBAR_OFFLINE","1"},{"ERL_FLAGS","+S 2:2"},
                          {"REBAR_BASE_DIR",Build},
                          {"ERL_AFLAGS",false},{"ERL_ZFLAGS",false},{"EUNIT",false}]}),
                ?assert(filelib:is_dir(Build)),
                Result
            end,
            Args = erm_work_verify:application_args(binary_to_list(Root),"ecai"),
            {0,Passed} = Run(Args),
            ?assert(erm_work_verify:eunit_passed(Passed)),
            ?assertNotEqual(nomatch,binary:match(Passed,<<"3 tests, 0 failures">>)),
            {1,Full} = Run(erm_work_verify:rebar_args("eunit",[])),
            ?assertNotEqual(nomatch,binary:match(Full,<<"unrelated_failure">>)),
            Test("ecai/test","independent_tests","error(scoped_failure)"),
            {1,Failed} = Run(Args),
            ?assertNotEqual(nomatch,binary:match(Failed,<<"scoped_failure">>)),
            ?assertEqual(nomatch,binary:match(Failed,<<"unrelated_failure">>))
        end) end}
    end.

write(Root,Path,Bytes) ->
    File = join(Root,Path),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File,Bytes).

locate_build_test() ->
    with_repo(fun(Root, _) ->
        App = join(Root, <<"apps/ecai">>),
        Builder = join(App, <<"scripts/build_locate.escript">>),
        Target = join(App, <<"priv/locate/elocate">>),
        Plan = fun(Profile, Filter) -> erm_work_verify:locate_build(App, Profile, Filter) end,
        ?assertEqual(none, Plan("eunit", [])),
        ok = filelib:ensure_dir(Builder),
        ok = file:write_file(Builder, <<"fixture">>),
        ?assertEqual({Builder, Target}, Plan("eunit", [])),
        ?assertEqual({Builder, Target}, Plan("eunit", ["application","ecai"])),
        ?assertEqual(none, Plan("eunit", ["application","erm"])),
        ?assertEqual({Builder, Target}, Plan("eunit", ["other_tests,ecai_locate_identity_tests"])),
        ?assertEqual(none, Plan("eunit", ["erm_codex_session_tests"])),
        ?assertEqual(none, Plan("compile", [])),
        ok = filelib:ensure_dir(Target),
        ok = file:write_file(Target, <<"existing">>),
        ?assertEqual(none, Plan("eunit", [])),
        ok = file:delete(Target),
        ok = file:make_symlink("absent", Target),
        ?assertEqual(none, Plan("eunit", []))
    end).

scoped_eunit_summary_test() ->
    lists:foreach(fun(Output) -> ?assert(erm_work_verify:eunit_passed(Output)) end,
        [<<27,"[0;32m21 tests, 0 failures\n",27,"[0m">>, <<"1 tests, 0 failures\r\n">>,
         <<"  Test passed.\n">>, <<"  2 tests passed.\n">>, <<"  All 21 tests passed.\n">>]),
    lists:foreach(fun(Output) -> ?assertNot(erm_work_verify:eunit_passed(Output)) end,
        [<<>>, <<"0 tests">>, <<"0 tests, 0 failures">>, <<"There were no tests to run.">>,
         <<"2 tests, 0 failures, 1 cancelled">>, <<"21 tests, 1 failures">>,
         <<"1 tests, 0 failures\n===> Performing EUnit tests...\n0 tests\n">>]).

live_output_test() ->
    with_repo(fun(Root, _) ->
        Path = join(Root, <<"live.log">>),
        {ok, Log} = file:open(Path,[raw,binary,write,exclusive]),
        Write = fun(B,Offset) -> erm_work_verify:diagnostic(Log,B,Offset) end,
        Opts = #{cwd=>Root,on_data=>Write,max=>128,timeout=>3500},
        %% The child exits successfully only if its first line is already
        %% on disk while the parent's command is still running.
        Eval = "io:put_chars(\"start\\n\"),"
               "F=fun Wait(0) -> halt(2); Wait(N) -> "
               "case file:read_file(\"live.log\") of {ok,<<\"start\",10>>} -> ok; "
               "_ -> timer:sleep(10),Wait(N-1) end end,F(150),"
               "io:put_chars([27,\"ok\\n\"]),halt().",
        try
            ?assertEqual({0,<<>>},erm_work_os:run(os:find_executable("erl"),
                ["+S","1:1","-noshell","-eval",Eval],Opts)),
            ?assertEqual({ok,<<"start\n?ok\n">>},file:read_file(Path)),
            ?assertThrow({work_error,_},erm_work_os:run(os:find_executable("cat"),
                [Path],Opts#{max:=2}))
        after file:close(Log) end
    end).

live_diagnostic_cap_test() ->
    with_repo(fun(Root, _) ->
        Path = join(Root, <<"capped.log">>),
        {ok, Log} = file:open(Path,[raw,binary,write,exclusive]),
        Limit = 1 bsl 20,
        try
            ok = erm_work_verify:diagnostic(Log,<<"a">>,Limit-1),
            ok = erm_work_verify:diagnostic(Log,<<"b">>,Limit),
            ok = erm_work_verify:diagnostic(Log,<<"c">>,Limit+1)
        after file:close(Log) end,
        ?assertEqual({ok,<<"a\n[diagnostics truncated]\n">>},file:read_file(Path))
    end).

checkout_hook_test() ->
    with_repo(fun(Root, _) ->
        Cache = join(Root, <<"sources">>),
        App = join(Cache, <<"aebytecode">>),
        Src = <<"src/aeb_fate_generate_ops.erl">>,
        ok = filelib:ensure_dir(join(App, Src)),
        ok = file:write_file(join(App, Src),
            <<"-module(aeb_fate_generate_ops).\n-export([run/0]).\nrun() -> ok.\n">>),
        ok = filelib:ensure_path(join(Cache, <<"other/ebin">>)),
        ok = file:write_file(join(Cache, <<"other/ebin/other.app">>), <<"fixture">>),
        ok = file:write_file(join(Cache, <<"README">>), <<"fixture">>),
        Digest = erm_work_deps:fingerprint(Cache),
        Compile = fun(Dir) ->
            erm_work_os:run(os:find_executable("erlc"),
                ["+debug_info", "-o", "ebin/", Src], #{cwd => Dir, timeout => 10000})
        end,
        %% A plain source copy reproduces the pre-compile hook failure.
        Plain = join(Root, <<"plain">>),
        ok = erm_work_deps:copy_sources(Cache, Plain),
        {Before, _} = Compile(join(Plain, <<"aebytecode">>)),
        ?assertNotEqual(0, Before),
        ok = erm_work_verify:ensure_ebins(Plain),
        ?assertEqual({0, <<>>}, Compile(join(Plain, <<"aebytecode">>))),
        %% Exercise the same staging function as the standalone worker.
        Out = join(Root, <<"build/_checkouts">>),
        ok = erm_work_verify:stage_checkouts(Cache, Out),
        Copy = join(Out, <<"aebytecode">>),
        ?assertEqual({ok, []}, file:list_dir(join(Copy, <<"ebin">>))),
        ?assertEqual({0, <<>>}, Compile(Copy)),
        ok = erm_work_verify:ensure_ebins(Out),
        ?assert(filelib:is_regular(join(Copy, <<"ebin/aeb_fate_generate_ops.beam">>))),
        ?assertNot(filelib:is_dir(join(Copy, <<"src/ebin">>))),
        ?assertEqual({ok, <<"fixture">>}, file:read_file(join(Out, <<"other/ebin/other.app">>))),
        ?assertNot(filelib:is_dir(join(App, <<"ebin">>))),
        ?assertEqual(Digest, erm_work_deps:fingerprint(Cache))
    end).

checkout_link_test() ->
    with_repo(fun(Root, _) ->
        Cache = join(Root, <<"sources">>),
        ok = filelib:ensure_path(join(Cache, <<"dep">>)),
        ok = file:make_symlink(Root, join(Cache, <<"dep/ebin">>)),
        ?assertException(error, _, erm_work_verify:stage_checkouts(Cache, join(Root, <<"out">>))),
        ?assertException(error, _, erm_work_verify:ensure_ebins(Cache))
    end).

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

ca_mount_test() ->
    with_repo(fun(Root, _) ->
        Empty = join(Root, "empty"),
        ok = file:write_file(Empty, <<>>),
        Missing = join(Root, "missing"),
        Link = join(Root, "cert.pem"),
        ok = file:make_symlink("sample", Link),
        Invalid = [Missing, Root, Empty],
        ?assertEqual([], erm_work_verify:ca_mount(Invalid)),
        Target = "/etc/ssl/certs/ca-certificates.crt",
        ?assertEqual(["--ro-bind", join(Root, "sample"), Target,
                      "--setenv", "SSL_CERT_FILE", Target],
                     erm_work_verify:ca_mount(Invalid ++ [Link, join(Root, "sample")]))
    end).

read_only_binds(["--ro-bind", From, To | Rest]) -> [{From, To} | read_only_binds(Rest)];
read_only_binds([_ | Rest]) -> read_only_binds(Rest);
read_only_binds([]) -> [].

sandbox_accounts_test() ->
    {Root, RootGroup} = erm_work_verify:sandbox_accounts(0, 0),
    ?assertEqual(<<"root:x:0:0:root:/root:/bin/false\n">>, Root),
    ?assertEqual(<<"root:x:0:\n">>, RootGroup),
    ?assertEqual({<<Root/binary,"builder:x:1001:2002:builder:/home/builder:/bin/false\n">>,
                  <<RootGroup/binary,"builder:x:2002:\n">>},
                 erm_work_verify:sandbox_accounts(1001, 2002)).

isolation_test() ->
    Args = erm_work_verify:sandbox(<<"/snapshot">>, <<"/private/beam">>, <<"/deps">>),
    lists:foreach(fun(Arg) -> ?assert(lists:member(Arg, Args)) end,
                  ["--unshare-all", "--disable-userns", "--clearenv", "--die-with-parent",
                   "--hostname", "localhost", "/tmp/xkb", "/var/lib/xkb",
                   "REBAR_OFFLINE", "ERM_NATIVE_VOICE", "2147483648", "/dependencies"]),
    lists:foreach(fun(Arg) -> ?assertNot(lists:member(Arg, Args)) end,
                  ["--share-net", "--bind", "--dev-bind"]),
    Target = "/etc/ssl/certs/ca-certificates.crt",
    Sources = [Target, "/etc/ca-certificates/extracted/tls-ca-bundle.pem",
               "/etc/ssl/cert.pem", "/etc/pki/tls/certs/ca-bundle.crt",
               "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem"],
    Trust = erm_work_verify:ca_mount(Sources),
    ?assert(lists:suffix(Trust ++ ["--"], Args)),
    ?assertEqual([{<<"/snapshot">>, "/input"}, {<<"/private/beam">>, "/erm_work_verify.beam"},
                  {<<"/private/passwd">>, "/etc/passwd"},
                  {<<"/private/group">>, "/etc/group"},
                  {<<"/private/hosts">>, "/etc/hosts"},
                  {<<"/deps">>, "/dependencies"}] ++ read_only_binds(Trust),
                 read_only_binds(Args)),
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
