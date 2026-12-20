%% Exercise the installed argv boundary in a clean, disposable release layout.
-module(erm_work_launcher_tests).
-include_lib("eunit/include/eunit.hrl").

work_launcher_test_() -> {timeout, 30, fun work_launcher/0}.

local_install_test_() -> {timeout, 60, fun local_install/0}.

desktop_merge_modules_test_() -> {timeout, 30, fun desktop_merge_modules/0}.

desktop_merge_modules() ->
    App = filename:dirname(filename:dirname(filename:absname(?FILE))),
    Graph = filename:join(App, "packaging/userspace/erm_pkg_graph/src"),
    Source = filename:join(filename:dirname(App), "ecai/src"),
    %% Standalone desktop includes and umbrella sources must compile to
    %% the same executable code, without needing ECAI services at boot.
    lists:foreach(fun(M) ->
        Name = atom_to_list(M) ++ ".erl",
        Options = [binary, deterministic, report, warnings_as_errors],
        {ok, M, Original} = compile:noenv_file(filename:join(Source, Name), Options),
        {ok, M, Desktop} = compile:noenv_file(filename:join(Graph, Name), Options),
        ?assertEqual(beam_lib:md5(Original), beam_lib:md5(Desktop))
    end, [ecai_semantic_merge, ecai_merge_forms, ecai_merge_clauses, ecai_merge_structured,
          ecai_index_job_codec]).

local_install() ->
    Home = <<"/tmp/erm local ", (erm_work_os:key())/binary>>,
    ok = erm_work_os:mkdir(Home),
    try
        App = filename:dirname(filename:dirname(filename:absname(?FILE))),
        Input = filename:join(App,"packaging/userspace/install-work.escript"),
        Bundle = filename:join(Home,<<"portable.escript">>),
        Exe = filename:join(Home,<<".local/lib/erm-work/bin/erm">>),
        Link = filename:join(Home,<<".local/bin/erm">>),
        %% Installing and checking the local CLI must leave Codex idle,
        %% including when no Codex binary is installed on this host.
        Options = #{cwd=>Home, env=>[{"HOME",Home},{"ERM_CODEX_BIN",filename:join(Home,<<"missing">>)}],
                    timeout=>30000},
        Install = fun(Args) -> erm_work_os:run(os:find_executable("escript"),Args,Options) end,
        {0,_} = Install([Input,"bundle",Bundle]),
        {0,_} = Install([Bundle,"install","--link"]),
        ?assertEqual(Exe,erm_work_os:realpath(Link)),
        {0,Version} = erm_work_os:run(Link,["work","--version"],Options),
        ?assertMatch(<<"ERM Workbench (Erlang/OTP ",_/binary>>,Version),
        ?assertNotEqual(nomatch, binary:match(Version, <<"semantic merge v1">>)),
        ?assertNotEqual(nomatch, binary:match(Version, <<"Codex bridge v1">>)),
        ?assertNotEqual(nomatch, binary:match(Version, <<"ECAI build cache v1">>)),
        {0,Help} = erm_work_os:run(Exe,["work","--help"],Options),
        ?assertNotEqual(nomatch,binary:match(Help,<<"deps [--fetch]">>)),
        ?assertNotEqual(nomatch,binary:match(Help,<<"deps --warm">>)),
        ?assertNotEqual(nomatch,binary:match(Help,<<"watch">>)),
        ?assertNotEqual(nomatch,binary:match(Help,<<"session">>)),
        ?assertNotEqual(nomatch,binary:match(Help,<<"codex ITEM">>)),
        codex_cli(App,Home,Link),
        {0,_} = Install([Bundle,"unlink"]),
        ?assertEqual({error,enoent},file:read_link_info(Link)),
        ok = file:write_file(Link,<<"keep">>,[exclusive]),
        {0,_} = Install([Bundle,"install","--link"]),
        ?assertEqual({ok,<<"keep">>},file:read_file(Link)),
        {1,_} = Install([Bundle,"unlink"]),
        ?assertEqual({ok,<<"keep">>},file:read_file(Link))
    after file:del_dir_r(Home) end.

%% Use only the installed BEAMs for a turn and a later status request. This
%% catches missing archive dependencies that a source-tree VM can conceal.
codex_cli(App,Home,Link) ->
    Fixture = filename:join(App,"test/codex_isolated/fake-codex.escript"),
    FakeHome = filename:join(Home,<<"codex fixture">>),
    ok = erm_work_os:mkdir(FakeHome),
    ok = file:write_file(filename:join(FakeHome,<<"erm-test-fixture">>),<<>>),
    Repo = filename:join(Home,<<"checkout">>),
    Example = filename:join(Repo,<<"apps/erm/example">>),
    ok = filelib:ensure_dir(Example),
    ok = file:write_file(Example,<<"before\n">>),
    Git = fun(Args) -> erm_work_git:git(Repo,Args) end,
    Git(["init","-q","-b","main"]),
    Git(["config","user.name","Launcher"]),
    Git(["config","user.email","launcher@example.invalid"]),
    Git(["config","commit.gpgsign","false"]),
    Git(["add","apps"]),
    Git(["commit","-qm","base"]),
    Main = Git(["rev-parse","HEAD"]),
    Env = [{"HOME",Home},{"XDG_STATE_HOME",filename:join(Home,<<"state">>)},
           {"XDG_CONFIG_HOME",filename:join(Home,<<"config">>)},
           {"ERM_WORK_MODEL",false},{"ERM_WORK_ECAI",false},
           {"ERM_CODEX_BIN",Fixture},{"CODEX_HOME",FakeHome}],
    Work = fun(Args) ->
        {0,Out} = erm_work_os:run(Link,["work"|Args] ++ ["--json"],
                                  #{cwd=>Repo,env=>Env,timeout=>20000}),
        Out
    end,
    Work(["trust"]),
    #{<<"id">>:=Id} = json:decode(Work(["session","Edit the example","--app","erm"])),
    Result = Work(["codex",Id,"--message","fixture-alpha"]),
    ?assertNotEqual(nomatch,binary:match(Result,<<"verification_queued">>)),
    #{<<"verification">>:=[#{<<"id">>:=Id,<<"candidate">>:=C}]} = json:decode(Work(["status"])),
    ?assertEqual(<<"alpha">>,Git(["show",<<C/binary,":apps/erm/example">>])),
    ?assertEqual(Main,Git(["rev-parse","HEAD"])),
    ?assertEqual(<<>>,Git(["status","--porcelain"])).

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
        Git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
             "-c", "commit.gpgSign=false", "commit", "-qm", "base"]),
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
