-module(erm_work_conflict_git_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git, [git/2, oid/2, conflict_plan/5, resolve_conflicts/8]).

-define(SCOPE, <<"apps/erm">>).
-define(SCRIPT, <<"apps/erm/test/fake-codex.escript">>).
-define(SOURCE, <<"apps/erm/src/dashboard.erl">>).
-define(DOC, <<"apps/erm/doc/guide.md">>).

review_test_() -> {timeout, 60, fun review/0}.

keep_main_file_test_() -> {timeout,30,fun() ->
    Path = <<"apps/erm/src/launcher [1].erl">>,
    Old = <<"original\r\n">>,
    Left = <<"preserve ",16#20AC/utf8,"\r\nlast line">>,
    Changes = [{Path,{8#755,Old},{8#755,Left},absent},
               {?DOC,<<"old\n">>,<<"old\n">>,<<"menu\n">>},
               {?SOURCE,absent,absent,<<"new file\n">>},
               {?SCRIPT,<<"obsolete\n">>,<<"obsolete\n">>,absent}],
    branches(Changes,fun(Repo,Base,Main,Candidate) ->
        ?assertThrow({work_error,_},erm_work_git:merge_candidate(Repo,Main,Candidate,?SCOPE,<<"auto">>)),
        {Pin,[#{<<"path">> := Path, <<"kind">> := <<"modify_delete">>, <<"mode">> := <<"100755">>,
                <<"base">> := Old, <<"candidate">> := <<>>, <<"main">> := Left, <<"proposed">> := Left}]} =
            conflict_plan(Repo,Base,Main,Candidate,?SCOPE),
        Apply = fun(Head,Key,Edits) ->
            resolve_conflicts(Repo,Base,Head,Candidate,?SCOPE,Key,Edits,<<"keep main">>)
        end,
        Files = #{Path=>Left},
        ?assertThrow({work_error,_},Apply(Main,Pin,#{})),
        ?assertThrow({work_error,_},Apply(Main,Pin,#{Path=>Old})),
        ?assertThrow({work_error,_},Apply(Main,Pin,#{Path=><<Left/binary,"\n">>})),
        ?assertThrow({work_error,_},Apply(Base,Pin,Files)),
        ?assertThrow({work_error,_},Apply(Main,<<"stale">>,Files)),
        Preview = Apply(Main,Pin,Files),
        ?assertEqual(Main,oid(Repo,<<Preview/binary,"^1">>)),
        ?assertEqual(Candidate,oid(Repo,<<Preview/binary,"^2">>)),
        %% The only change relative to the candidate must be restoring
        %% the exact object and executable bit from main.
        ?assertEqual(<<Path/binary,0>>,git(Repo,["diff","-z","--name-only",Candidate,Preview,"--"])),
        Tree = fun(C) -> git(Repo,["ls-tree","-z",C,"--",<<":(literal)",Path/binary>>]) end,
        ?assertMatch(<<"100755 blob ",_/binary>>,Tree(Main)),
        ?assertEqual(Tree(Main),Tree(Preview))
    end)
end}.

keep_main_with_other_conflict_test_() -> {timeout,30,fun() ->
    Left = <<"changed on main\n">>,
    branches([{?SOURCE,<<"original\n">>,Left,absent},
              {?DOC,<<"base\n">>,<<"main\n">>,<<"menu\n">>}],fun(Repo,Base,Main,Candidate) ->
        {Pin,[#{<<"path">> := ?DOC, <<"proposed">> := Draft},
              #{<<"path">> := ?SOURCE, <<"kind">> := <<"modify_delete">>}]} =
            conflict_plan(Repo,Base,Main,Candidate,?SCOPE),
        Apply = fun(Edits) -> resolve_conflicts(Repo,Base,Main,Candidate,?SCOPE,Pin,Edits,<<"review">>) end,
        ?assertThrow({work_error,_},Apply(#{?SOURCE=>Left})),
        ?assertThrow({work_error,_},Apply(#{?SOURCE=>Left,?DOC=>Draft})),
        Preview = Apply(#{?SOURCE=>Left,?DOC=><<"main and menu\n">>}),
        ?assertEqual([?DOC],erm_work_git:validate_delta(Repo,Main,Preview,?SCOPE)),
        ?assertEqual(<<"main and menu\n">>,erm_work_git:raw(Repo,["cat-file","blob",<<Preview/binary,":",?DOC/binary>>]))
    end)
end}.

unsupported_deletions_test_() ->
    More = {?DOC,<<"before\n">>,<<"before\n">>,<<"after\n">>},
    Del = {?SOURCE,<<"old\n">>,<<"main\n">>,absent},
    [{Name,{timeout,15,fun() ->
        branches(Changes,fun(Repo,Base,Main,Candidate) ->
            ?assertThrow({work_error,_},conflict_plan(Repo,Base,Main,Candidate,?SCOPE))
        end)
    end}} || {Name,Changes} <- [
        {"nothing remains",[Del]},
        {"deleted on main",[{?SOURCE,<<"old\n">>,absent,<<"candidate\n">>},More]},
        {"mode changed",[{?SOURCE,<<"old\n">>,{8#755,<<"main\n">>},absent},More]},
        {"renamed on candidate",[Del,{?SCRIPT,absent,absent,<<"old\n">>},More]},
        {"replaced by directory",[Del,{<<?SOURCE/binary,"/child">>,absent,absent,<<"nested\n">>},More]},
        {"sensitive path",[{<<"apps/erm/.codex/config.toml">>,<<"old\n">>,<<"main\n">>,absent},More]},
        {"binary file",[{?SOURCE,<<"old\n">>,<<0,1>>,absent},More]}
    ]].

%% A new export on main can hide that the candidate edit landed already.
%% Require the complete diff3 result to equal main, even for clean lines.
layout_replay_test_() -> {timeout,30,fun() ->
    Header = <<"-module(dashboard).\n-export([value/0]).\n">>,
    Extra = <<"-export([other/0]).\n">>,
    Other = <<"other() -> ok.\n">>,
    Old = <<Header/binary,Other/binary,"value() -> old.\n">>,
    Changed = binary:replace(Old,<<"old.">>,<<"new.">>),
    Main = <<Header/binary,Extra/binary,Other/binary,"value() -> new.\n">>,
    More = {?DOC,<<"original\n">>,<<"original\n">>,<<"updated\n">>},
    branches([{?SOURCE,Old,Main,Changed},More],fun(Repo,Base,Head,Candidate) ->
        {Pin,[#{<<"clean">>:=true,<<"reason">>:=Why}]} = conflict_plan(Repo,Base,Head,Candidate,?SCOPE),
        ?assertNotEqual(nomatch,binary:match(Why,<<"attribute_layout_changed">>)),
        {Preview,Pin,#{?SOURCE:=Main}} =
            erm_work_git:verification_preview(Repo,Base,Head,Candidate,?SCOPE,<<"preview">>),
        ?assertEqual([?DOC],erm_work_git:validate_delta(Repo,Head,Preview,?SCOPE))
    end),
    WithoutChange = binary:replace(Main,<<"new.">>,<<"old.">>),
    branches([{?SOURCE,Old,WithoutChange,Changed}],fun(Repo,Base,Head,Candidate) ->
        ?assertMatch({_,[#{<<"clean">>:=false}]},conflict_plan(Repo,Base,Head,Candidate,?SCOPE))
    end)
end}.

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
                fixture_file(Path,element(N,Entry))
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

fixture_file(Path,absent) ->
    case filelib:is_regular(Path) of true -> ok = file:delete(Path); false -> ok end;
fixture_file(Path,{Mode,Bytes}) ->
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path,Bytes),
    ok = file:change_mode(Path,Mode);
fixture_file(Path,Bytes) -> fixture_file(Path,{8#644,Bytes}).
