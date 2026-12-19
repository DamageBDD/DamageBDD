-module(erm_work_semantic_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git,[git/2,oid/2,merge_candidate/5]).

-define(SCOPE, <<"apps/erm">>).
-define(PATH, <<"apps/erm/src/dashboard.erl">>).

branches(Base, Left, Right, Fun) ->
    Repo = <<"/tmp/erm merge ",(erm_work_os:key())/binary>>,
    ok = file:make_dir(Repo),
    try
        git(Repo,["init","-qb","main"]),
        git(Repo,["config","user.name","ERM Tests"]),
        git(Repo,["config","user.email","erm@example.invalid"]),
        git(Repo,["config","--local","commit.gpgSign","false"]),
        File = filename:join(Repo,?PATH),
        ok = filelib:ensure_dir(File),
        Write = fun
            (absent) -> _ = file:delete(File), ok;
            ({mode,Mode,Content}) ->
                ok = file:write_file(File,Content),
                ok = file:change_mode(File,Mode);
            (Content) -> ok = file:write_file(File,Content)
        end,
        Commit = fun(Data) ->
            ok = filelib:ensure_dir(File),
            Write(Data),
            git(Repo,["add","-A"]),
            git(Repo,["commit","--allow-empty","-qm","fixture"]),
            oid(Repo,<<"HEAD">>)
        end,
        Ancestor = Commit(Base),
        git(Repo,["switch","-qc","erm/session",Ancestor]),
        Candidate = Commit(Right),
        git(Repo,["switch","-q","main"]),
        Main = Commit(Left),
        %% Simulate an unrelated staged edit that must survive the operation.
        ok = file:write_file(filename:join(Repo,<<"local">>),<<"private">>),
        git(Repo,["add","local"]),
        Before = git(Repo,["write-tree"]),
        Fun(Repo,Main,Candidate),
        ?assertEqual(Before,git(Repo,["write-tree"])),
        ?assertEqual(Main,oid(Repo,<<"HEAD">>)),
        ?assertEqual(Candidate,oid(Repo,<<"refs/heads/erm/session">>))
    after file:del_dir_r(Repo) end.

panel(Clause) ->
    iolist_to_binary(["-module(dashboard).\n-export([render/1]).\n",
                      "render(old) -> yes;\n",Clause,"render(_) -> missing.\n"]).

merge_dispatch_test() ->
    Wallet = <<"render(wallet) -> private_erm_atom_37cb22;\n">>,
    Billing = <<"render(billing) -> yes;\n">>,
    branches(panel([]),panel(Wallet),panel(Billing),fun(Repo,Main,Session) ->
        ?assertMatch({1,_},erm_work_git:run(Repo,["merge-tree","--write-tree",Main,Session])),
        Commit = merge_candidate(Repo,Main,Session,?SCOPE,<<"preview">>),
        ?assertEqual(Main,oid(Repo,<<Commit/binary,"^1">>)),
        ?assertEqual(Session,oid(Repo,<<Commit/binary,"^2">>)),
        ?assertEqual(panel([Billing,Wallet]),
                     erm_work_git:raw(Repo,["cat-file","blob",<<Commit/binary,":",?PATH/binary>>])),
        ?assertError(badarg,binary_to_existing_atom(<<"private_erm_atom_37cb22">>,utf8))
    end).

merge_clean_text_conflict_test() ->
    %% Git combines both changes. Their interaction in one arbitrary
    %% function must instead go to review, even with no line collision.
    Base = <<"-module(dashboard).\nprice(Value) ->\n    A = 1,\n    B = 2,\n"
             "    C = 3,\n    D = 4,\n    Value + A + B + C + D.\n">>,
    Left = binary:replace(Base,<<"A = 1">>,<<"A = 10">>),
    Right = binary:replace(Base,<<"D = 4">>,<<"D = 0">>),
    branches(Base,Left,Right,fun(Repo,Main,Session) ->
        ?assertMatch({0,_},erm_work_git:run(Repo,["merge-tree","--write-tree",Main,Session])),
        ?assertThrow({work_error,<<"Cannot merge ",_/binary>>},
                     merge_candidate(Repo,Main,Session,?SCOPE,<<"must conflict">>))
    end).

ambiguous_changes_test_() ->
    B = panel([]),
    L = panel("render(wallet) -> yes;\n"),
    R = panel("render(wallet) -> no;\n"),
    [?_test(branches(Base,Main,Session,fun(Repo,M,C) ->
        ?assertThrow({work_error,_},merge_candidate(Repo,M,C,Scope,<<"conflict">>))
    end)) || {Base,Main,Session,Scope} <- [
        {B,L,R,?SCOPE},
        {B,absent,R,?SCOPE},
        {B,L,absent,?SCOPE},
        {absent,L,R,?SCOPE},
        {B,{mode,8#755,B},R,?SCOPE},
        {B,L,R,<<"apps/ecai">>}]].

one_side_delete_test() ->
    branches(panel([]),panel([]),absent,fun(Repo,M,C) ->
        Merge = merge_candidate(Repo,M,C,?SCOPE,<<"delete">>),
        ?assertEqual(<<>>,git(Repo,["ls-tree",Merge,"--",?PATH]))
    end).
