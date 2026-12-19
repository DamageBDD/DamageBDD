-module(erm_work_trust_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

with_registry(Fun) ->
    Old = os:getenv("XDG_STATE_HOME"),
    Root = filename:join(<<"/tmp">>, <<"erm-trust-", (erm_work_os:key())/binary>>),
    ok = erm_work_os:mkdir(Root),
    true = os:putenv("XDG_STATE_HOME", binary_to_list(Root)),
    try Fun(Root, filename:join(Root, <<"erm/workbench/trusted.json">>))
    after
        case Old of false -> os:unsetenv("XDG_STATE_HOME"); _ -> os:putenv("XDG_STATE_HOME", Old) end,
        file:del_dir_r(Root)
    end.

repo(Root, Name, Branch) ->
    Dir = filename:join(Root, Name),
    ok = erm_work_os:mkdir(Dir),
    erm_work_git:git(Dir, ["init", "-q", "-b", Branch]),
    erm_work_git:git(Dir, ["-c", "user.name=Test", "-c", "user.email=test@example.org",
                           "-c", "commit.gpgSign=false", "commit", "-qm", "fixture", "--allow-empty"]),
    Dir.

recent_checkout_test() ->
    with_registry(fun(Root, File) ->
        Repo = repo(Root, <<"One '$(test)">>, "main"),
        Other = repo(Root, <<"Two">>, "main"),
        Alias = filename:join(Root, <<"alias">>),
        ok = file:make_symlink(Repo, Alias),
        ?assertEqual([], erm_work_trust:list_repos()),
        #{<<"path">> := Repo} = A = erm_work_trust:remember(Alias),
        B = erm_work_trust:remember(Other),
        {ok, #file_info{mode = Mode}} = file:read_file_info(File),
        ?assertEqual(8#600, Mode band 8#777),
        {ok, #file_info{mode = DMode}} = file:read_file_info(filename:dirname(File)),
        ?assertEqual(8#700, DMode band 8#777),
        ?assertEqual([B, A], erm_work_trust:list_repos()),
        erm_work_git:git(Repo, ["switch", "-qc", "other"]),
        ?assertEqual(Repo, erm_work_trust:validate(Repo)),
        ?assertEqual([A, B], erm_work_trust:list_repos()),
        ?assertThrow({work_error, _}, erm_work_trust:validate(Root)),
        ?assertThrow({work_error, _}, erm_work_trust:validate(Alias)),
        Replacement = filename:join(Root, <<"replacement">>),
        ok = file:rename(Repo, Replacement),
        ?assertMatch([#{<<"available">> := false}, _], erm_work_trust:list_repos()),
        ok = file:make_symlink(Replacement, Repo),
        ?assertThrow({work_error, _}, erm_work_trust:validate(Repo)),
        ok = file:delete(Repo),
        Repo = repo(Root, <<"One '$(test)">>, "main"),
        ?assertThrow({work_error, _}, erm_work_trust:validate(Repo)),
        ok = erm_work_trust:forget(Repo),
        ?assertEqual([B], erm_work_trust:list_repos()),
        ?assert(filelib:is_dir(Repo))
    end).

observed_repos_test() ->
    with_registry(fun(Root, Registry) ->
        Dir = filename:dirname(Registry),
        Repo = repo(Root, <<"source">>, "main"),
        ?assertEqual([], erm_work_trust:observed_repos()),
        ?assertThrow({work_error, _}, erm_work_trust:observe(Repo)),
        ?assertEqual({error, enoent}, file:read_link_info(Dir)),
        Linked = filename:join(Root, <<"linked">>),
        erm_work_git:git(Repo, ["worktree", "add", "-qb", "linked", Linked]),
        Other = repo(Root, <<"other">>, "main"),
        Common = filename:join(Repo, <<".git">>),
        lists:foreach(fun erm_work_trust:remember/1, [Repo, Other, Linked]),
        {ok, Before} = file:read_file(Registry),
        %% A reader must work even if another process holds the writer lock.
        erm_work_os:lock(filename:join(Dir, <<"trusted.lock">>), fun() ->
            ?assertEqual(Common, erm_work_trust:observe(Repo)),
            ?assertEqual(Common, erm_work_trust:observe(Linked)),
            ?assertEqual([{Linked, Common}, {Other, filename:join(Other, <<".git">>)},
                          {Repo, Common}], erm_work_trust:observed_repos()),
            ok = file:rename(Other, filename:join(Root, <<"moved">>)),
            ?assertEqual([{Linked, Common}, {Repo, Common}], erm_work_trust:observed_repos()),
            Other = repo(Root, <<"other">>, "main"),
            ?assertThrow({work_error, _}, erm_work_trust:observe(Other)),
            ?assertEqual([{Linked, Common}, {Repo, Common}], erm_work_trust:observed_repos())
        end),
        ?assertEqual({ok, Before}, file:read_file(Registry)),
        ?assertEqual({error, enoent}, file:read_link_info(filename:join(Common, <<"erm-work">>)))
    end).

linked_checkout_test() ->
    with_registry(fun(Root, _) ->
        Repo = repo(Root, <<"source">>, "main"),
        Linked = filename:join(Root, <<"linked">>),
        Third = filename:join(Root, <<"third">>),
        erm_work_git:git(Repo, ["worktree", "add", "-qb", "linked", Linked]),
        erm_work_git:git(Repo, ["worktree", "add", "-qb", "third", Third]),
        erm_work_trust:remember(Linked),
        ?assertEqual(Linked, erm_work_trust:validate(Linked)),
        Marker = filename:join(Linked, <<".git">>),
        {ok, Original} = file:read_file(Marker),
        {ok, Wrong} = file:read_file(filename:join(Third, <<".git">>)),
        ok = file:write_file(Marker, Wrong),
        ?assertThrow({work_error, _}, erm_work_trust:validate(Linked)),
        ok = file:write_file(Marker, Original),
        ?assertEqual(Linked, erm_work_trust:validate(Linked)),
        <<"gitdir: ", Dir/binary>> = string:trim(Original),
        Other = repo(Root, <<"other">>, "main"),
        ok = file:write_file(filename:join(Dir, <<"commondir">>), filename:join(Other, <<".git">>)),
        ?assertThrow({work_error, _}, erm_work_trust:validate(Linked))
    end).

bad_registry_test() ->
    with_registry(fun(Root, File) ->
        ?assertThrow({work_error, _}, erm_work_trust:remember(<<"relative">>)),
        ?assertThrow({work_error, _}, erm_work_trust:remember(repo(Root, <<"dev">>, "develop"))),
        Repo = repo(Root, <<"source">>, "main"),
        erm_work_trust:remember(Repo),
        ok = file:write_file(File, <<"invalid">>),
        ?assertThrow({work_error, <<"Invalid Workbench", _/binary>>}, erm_work_trust:remember(Repo)),
        ?assertEqual({ok, <<"invalid">>}, file:read_file(File)),
        ok = file:change_mode(File, 8#644),
        ?assertThrow({work_error, _}, erm_work_trust:list_repos()),
        ok = file:delete(File),
        ok = file:make_symlink(filename:join(Repo, <<".git/HEAD">>), File),
        ?assertThrow({work_error, _}, erm_work_trust:list_repos())
    end).

concurrent_registry_test() ->
    with_registry(fun(Root, _) ->
        Repos = [repo(Root, N, "main") || N <- [<<"A">>, <<"B">>]],
        Jobs = [spawn_monitor(fun() -> erm_work_trust:remember(P) end) || P <- Repos ++ Repos],
        lists:foreach(fun({Pid, Ref}) ->
            receive {'DOWN', Ref, process, Pid, Why} -> ?assertEqual(normal, Why)
            after 3000 -> error(timeout) end
        end, Jobs),
        ?assertEqual(Repos, lists:sort([P || #{<<"path">> := P} <- erm_work_trust:list_repos()]))
    end).
