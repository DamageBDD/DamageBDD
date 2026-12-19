-module(erm_work_git_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-import(erm_work_git, [git/2, oid/2, archive/3, prepare/5, merge_candidate/5, merge_status/2]).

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

merge_evidence_test() ->
    fixture(fun(Root, Repo, #{<<"base">> := Base, <<"scope">> := Scope} = Manifest) ->
        {Full, _, _} = archive(Repo, filename:join(Root, <<"archive">>), Manifest),
        Patch = reply(<<"apps/erm/example">>),
        {Candidate, _} = prepare(Repo, Root, Full, Patch, <<"candidate">>),
        {Replacement, _} = prepare(Repo, Root, Full, Patch, <<"another submission">>),
        Merge = merge_candidate(Repo, Base, Candidate, Scope, <<"integration">>),
        Pending = #{<<"base">> => Base, <<"state">> => <<"queued">>,
                    <<"candidate">> => Candidate, <<"preview">> => Merge},
        Attempt = Pending#{<<"integration">> => Merge},
        Landed = Attempt#{<<"state">> := <<"pending_learning">>},
        %% Neither a checked-out proposal nor an unverified integration is on main.
        git(Repo, ["switch", "-qc", "erm/work", Candidate]),
        Store = fun() -> #{repo => Repo, main => oid(Repo, <<"refs/heads/main">>)} end,
        ?assertEqual(unmerged, merge_status(Store(), Pending)),
        ?assertEqual(unmerged, merge_status(Store(), Attempt)),
        ?assertEqual(missing, merge_status(Store(), Landed)),
        git(Repo, ["switch", "-q", "main"]),
        git(Repo, ["merge", "--ff-only", Merge]),
        ?assertEqual({merged, Merge}, merge_status(Store(), Attempt#{<<"state">> := <<"integrating">>})),
        git(Repo, ["commit", "--allow-empty", "-qm", "later work"]),
        git(Repo, ["branch", "-f", "erm/work", Replacement]),
        ok = file:write_file(filename:join(Repo, <<"unrelated">>), <<"preserve">>),
        git(Repo, ["add", "unrelated"]),
        Before = {oid(Repo, <<"HEAD">>), git(Repo, ["write-tree"])},
        lists:foreach(fun(State) ->
            ?assertEqual({merged, Merge}, merge_status(Store(), Landed#{<<"state">> := State}))
        end, [<<"pending_learning">>, <<"pending_deployment">>, <<"completed">>, <<"retired">>]),
        ?assertEqual({candidate_on_main, Candidate}, merge_status(Store(), Pending)),
        ?assertEqual(unmerged, merge_status(Store(), Pending#{<<"candidate">> := Replacement})),
        ?assertEqual(unknown, merge_status(Store(), Landed#{<<"candidate">> := Replacement})),
        ?assertEqual(unmerged, merge_status(Store(), Pending#{<<"candidate">> := Base})),
        ?assertEqual(unmerged, merge_status(Store(), Pending#{<<"state">> := <<"exported">>})),
        ?assertEqual(unknown, merge_status(Store(), Landed#{<<"integration">> := null})),
        lists:foreach(fun(Bad) ->
            ?assertEqual(unknown, merge_status(Store(), Pending#{<<"candidate">> := Bad}))
        end, [<<"HEAD">>, <<"--help">>, binary:copy(<<"f">>, byte_size(Base))]),
        ?assertEqual(Before, {oid(Repo, <<"HEAD">>), git(Repo, ["write-tree"])})
    end).

semantic_merge_evidence_test() ->
    fixture(fun(_, Repo, #{<<"scope">> := Scope}) ->
        Path = filename:join(Repo, <<"apps/erm/menu.erl">>),
        Commit = fun(Clause) ->
            ok = file:write_file(Path, ["-module(menu).\n-export([show/1]).\n",
                                        "show(old) -> ok;\n", Clause, "show(_) -> missing.\n"]),
            git(Repo, ["add", Path]),
            git(Repo, ["commit", "-qm", "menu"]),
            oid(Repo, <<"HEAD">>)
        end,
        Base = Commit([]),
        git(Repo, ["switch", "-qc", "erm/menu"]),
        Candidate = Commit("show(wallet) -> ok;\n"),
        git(Repo, ["switch", "-q", "main"]),
        Main = Commit("show(billing) -> ok;\n"),
        Merge = merge_candidate(Repo, Main, Candidate, Scope, <<"semantic integration">>),
        git(Repo, ["merge", "--ff-only", Merge]),
        Item = #{<<"state">> => <<"pending_learning">>, <<"base">> => Base,
                 <<"candidate">> => Candidate, <<"integration">> => Merge},
        ?assertEqual({merged, Merge}, merge_status(#{repo => Repo, main => oid(Repo, <<"HEAD">>)}, Item))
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
