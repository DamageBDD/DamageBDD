-module(erm_work_conflict_git_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git, [git/2, oid/2, conflict_plan/5, resolve_conflicts/8]).

-define(SCOPE, <<"apps/erm">>).
-define(SCRIPT, <<"apps/erm/test/fake-codex.escript">>).
-define(SOURCE, <<"apps/erm/src/dashboard.erl">>).
-define(DOC, <<"apps/erm/doc/guide.md">>).

review_test_() -> {timeout, 60, fun review/0}.

%% An unchanged candidate header cannot make a concurrent -define edit
%% disappear. A clean suggestion still needs one explicit file review.
attribute_context_test_() -> {timeout,30,fun() ->
    Old = <<"-module(dashboard).\n-define(LIMIT, 5).\n-export([value/0]).\n"
            "value() ->\n    ?LIMIT + 1.\n">>,
    Left = binary:replace(Old,<<"LIMIT, 5">>,<<"LIMIT, 7">>),
    Right = binary:replace(Old,<<"LIMIT + 1">>,<<"LIMIT + 2">>),
    Combined = binary:replace(Left,<<"LIMIT + 1">>,<<"LIMIT + 2">>),
    branches([{?SOURCE,Old,Left,Right}], fun(Repo,Base,Main,Candidate) ->
        {Pin,[#{<<"proposed">> := Combined,<<"reason">> := Why}=File]} =
            conflict_plan(Repo,Base,Main,Candidate,?SCOPE),
        ?assertNotEqual(nomatch,binary:match(Why,<<"attribute_context_changed">>)),
        ?assertEqual({ok,[]},erm_work_chunks:inspect(File,Combined)),
        ?assertEqual(<<"Updates the value function.">>,
                     erm_work_change_summary:describe(?SOURCE,Left,Combined)),
        ?assertNotEqual(nomatch,binary:match(erm_work_line_diff:render(Left,Combined),
                                             <<"    5       -     ?LIMIT + 1.">>)),
        Preview = resolve_conflicts(Repo,Base,Main,Candidate,?SCOPE,Pin,#{?SOURCE=>Combined},<<"review">>),
        ?assertEqual(Combined,erm_work_git:raw(Repo,["cat-file","blob",<<Preview/binary,":",?SOURCE/binary>>]))
    end)
end}.

review() ->
    %% A line merge looks clean but both edits change the same function.
    Source = <<"-module(dashboard).\nprice(Value) ->\n    A = 1,\n    B = 2,\n"
               "    C = 3,\n    D = 4,\n    Value + A + B + C + D.\n">>,
    Left = binary:replace(Source, <<"A = 1">>, <<"A = 10">>),
    Right = binary:replace(Source, <<"D = 4">>, <<"D = 0">>),
    Reviewed = binary:replace(Left, <<"D = 4">>, <<"D = 0">>),
    Changes = [{?SOURCE, Source, Left, Right},
               {?SCRIPT, {8#755,<<"before\r\n">>}, {8#755,<<"auth\r\n">>}, {8#755,<<"search\r\n">>}},
               {?DOC, <<"A\n2\n3\n4\nB\n">>, <<"a\n2\n3\n4\nB\n">>, <<"A\n2\n3\n4\nb\n">>}],
    branches(Changes, fun(Repo, Base, Main, Candidate) ->
        ?assertThrow({work_error,_}, erm_work_git:merge_candidate(Repo,Main,Candidate,?SCOPE,<<"ordinary">>)),
        {Pin, Rows} = conflict_plan(Repo, Base, Main, Candidate, ?SCOPE),
        [#{<<"path">>:=?SOURCE, <<"reason">>:=Why, <<"proposed">>:=Reviewed},
         #{<<"path">>:=?SCRIPT, <<"main">>:=<<"auth\r\n">>, <<"candidate">>:=<<"search\r\n">>,
           <<"proposed">>:=Draft}] = Rows,
        ?assertNotEqual(nomatch, binary:match(Why, <<"ECAI review required">>)),
        ?assertNotEqual(nomatch, binary:match(Draft, <<"||||||| base">>)),
        Fixed = <<"auth\r\nsearch ",16#20AC/utf8,"\r\n">>,
        Edits = #{?SCRIPT=>Fixed, ?SOURCE=>Reviewed},
        Apply = fun(Key, Files) ->
            resolve_conflicts(Repo, Base, Main, Candidate, ?SCOPE, Key, Files, <<"review">>)
        end,
        ?assertThrow({work_error,_}, Apply(<<>>, Edits)),
        ?assertThrow({work_error,_}, Apply(Pin, maps:remove(?SOURCE, Edits))),
        ?assertThrow({work_error,_}, Apply(Pin, Edits#{?DOC=><<"replace auto">>})),
        ?assertThrow({work_error,_}, Apply(Pin, Edits#{<<"apps/other/foreign">>=><<"foreign">>})),
        ?assertThrow({work_error,_}, Apply(Pin, Edits#{?SCRIPT:=Draft})),
        Preview = Apply(Pin, Edits),
        ?assertEqual(Main, oid(Repo, <<Preview/binary,"^1">>)),
        ?assertEqual(Candidate, oid(Repo, <<Preview/binary,"^2">>)),
        Read = fun(Path) -> erm_work_git:raw(Repo, ["cat-file","blob",<<Preview/binary,":",Path/binary>>]) end,
        ?assertEqual(Reviewed, Read(?SOURCE)),
        ?assertEqual(Fixed, Read(?SCRIPT)),
        ?assertEqual(<<"a\n2\n3\n4\nb\n">>, Read(?DOC)),
        ?assertMatch(<<"100755 blob ",_/binary>>, git(Repo, ["ls-tree",Preview,"--",?SCRIPT])),
        ?assertThrow({work_error,_}, conflict_plan(Repo, Base, Base, Candidate, ?SCOPE)),
        ?assertThrow({work_error,_}, conflict_plan(Repo, Main, Main, Candidate, ?SCOPE))
    end).

unsafe_conflicts_test_() ->
    [{timeout, 15, fun() ->
        branches([{Path, <<"base\n">>, Left, <<"candidate\n">>}], fun(Repo, Base, Main, Candidate) ->
            ?assertThrow({work_error,_}, conflict_plan(Repo, Base, Main, Candidate, ?SCOPE))
        end)
    end} || {Path, Left} <- [{?SCRIPT, {8#755,<<"changed\n">>}}, {?SCRIPT, <<0,1,2>>},
                             {?SCRIPT, <<"-----BEGIN ","PRIVATE KEY-----\n">>},
                             {<<"apps/erm/.env">>, <<"secret\n">>},
                             {<<"apps/erm/nested/.codex/config.toml">>, <<"hidden\n">>}]].

resolution_text_test() ->
    ?assertMatch({match,[{5,_}]}, erm_work_git:first_marker(<<16#20AC/utf8,"\r\n  <<<<<<< main\n">>)),
    lists:foreach(fun(Text) -> ?assertThrow({work_error,_}, erm_work_git:check_resolution(Text)) end,
        [<<>>, <<0>>, <<255>>, <<"-----BEGIN OPENSSH ","PRIVATE KEY-----">>,
         <<"<<<<<<< main\n">>, <<"x\n  ||||||| base\r\n">>, <<"\t=======\n">>, <<">>>>>>> candidate">>,
         binary:copy(<<"a">>, (4 bsl 20) + 1)]),
    ?assertEqual(ok, erm_work_git:check_resolution(<<"  text with <<<<<<< inside\r\n">>)).

branches(Changes, Test) ->
    erm_work_git:private_dir(<<"/tmp">>, fun(Repo) ->
        git(Repo, ["init","-qb","main"]),
        git(Repo, ["config","user.name","Test"]),
        git(Repo, ["config","user.email","test@example.invalid"]),
        git(Repo, ["config","commit.gpgsign","false"]),
        Commit = fun(N) ->
            lists:foreach(fun(Entry) ->
                Path = filename:join(Repo, element(1, Entry)),
                ok = filelib:ensure_dir(Path),
                {Mode, Bytes} = case element(N, Entry) of
                    {_,_}=Pair -> Pair;
                    Content -> {8#644,Content}
                end,
                ok = file:write_file(Path, Bytes),
                ok = file:change_mode(Path, Mode)
            end, Changes),
            git(Repo, ["add","apps"]),
            git(Repo, ["commit","-qm","fixture"]),
            oid(Repo, <<"HEAD">>)
        end,
        Base = Commit(2),
        git(Repo, ["switch","-qc","candidate"]),
        Candidate = Commit(4),
        git(Repo, ["switch","-q","main"]),
        Main = Commit(3),
        ok = file:write_file(filename:join(Repo, <<"local">>), <<"preserve">>),
        git(Repo, ["add","local"]),
        Index = git(Repo, ["write-tree"]),
        Test(Repo, Base, Main, Candidate),
        ?assertEqual(Index, git(Repo, ["write-tree"])),
        ?assertEqual(<<"A  local">>, git(Repo, ["status","--porcelain"])),
        ?assertEqual(Main, oid(Repo, <<"HEAD">>)),
        ?assertEqual(Candidate, oid(Repo, <<"candidate">>))
    end).
