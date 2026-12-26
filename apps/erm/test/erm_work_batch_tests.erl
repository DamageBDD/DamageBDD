%% Exercise real Git approvals, ledger transitions and offline merge failure.
-module(erm_work_batch_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git,[git/2,oid/2]).

batch_guards_test_() -> {timeout,90,fun() -> fixture(fun exercise/1) end}.

runner_recheck_test_() ->
    [{atom_to_list(Outcome),{timeout,90,fun() ->
        fixture(fun(Repo) -> runner_recheck(Repo,Outcome) end)
    end}} || Outcome <- [passed,failed,missing_source]].

fixture(Test) ->
    Root = <<"/tmp/erm-batch-", (erm_work_os:key())/binary>>,
    Repo = filename:join(Root,<<"checkout">>),
    Env = [{"HOME",Root},{"XDG_STATE_HOME",filename:join(Root,<<"state">>)},
           {"XDG_CONFIG_HOME",filename:join(Root,<<"config">>)},
           {"ERM_WORK_DEPS",filename:join(Root,<<"missing-deps">>)},{"ERM_WORK_MODEL",false}],
    Before = [{Key,os:getenv(Key)} || {Key,_} <- Env],
    ok = file:make_dir(Root),
    try
        ok = file:change_mode(Root,8#700),
        lists:foreach(fun env/1,Env),
        ok = filelib:ensure_dir(filename:join(Repo,<<"apps/erm/a.txt">>)),
        git(Repo,["init","-qb","main"]),
        git(Repo,["config","user.name","Batch test"]),
        git(Repo,["config","user.email","batch@example.invalid"]),
        [ok = file:write_file(filename:join(Repo,P),<<"old\n">>) ||
            P <- [<<"apps/erm/a.txt">>,<<"apps/erm/b.txt">>,<<"apps/erm/c.txt">>]],
        git(Repo,["add","apps"]),
        git(Repo,["commit","-qm","base"]),
        ?assertMatch({error,_},erm_work:batch_plan(Repo)),
        {ok,_} = erm_work:request(["trust",Repo]),
        Test(Repo)
    after
        lists:foreach(fun env/1,Before),
        ok = file:del_dir_r(Root)
    end.

env({K,false}) -> os:unsetenv(K);
env({K,V}) -> os:putenv(K,unicode:characters_to_list(V)).

request(Repo,Args) ->
    {ok,Value} = erm_work:request(["--repo",Repo|Args]),
    _ = json:encode(Value),
    Value.

runner(Added) ->
    <<"#!/usr/bin/env escript\n-mode(compile).\nmain([]) ->\n"
      "    Here = filename:dirname(escript:script_name()),\n"
      "    Src = filename:join([Here,\"..\",\"..\",\"src\"]),\n"
      "    [build(filename:join(Src,atom_to_list(M) ++ \".erl\")) || M <-\n"
      "        [erm_appmenu,",Added/binary,"erm_passmenu,erm_clipmenu]],\n"
      "    eunit:test(erm_appmenu,[verbose]).\n"
      "build(Path) -> {ok,M,Beam} = compile:file(Path,[binary]), code:load_binary(M,Path,Beam).\n">>.

stage_runner(Repo,Path,Added,Sources) ->
    Script = filename:join(Repo,Path),
    ok = filelib:ensure_dir(Script),
    ok = file:write_file(Script,runner(Added)),
    ok = file:change_mode(Script,8#755),
    lists:foreach(fun(Mod) ->
        Source = filename:join(Repo,<<"apps/erm/src/",Mod/binary,".erl">>),
        ok = filelib:ensure_dir(Source),
        ok = file:write_file(Source,["-module(",Mod,").\n"])
    end,Sources),
    git(Repo,["add","apps/erm"]).

%% A clean three-way source draft can still have three Git stages while
%% the runner is being planned. Only its validated result may satisfy a
%% module dependency. A competing edit to the same function stays blocked.
runner_source_test_() ->
    [{atom_to_list(Kind),{timeout,45,fun() ->
        fixture(fun(Repo) -> runner_source(Repo,Kind) end)
    end}} || Kind <- [clean_declaration,unresolved_source]].

runner_source(Repo,Kind) ->
    Script = <<"apps/erm/test/menu_isolated/run.escript">>,
    Source = <<"apps/erm/src/erm_appmenu.erl">>,
    Scope = <<"apps/erm">>,
    Left = <<"erm_cli_apps,erm_launcher_catalog,">>,
    Right = <<"erm_appmenu_view,">>,
    Spec = <<"-spec start() -> atom().\n">>,
    Module = fun(Declaration,Colour) ->
        <<"-module(erm_appmenu).\n-export([start/0,colour/0]).\n",
          Declaration/binary,"start() -> colour().\ncolour() -> ",Colour/binary,".\n">>
    end,
    Commit = fun(Text) ->
        ok = file:write_file(filename:join(Repo,Source),Text),
        git(Repo,["commit","-qam","runner and source"]),
        oid(Repo,<<"HEAD">>)
    end,
    stage_runner(Repo,Script,<<>>,[<<"erm_appmenu">>,<<"erm_passmenu">>,<<"erm_clipmenu">>]),
    Base = Commit(Module(<<>>,<<"old">>)),
    git(Repo,["switch","-qc","candidate"]),
    stage_runner(Repo,Script,Right,[<<"erm_appmenu_view">>]),
    Candidate = Commit(case Kind of
        clean_declaration -> Module(Spec,<<"old">>);
        unresolved_source -> Module(<<>>,<<"incoming">>)
    end),
    git(Repo,["switch","-q","main"]),
    stage_runner(Repo,Script,Left,[<<"erm_cli_apps">>,<<"erm_launcher_catalog">>]),
    Main = Commit(Module(<<>>,<<"current">>)),
    {Pin,Rows} = erm_work_git:conflict_plan(Repo,Base,Main,Candidate,Scope),
    Preview = fun() -> erm_work_git:preview_evidence(Repo,Base,Main,Candidate,Scope,<<"preview">>) end,
    case Kind of
        clean_declaration ->
            ?assertMatch([#{<<"path">>:=Source,<<"clean">>:=true},
                          #{<<"path">>:=Script,<<"clean">>:=true}],Rows),
            {Head,Pin,_,#{Script:=#{<<"rule">>:=<<"isolated_runner_additions_v1">>}}} = Preview(),
            Blob = fun(Path) -> erm_work_git:raw(Repo,["cat-file","blob",<<Head/binary,":",Path/binary>>]) end,
            ?assertEqual(Module(Spec,<<"current">>),Blob(Source)),
            ?assertEqual(runner(<<Left/binary,Right/binary>>),Blob(Script));
        unresolved_source ->
            ?assertMatch([#{<<"path">>:=Source,<<"clean">>:=false},
                          #{<<"path">>:=Script,<<"clean">>:=false}],Rows),
            ?assertThrow({work_error,_},Preview())
    end,
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)),
    ?assertEqual(<<>>,git(Repo,["status","--porcelain"])).

blocked_runner(Repo,Path,Outcome) ->
    Left = <<"erm_cli_apps,erm_launcher_catalog,">>,
    Right = <<"erm_appmenu_view,">>,
    stage_runner(Repo,Path,<<>>,[<<"erm_appmenu">>,<<"erm_passmenu">>,<<"erm_clipmenu">>]),
    git(Repo,["commit","-qm","menu runner"]),
    #{<<"id">>:=Id} = request(Repo,["session","KDE style app menu","--scope","apps/erm"]),
    Sources = case Outcome of missing_source -> []; _ -> [<<"erm_appmenu_view">>] end,
    stage_runner(Repo,Path,Right,Sources),
    Patch = filename:join(filename:dirname(Repo),<<"menu.patch">>),
    ok = file:write_file(Patch,erm_work_git:raw(Repo,["diff","--cached"])),
    git(Repo,["restore","--staged","--worktree","--","apps/erm"]),
    request(Repo,["import",Patch,"--to",Id]),
    #{<<"candidate">>:=Candidate} = request(Repo,["prepare",Id]),
    stage_runner(Repo,Path,Left,[<<"erm_cli_apps">>,<<"erm_launcher_catalog">>]),
    git(Repo,["commit","-qm","launcher catalogue"]),
    Main = oid(Repo,<<"HEAD">>),
    %% Simulate the previous worker's actual stamp on the same main, with
    %% an empty learning outbox. Upgrading alone must invalidate it once.
    erm_work_store:with(Repo,true,fun(S) ->
        I = erm_work_store:resolve(S,Id),
        Identity = maps:with([<<"id">>,<<"token">>,<<"codex_token">>,<<"base">>,
                              <<"candidate">>,<<"patch">>,<<"scope">>],I),
        Old = erm_work_os:digest(term_to_binary([],[deterministic])),
        Key = erm_work_os:digest(term_to_binary({recheck_v2,Main,Old,Identity},[deterministic])),
        erm_work_store:change(S,I,<<"auto_failed">>,#{<<"preview_main">>=>Main,
            <<"auto_error">>=><<"Cannot merge concurrent non-Erlang changes to ",Path/binary>>,
            <<"merge_check">>=>#{<<"key">>=>Key,<<"status">>=><<"blocked">>,<<"main">>=>Main}})
    end),
    {Id,Candidate,Main,runner(<<Left/binary,Right/binary>>)}.

runner_recheck(Repo,Outcome) ->
    Path = <<"apps/erm/test/menu_isolated/run.escript">>,
    {Id,Candidate,Main,Expected} = blocked_runner(Repo,Path,Outcome),
    Item = fun() -> erm_work_store:with(Repo,true,fun(S) -> erm_work_store:resolve(S,Id) end) end,
    Revision = fun() -> erm_work_store:with(Repo,true,fun erm_work_merge_memory:revision/1) end,
    Initial = Revision(),
    Poll = fun() -> erm_work_auto:recheck(Repo,{undefined,<<"eunit">>,fixture},service) end,
    Before = Item(),
    false = Poll(),
    Checked = Item(),
    ?assertNotEqual(Before,Checked),
    false = Poll(),
    ?assertEqual(Checked,Item()),
    case Outcome of
        missing_source ->
            ?assertMatch(#{<<"state">>:=<<"review">>,<<"merge_check">>:=#{<<"status">>:=<<"blocked">>}},Checked);
        _ ->
            #{<<"state">>:=<<"verification_queued">>,<<"retry_main">>:=Main,
              <<"merge_check">>:=#{<<"status">>:=<<"clean">>,<<"premerge">>:=Proof}} = Checked,
            Digest = erm_work_os:digest(Expected),
            ?assertMatch(#{Path:=#{<<"rule">>:=<<"isolated_runner_additions_v1">>,
                                   <<"result">>:=Digest}},Proof),
            %% Even a restarted worker with a weaker default must test the
            %% merged preview once, and only for the original app.
            #{<<"preview">>:=Preview,<<"log">>:=Log,<<"eunit_scope">>:=<<"apps/erm">>} =
                erm_work_auto:one_id(Repo,<<"check">>,fixture,Id,fun(R,Job,Head) ->
                    erm_work_auto:verify_candidate(R,Job,Head,fun(_,Commit,<<"eunit">>,File) ->
                        ok = file:write_file(File,Commit,[exclusive]), Outcome =:= passed
                    end)
                end),
            ?assertEqual({ok,Preview},file:read_file(Log)),
            ?assertEqual(Main,oid(Repo,<<Preview/binary,"^1">>)),
            ?assertEqual(Candidate,oid(Repo,<<Preview/binary,"^2">>)),
            ?assertMatch(<<"100755 blob ",_/binary>>,git(Repo,["ls-tree",Preview,"--",Path])),
            ?assertEqual(Expected,
                erm_work_git:raw(Repo,["cat-file","blob",<<Preview/binary,":",Path/binary>>])),
            case Outcome of
                passed ->
                    #{<<"state">>:=<<"verified">>,<<"profile">>:=<<"eunit">>,<<"resolution">>:=Receipt} = Item(),
                    ?assertMatch(#{<<"verified">>:=true,<<"automatic">>:=true,<<"commit">>:=Preview,
                                   <<"main">>:=Main,<<"candidate">>:=Candidate,<<"paths">>:=[Path]},Receipt),
                    ?assert(maps:is_key(<<"premerge">>,Receipt)),
                    ?assertEqual(Proof,maps:get(<<"premerge">>,Receipt)),
                    request(Repo,["accept",Id]),
                    request(Repo,["queue",Id]),
                    ?assertMatch(#{<<"items">>:=[#{<<"id">>:=Id}]},request(Repo,["merge-ready"]));
                failed ->
                    ?assertMatch(#{<<"state">>:=<<"review">>,<<"profile">>:=null,<<"resolution">>:=null,
                                   <<"auto_error">>:=<<"Merged preview failed">>},Item()),
                    ?assertMatch({error,_},erm_work:request(["--repo",Repo,"accept",Id]))
            end
    end,
    Final = Item(),
    false = Poll(),
    ?assertEqual(Final,Item()),
    %% A generated result must never train the next recheck on its own output.
    ?assertEqual(Initial,Revision()),
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)),
    ?assertEqual(<<>>,git(Repo,["status","--porcelain"])).

candidate(Repo,Path) ->
    #{<<"id">>:=Id} = request(Repo,["session",<<"Change ",Path/binary>>,"--scope","apps/erm"]),
    Patch = filename:join(filename:dirname(Repo),<<Id/binary,".patch">>),
    ok = file:write_file(Patch,["diff --git a/",Path," b/",Path,"\n--- a/",Path,"\n+++ b/",Path,
                                "\n@@ -1 +1 @@\n-old\n+new\n"]),
    request(Repo,["import",Patch,"--to",Id]),
    request(Repo,["prepare",Id]),
    request(Repo,["retry",Id]),
    %% Only the candidate passes via the test seam. Final integration uses
    %% the production verifier with an intentionally missing dependency tree.
    #{<<"state">>:=<<"verified">>} = erm_work_auto:one_id(Repo,<<"eunit">>,fixture,Id,
        fun(R,Job,Main) ->
            erm_work_auto:verify_candidate(R,Job,Main,fun(_,_,_,Log) ->
                ok = file:write_file(Log,<<"passed">>), true
            end)
        end),
    Id.

exercise(Repo) ->
    A = candidate(Repo,<<"apps/erm/a.txt">>),
    #{<<"items">>:=[]} = request(Repo,["merge-ready"]),
    request(Repo,["accept",A]),
    #{<<"items">>:=[]} = request(Repo,["merge-ready"]),
    request(Repo,["queue",A]),
    #{<<"items">>:=[#{<<"id">>:=A}],<<"pin">>:=Old} = request(Repo,["merge-ready"]),
    B = candidate(Repo,<<"apps/erm/b.txt">>),
    request(Repo,["accept",B]),
    request(Repo,["queue",B]),
    ?assertMatch({error,_},erm_work:merge_ready(Repo,Old)),
    #{<<"pin">>:=Pin} = request(Repo,["merge-ready"]),
    ok = file:write_file(filename:join(Repo,<<"apps/erm/a.txt">>),<<"wrong\n">>),
    ?assertMatch({error,_},erm_work:merge_ready(Repo,Pin)),
    git(Repo,["commit","-qam","conflict"]),
    ?assertMatch({error,_},erm_work:merge_ready(Repo,Pin)),
    Main = oid(Repo,<<"HEAD">>),
    %% A post-queue manual resolution has no evidence of a subsequent
    %% approval. A receipt bound to an older main is also ineligible.
    Store = fun(F) -> erm_work_store:with(Repo,true,F) end,
    Baseline = Store(fun(S) -> erm_work_store:resolve(S,B) end),
    Receipt = #{<<"queued">>=>true,<<"verified">>=>true,<<"main">>=>Main,
                <<"commit">>=>maps:get(<<"candidate">>,Baseline)},
    Change = fun(R) -> Store(fun(S) ->
        erm_work_store:change(S,Baseline,<<"fixture">>,#{<<"resolution">>=>R})
    end) end,
    Change(Receipt),
    ?assertMatch(#{<<"items">>:=[#{<<"id">>:=A}]},request(Repo,["merge-ready"])),
    Change(Receipt#{<<"automatic">>=>true,<<"main">>=>maps:get(<<"base">>,Baseline)}),
    ?assertMatch(#{<<"items">>:=[#{<<"id">>:=A}]},request(Repo,["merge-ready"])),
    Change(null),
    C = candidate(Repo,<<"apps/erm/c.txt">>),
    request(Repo,["accept",C]),
    request(Repo,["queue",C]),
    {ok,#{<<"pin">>:=Next,<<"items">>:=[_,_,_]}} = erm_work:batch_plan(Repo),
    %% The overlap on A must not prevent B's verification. Its EUnit
    %% failure stops the batch before C and leaves local main unchanged.
    #{<<"merged">>:=[],<<"status">>:=<<"stopped">>,
      <<"skipped">>:=[#{<<"id">>:=A,<<"reason">>:=<<"Cannot merge ",_/binary>>},
                      #{<<"id">>:=B},#{<<"id">>:=C}]} =
        request(Repo,["merge-ready","--confirm",Next]),
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)),
    ?assertMatch(#{<<"status_label">>:=<<"Merge blocked">>},request(Repo,["hint",A])),
    %% Rechecking must keep an unresolved queue entry distinct from a test failure.
    false = erm_work_auto:recheck(Repo,{undefined,<<"eunit">>,fixture},service),
    ?assertMatch(#{<<"status_label">>:=<<"Merge blocked">>,
                   <<"merge_check">>:=#{<<"status">>:=<<"blocked">>}},request(Repo,["hint",A])),
    ?assertMatch(#{<<"status_label">>:=<<"Merge verification failed">>},request(Repo,["hint",B])),
    ?assertMatch(#{<<"items">>:=[#{<<"id">>:=C}],<<"blocked">>:=[#{<<"id">>:=A}]},
                 request(Repo,["merge-ready"])),
    ?assertMatch({error,_},erm_work:merge_ready(Repo,Next)).
