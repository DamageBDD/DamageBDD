%% Exercise real Git approvals, ledger transitions and offline merge failure.
-module(erm_work_batch_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git,[git/2,oid/2]).

batch_guards_test_() -> {timeout,90,fun fixture/0}.

fixture() ->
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
        exercise(Repo)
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
