-module(erm_work_deps_tests).
-include_lib("eunit/include/eunit.hrl").
-import(filename, [join/2]).

with_dir(Fun) ->
    Root = <<"/tmp/erm deps ", (erm_work_os:key())/binary>>,
    ok = erm_work_os:mkdir(Root),
    try Fun(Root) after file:del_dir_r(Root) end.

override_test() ->
    with_dir(fun(Root) ->
        ?assertThrow({work_error, _}, erm_work_deps:validate(<<"relative">>)),
        ok = file:write_file(join(Root, <<"file">>), <<"source">>),
        ?assertEqual(ok, erm_work_deps:validate(Root)),
        Link = join(Root, <<"link">>),
        ok = file:make_symlink(<<"file">>, Link),
        ?assertThrow({work_error, _}, erm_work_deps:validate(Root)),
        ok = file:delete(Link),
        ok = file:make_dir(join(Root, <<".git">>)),
        ?assertThrow({work_error, _}, erm_work_deps:validate(Root))
    end).

-ifdef(TEST).
optional_dependency_plugins_test() ->
    Warnings = <<"Failed to update package rebar3_lint from repo hexpm\n"
                 "Errors loading plugin {rebar3_lint,\"3.0.1\"}. Run rebar3 with DEBUG=1\n"
                 "===> Errors loading plugin {eqc_rebar,{git,\"https://example.org/eqc\",\n"
                 "                                      {branch,\"master\"}}}.\n"
                 "===> Errors loading plugin rebar3_hex.\n">>,
    ?assert(erm_work_deps:resolution_ok(0, <<"All up to date\n">>)),
    ?assertNot(erm_work_deps:resolution_ok(0, Warnings)),
    ?assertNot(erm_work_deps:resolution_ok(0, <<Warnings/binary, "Verifying dependencies...\n">>)),
    lists:foreach(fun(Prefix) ->
        Log = <<Prefix/binary, Warnings/binary>>,
        ?assert(erm_work_deps:resolution_ok(0, Log)),
        ?assertNot(erm_work_deps:resolution_ok(1, Log))
    end, [<<"Verifying dependencies...\n">>, <<"===> Verifying dependencies...\r\n">>]).

required_dependency_failures_test() ->
    Before = <<"===> Verifying dependencies...\n===> Errors loading plugin coveralls.\n">>,
    lists:foreach(fun(Error) ->
        ?assertNot(erm_work_deps:resolution_ok(0, Error)),
        ?assertNot(erm_work_deps:resolution_ok(0, <<Before/binary, Error/binary>>))
    end, [<<"===> Errors loading plugin erlfmt. Run rebar3 with DEBUG=1">>,
          <<"Errors loading plugin {pc,\"1.15.0\"}.">>,
          <<"===> Errors loading plugin {rebar3_pkg,\n  {git,\"https://example.org/pkg\"}}.">>,
          <<"Failed to update package meck from repo hexpm">>,
          <<"===> Failed to update package ct_helper from repo hexpm">>,
          <<"Package not found in any repo: meck 1.0.0">>,
          <<"Errors loading plugin rebar3_hex_extra.">>]).

linked_worktree_cache_test() ->
    with_dir(fun(Root) ->
        Repo = join(Root, <<"main">>),
        Link = join(Root, <<"linked">>),
        ok = erm_work_os:mkdir(Repo),
        Git = fun(Args) -> erm_work_git:git(Repo, Args) end,
        Git(["init", "-q", "-b", "main"]),
        Commit = fun() ->
            Git(["add", "rebar.config", "rebar.lock"]),
            Git(["-c", "user.name=Test", "-c", "user.email=test@example.org",
                 "-c", "commit.gpgSign=false", "commit", "-qm", "fixture"]),
            Git(["rev-parse", "HEAD"])
        end,
        write(join(Repo, <<"rebar.config">>), <<"config">>),
        Lock = join(Repo, <<"rebar.lock">>),
        write(Lock, <<"lock">>),
        Base = Commit(),
        Git(["worktree", "add", "--quiet", "--detach", Link, Base]),
        Inputs = erm_work_deps:inputs(Repo, Base),
        Key = erm_work_deps:cache(Repo, Inputs),
        ?assertEqual(Key, erm_work_deps:cache(Link, erm_work_deps:inputs(Link, Base))),
        write(Lock, <<"changed lock">>),
        ?assertEqual(Inputs, erm_work_deps:inputs(Repo, Base)),
        ?assertNotEqual(Key, erm_work_deps:cache(Repo, erm_work_deps:inputs(Repo, Commit())))
    end).

network_only_during_explicit_preparation_test() ->
    Dir = <<"/tmp/private seed">>,
    Online = erm_work_deps:sandbox(Dir, true),
    Offline = erm_work_deps:sandbox(Dir, false),
    ?assert(lists:member("--share-net", Online)),
    ?assertNot(lists:member("--share-net", Offline)),
    ?assert(lists:member("REBAR_OFFLINE", Offline)),
    lists:foreach(fun(Args) ->
        ?assert(lists:member("--unshare-all", Args)),
        ?assert(lists:member("--clearenv", Args)),
        ?assert(lists:member("--disable-userns", Args)),
        ?assert(lists:member("ERM_NATIVE_VOICE", Args)),
        ?assert(lists:suffix(["--", "/usr/bin/rebar3", "as", "test", "get-deps"], Args))
    end, [Online, Offline]).

write(Path, Data) ->
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, Data).

app(Root, Folder, Package, Name, Version) ->
    Dir = filename:join([Root, <<"_build">>, Folder, Package]),
    write(join(Dir, <<"src/", Name/binary, ".app.src">>),
          [<<"{application,">>, Name, <<",[{vsn,\"">>, Version, <<"\"}]}.\n">>]),
    Dir.

sources_test() ->
    with_dir(fun(Root) ->
        Base = join(Root, <<"cache">>),
        Tmp = join(Base, <<"stage">>),
        Target = join(Tmp, <<"bundle/sources">>),
        ok = erm_work_os:mkdir(Base),
        ok = erm_work_os:mkdir(Target),
        Plugins = <<"default/plugins">>,
        [app(Root, Plugins, N, N, <<"1">>) || N <- [<<"pc">>, <<"rebar3_pkg">>, <<"erlfmt">>]],
        Test = <<"test/lib">>,
        Meck = app(Root, Test, <<"meck">>, <<"meck">>, <<"1.0.0">>),
        Ct = app(Root, Test, <<"ct_helper">>, <<"ct_helper">>, <<"1">>),
        ok = file:make_dir(join(Ct, <<"ebin">>)),
        ok = file:rename(join(Ct, <<"src/ct_helper.app.src">>), join(Ct, <<"ebin/ct_helper.app">>)),
        app(Root, Test, <<"aws_erlang">>, <<"aws">>, <<"1.3.2">>),
        app(Root, Test, <<"local">>, <<"local">>, <<"1">>),
        Dep = app(Root, Test, <<"dep">>, <<"dep">>, <<"1">>),
        Sha = <<"6bd6f82c70d800950ea1a2c70c364a4181ff5291">>,
        write(join(Dep, <<".git/HEAD">>), <<"ref: refs/heads/main\n">>),
        write(join(Dep, <<".git/refs/heads/main">>), [Sha, <<"\n">>]),
        Lock = <<"{<<\"aws\">>,{pkg,<<\"aws_erlang\">>,<<\"1.3.2\">>},0},\n"
                 "{<<\"dep\">>,{git,\"https://example.invalid/dep\",{ref,\"", Sha/binary, "\"}},0}">>,
        write(join(Meck, <<".env">>), <<"secret">>),
        write(join(Meck, <<"credentials">>), <<"secret">>),
        write(join(Meck, <<"private">>), <<"-----BEGIN RSA PRIVATE KEY-----">>),
        ok = file:make_symlink(Root, join(Meck, <<"link">>)),
        Found = erm_work_deps:collect(Root, Target, Lock, [<<"local">>]),
        ?assertEqual(7, map_size(Found)),
        ?assertEqual(<<"1.3.2">>, maps:get(<<"aws">>, Found)),
        ?assertEqual(Sha, maps:get(<<"dep">>, Found)),
        ?assertEqual({ok, ["src"]}, file:list_dir(join(Target, <<"meck">>))),
        ?assert(filelib:is_regular(join(Target, <<"ct_helper/src/ct_helper.app.src">>))),
        Copy = join(Tmp, <<"copy">>),
        ok = erm_work_deps:copy_sources(Target, Copy),
        ?assertEqual(erm_work_deps:fingerprint(Target), erm_work_deps:fingerprint(Copy)),
        #{<<"sources">> := Sources} = erm_work_deps:publish(Base, Tmp, Sha, Found),
        ?assertEqual(Sources, erm_work_deps:selected(Base)),
        ok = file:delete(join(Dep, <<".git/HEAD">>)),
        ok = erm_work_os:mkdir(Target),
        ?assertThrow({work_error, _}, erm_work_deps:collect(Root, Target, Lock, [])),
        ?assertEqual(Sources, erm_work_deps:selected(Base)),
        ok = file:del_dir_r(Target),
        ok = erm_work_os:mkdir(Target),
        app(Root, Test, <<"meck">>, <<"meck">>, <<"1.1.0">>),
        ?assertThrow({work_error, _}, erm_work_deps:collect(Root, Target, <<>>, [])),
        write(join(Sources, <<"meck/src/meck.app.src">>), <<"corrupted">>),
        ?assertThrow({work_error, _}, erm_work_deps:selected(Base))
    end).
-endif.
