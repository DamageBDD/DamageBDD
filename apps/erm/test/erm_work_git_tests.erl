-module(erm_work_git_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-import(erm_work_git, [git/2, oid/2, archive/3, prepare/5, merge_candidate/5]).

fixture(Fun) ->
    Root = <<"/tmp/erm git ", (erm_work_os:key())/binary>>,
    ok = file:make_dir(Root),
    try
        Repo = filename:join(Root, <<"project A">>),
        ok = file:make_dir(Repo),
        git(Repo, ["init", "-qb", "main"]),
        git(Repo, ["config", "user.name", "Workbench Test"]),
        git(Repo, ["config", "user.email", "test@example.invalid"]),
        git(Repo, ["config", "--local", "commit.gpgSign", "false"]),
        App = filename:join(Repo, <<"apps/erm">>),
        ok = filelib:ensure_dir(filename:join(App, <<"example">>)),
        lists:foreach(fun({Name, Content}) ->
            ok = file:write_file(filename:join(App, Name), Content)
        end, [{"example", <<"before\n">>}, {"script", <<"run\n">>}, {"empty", <<>>},
              {"asset", asset()}, {"other", <<"-----BEGIN PRIVATE KEY-----">>},
              {"private.key", <<"key">>}, {".ENV.stage", <<"env">>},
              {".gitattributes", <<"example export-ignore\n">>}]),
        ok = file:change_mode(filename:join(App, <<"script">>), 8#755),
        ok = file:make_symlink("example", filename:join(App, <<"link">>)),
        ok = file:write_file(filename:join(Repo, <<"outside">>), <<"before\n">>),
        git(Repo, ["add", "-f", "."]),
        git(Repo, ["commit", "-qm", "initial"]),
        Manifest = #{<<"schema">> => 1, <<"intent">> => <<"Change example">>,
                     <<"token">> => erm_work_os:key(), <<"base">> => oid(Repo, <<"HEAD">>),
                     <<"scope">> => <<"apps/erm">>},
        Fun(Root, Repo, Manifest)
    after
        file:del_dir_r(Root)
    end.

asset() -> binary:copy(<<255,0,7,10>>, 100000).

reply(Path) ->
    iolist_to_binary(["diff --git a/", Path, " b/", Path, "\n--- a/", Path,
                      "\n+++ b/", Path, "\n@@ -1 +1 @@\n-before\n+after\n"]).

worktrees_test() ->
    fixture(fun(Root, Repo, #{<<"base">> := Head}) ->
        Managed = filename:join(Root, <<"managed path">>),
        git(Repo, ["worktree", "add", "-qb", "erm/work", Managed, Head]),
        ?assertEqual(#{Repo => <<"main">>, Managed => <<"erm/work">>}, erm_work_git:worktrees(Repo)),
        ?assertEqual(ok, erm_work_git:clean(Repo, Managed, <<"erm/work">>, Head)),
        ?assertThrow({work_error, <<"Wrong branch">>}, erm_work_git:clean(Repo, Managed, <<"main">>, Head)),
        ?assertThrow({work_error, _}, erm_work_git:clean(Repo, Managed, <<"erm/work">>, <<>>)),
        Dir = git(Managed, ["rev-parse", "--absolute-git-dir"]),
        Marker = filename:join(Dir, <<"index.lock">>),
        ok = file:write_file(Marker, <<>>),
        ?assertThrow({work_error, _}, erm_work_git:clean(Repo, Managed, <<"erm/work">>, Head)),
        ok = file:delete(Marker),
        ok = file:write_file(filename:join(Managed, <<"local">>), <<"keep">>),
        ?assertThrow({work_error, _}, erm_work_git:clean(Repo, Managed, <<"erm/work">>, Head))
    end).

archive_test() ->
    fixture(fun(Root, Repo, Manifest) ->
        Dest = filename:join(Root, <<"snapshot.tar.gz">>),
        ok = file:write_file(filename:join(Repo, <<"apps/erm/example">>), <<"local edit">>),
        {Full, 4, 5} = archive(Repo, Dest, Manifest),
        {ok, #file_info{mode = Mode}} = file:read_file_info(Dest),
        ?assertEqual(8#600, Mode band 8#777),
        {ok, Rows} = erl_tar:extract(Dest, [memory, compressed]),
        Entries = maps:from_list(Rows),
        ?assertEqual(6, map_size(Entries)),
        ?assertEqual(asset(), maps:get("apps/erm/asset", Entries)),
        ?assertEqual(<<"before\n">>, maps:get("apps/erm/example", Entries)),
        ?assertEqual(<<>>, maps:get("apps/erm/empty", Entries)),
        ?assertEqual(Full, json:decode(maps:get("ERM-WORKITEM.json", Entries))),
        ?assertNotEqual(nomatch, binary:match(maps:get("REQUEST.md", Entries), maps:get(<<"token">>, Manifest))),
        {ok, Table} = erl_tar:table(Dest, [compressed, verbose]),
        {_, regular, _, _, ScriptMode, _, _} = lists:keyfind("apps/erm/script", 1, Table),
        ?assertEqual(8#755, ScriptMode band 8#777),
        ?assertThrow({work_error, _}, archive(Repo, Dest, Manifest)),
        ?assertThrow({work_error, _}, erm_work_git:with_blobs(Repo, fun(Read) -> Read(<<"HEAD\n">>) end)),
        ?assertThrow({work_error, _}, erm_work_git:with_blobs(Repo, fun(Read) -> Read(binary:copy(<<"1">>, 40)) end))
    end).

temporary_index_and_merge_test() ->
    fixture(fun(Root, Repo, #{<<"base">> := Head, <<"scope">> := Scope} = Manifest) ->
        {Full, _, _} = archive(Repo, filename:join(Root, <<"archive">>), Manifest),
        ok = file:write_file(filename:join(Repo, <<"local">>), <<"unrelated">>),
        git(Repo, ["add", "local"]),
        Index = git(Repo, ["write-tree"]),
        Name = <<"apps/erm/example">>,
        {Commit, [Name]} = prepare(Repo, Root, Full, reply(Name), <<"proposed">>),
        ?assertEqual(Index, git(Repo, ["write-tree"])),
        ?assertEqual(Head, oid(Repo, <<"HEAD">>)),
        ?assertEqual(<<"after">>, git(Repo, ["show", <<Commit/binary, ":", Name/binary>>])),
        Merge = merge_candidate(Repo, Head, Commit, Scope, <<"integration">>),
        ?assertEqual(Head, oid(Repo, <<Merge/binary, "^1">>)),
        ?assertEqual(Commit, oid(Repo, <<Merge/binary, "^2">>)),
        ?assertEqual(Head, oid(Repo, <<"HEAD">>)),
        ok = file:write_file(filename:join(Repo, Name), <<"upstream\n">>),
        git(Repo, ["commit", "-qam", "upstream"]),
        Main = oid(Repo, <<"HEAD">>),
        ?assertThrow({work_error, <<"Cannot merge", _/binary>>},
                     merge_candidate(Repo, Main, Commit, Scope, <<"conflict">>)),
        ?assertEqual(Main, oid(Repo, <<"HEAD">>))
    end).

binary_marker_test() ->
    fixture(fun(Root, Repo, Manifest) ->
        {Full, _, _} = archive(Repo, filename:join(Root, <<"archive">>), Manifest),
        File = <<"apps/erm/example">>,
        Text = binary:replace(reply(File), <<"+after">>, <<"+GIT binary patch">>),
        {Commit, [File]} = prepare(Repo, Root, Full, Text, <<"marker in source">>),
        ?assertEqual(<<"GIT binary patch">>,git(Repo, ["show",<<Commit/binary,":",File/binary>>])),
        Binary = <<Text/binary,"GIT binary patch\r\nliteral 8\r\n">>,
        ?assertThrow({work_error, <<"Expected a plain text Git patch">>},
                     prepare(Repo, Root, Full, Binary, <<"binary input">>))
    end).

reject_bad_patch_test() ->
    fixture(fun(Root, Repo, #{<<"base">> := Head} = Manifest) ->
        {Full, _, _} = archive(Repo, filename:join(Root, <<"archive">>), Manifest),
        File = <<"apps/erm/example">>,
        Mode = <<"diff --git a/apps/erm/example b/apps/erm/example\nold mode 100644\nnew mode 100755\n">>,
        lists:foreach(fun(Patch) ->
            ?assertThrow({work_error, _}, prepare(Repo, Root, Full, Patch, <<"bad">>))
        end, [<<>>, reply(<<"outside">>), <<"GIT binary patch">>, Mode, <<(reply(File))/binary, 0>>]),
        ?assertThrow({work_error, <<"Patch edits", _/binary>>},
                     prepare(Repo, Root, Full#{<<"files">> => #{}}, reply(File), <<"bad">>)),
        ?assertEqual(Head, oid(Repo, <<"HEAD">>)),
        ?assertEqual(<<>>, git(Repo, ["status", "--porcelain"]))
    end).
