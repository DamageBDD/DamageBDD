%% Exercise the public session and CLI boundaries against a disposable Git
%% checkout. The local app-server fixture records every request offline.
-module(erm_codex_merge_guard_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git,[git/2,oid/2]).
-define(WAIT, 15000).

merge_guard_test_() ->
    [{Name,{timeout,45,fun() ->
        erm_work_git:private_dir(<<"/tmp">>,fun(Root) -> fixture(Root,Test) end)
    end}} || {Name,Test} <- [
        {"a blocked merge cannot send a blind revision",fun merge_recovery/1},
        {"a later test failure can still send diagnostics",fun changed_failure/1}
    ]].

fixture(Root,Test) ->
    Repo = filename:join(Root,<<"repo">>),
    Profile = filename:join(Root,<<"profile">>),
    Exe = filename:join([filename:dirname(filename:absname(?FILE)),
                         "codex_isolated","fake-codex.escript"]),
    true = filelib:is_regular(Exe),
    ok = erm_work_os:mkdir(Profile),
    ok = file:write_file(filename:join(Profile,<<"erm-test-fixture">>),<<>>),
    Env = [{"HOME",Root},{"XDG_STATE_HOME",filename:join(Root,<<"state">>)},
           {"XDG_CONFIG_HOME",filename:join(Root,<<"cfg">>)},
           {"ERM_WORK_ECAI",filename:join(Root,<<"missing-snapshot">>)},
           {"ERM_WORK_MODEL",false},{"ERM_WORK_DOWNLOADS",filename:join(Root,<<"downloads">>)},
           {"ERM_CODEX_BIN",Exe},{"CODEX_HOME",Profile},
           {"CODEX_API_KEY",false},{"OPENAI_API_KEY",false}],
    Before = [{K,os:getenv(K)} || {K,_} <- Env],
    put(?MODULE,[]),
    try
        lists:foreach(fun env/1,Env),
        Path = filename:join(Repo,<<"apps/erm/example">>),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path,<<"before\n">>),
        git(Repo,["init","-qb","main"]),
        git(Repo,["config","user.name","ERM test"]),
        git(Repo,["config","user.email","nobody@example.invalid"]),
        git(Repo,["config","commit.gpgsign","false"]),
        git(Repo,["add","apps"]),
        git(Repo,["commit","-qm","baseline"]),
        Base = oid(Repo,<<"HEAD">>),
        {ok,#{<<"trusted">>:=Repo}} = erm_work:request(["trust",Repo]),
        Test(Repo),
        ?assertEqual(Base,oid(Repo,<<"HEAD">>)),
        ?assertEqual(<<>>,git(Repo,["status","--porcelain"]))
    after
        [catch close(P) || P <- erase(?MODULE), is_process_alive(P)],
        lists:foreach(fun env/1,Before)
    end.

env({K,false}) -> os:unsetenv(K);
env({K,V}) -> os:putenv(K,unicode:characters_to_list(V)).

requests(Method) ->
    Files = filelib:wildcard(filename:join(os:getenv("CODEX_HOME"),"requests-*.jsonl")),
    lists:flatmap(fun(F) ->
        {ok,Bytes} = file:read_file(F),
        [Req || Line <- binary:split(Bytes,<<"\n">>,[global,trim]),
                Req=#{<<"method">>:=M} <- [json:decode(Line)],M =:= Method]
    end,Files).

run(Repo,Args) ->
    {ok,R} = erm_work:request(["--repo",Repo | Args]),
    R.

new(Repo,Title) -> run(Repo,["session",Title,"--app","erm"]).

open(Repo,#{<<"id">>:=Id}) ->
    {ok,P} = erm_codex_session:open(Repo,Id,self()),
    put(?MODULE,[P|get(?MODULE)]),
    receive
        {erm_codex,P,#{<<"type">>:=<<"ready">>,<<"busy">>:=false}=Ready} -> {P,Ready};
        {erm_codex,P,#{<<"type">>:=<<"error">>}=E} -> error({failed_to_open,E})
    after ?WAIT -> error(ready_timeout)
    end.

close(P) ->
    M = monitor(process,P),
    ok = erm_codex_session:detach(P),
    receive {'DOWN',M,process,P,_} -> ok
    after 6000 -> error(detach_timeout)
    end.

queued(Repo,#{<<"id">>:=Id},P,Expected) ->
    receive
        {erm_codex,P,#{<<"type">>:=<<"result">>,<<"status">>:=<<"verification_queued">>,
                       <<"thread_id">>:=Thread}} when is_binary(Thread) ->
            #{<<"diff">>:=Diff} = run(Repo,["review",Id]),
            ?assert(lists:member(<<"+",Expected/binary>>,binary:split(Diff,<<"\n">>,[global]))),
            Thread;
        {erm_codex,P,#{<<"type">>:=<<"error">>}=E} -> error({submission_failed,E})
    after ?WAIT -> error(submission_timeout)
    end.

record_review_error(Repo,Id,Why) ->
    {_,Item} = erm_work_store:with(Repo,true,fun(S) ->
        erm_work_store:change(S,erm_work_store:resolve(S,Id),<<"auto_failed">>,
            #{<<"state">>=><<"review">>,<<"auto_job">>=>null,<<"auto_error">>=>Why})
    end),
    Item.

merge_recovery(Repo) ->
    I = #{<<"id">>:=Id} = new(Repo,"blocked merge"),
    {P,_} = open(Repo,I),
    ok = erm_codex_session:send(P,<<"fixture-alpha">>),
    Thread = queued(Repo,I,P,<<"alpha">>),
    Why = <<"Cannot merge apps/erm/src/erm_workbench.erl. ECAI review required. attribute_context_changed">>,
    #{<<"candidate">>:=Candidate,<<"patch">>:=Patch} = record_review_error(Repo,Id,Why),
    History = run(Repo,["codex",Id,"--history"]),
    %% A click can reach the server before the window sees the failed check.
    Flags = #{revise=>true,diagnostics=>true},
    {error,Advice} = erm_codex_session:send(P,<<>>,Flags),
    ?assertNotEqual(nomatch,binary:match(Advice,<<"Resolve conflicts">>)),
    ?assertNotEqual(nomatch,binary:match(Advice,<<"declarations">>)),
    ?assertEqual({error,Advice},erm_codex_session:send(P,<<"fixture-beta">>,Flags)),
    ok = erm_codex_session:refresh(P),
    receive
        {erm_codex,P,#{<<"type">>:=<<"state">>,<<"state">>:=<<"review">>,
                       <<"recovery">>:=Advice}} -> ok
    after ?WAIT -> error(merge_advice_missing)
    end,
    close(P),
    ?assertEqual({error,Advice},erm_work:request(["--repo",Repo,"codex",Id,"--revise","--diagnostics"])),
    {Q,#{<<"thread_id">>:=Thread,<<"recovery">>:=Advice}} = open(Repo,I),
    ?assertEqual({error,Advice},erm_codex_session:send(Q,<<"  ">>,#{revise=>true})),
    ?assertEqual({error,Advice},erm_codex_session:send(Q,<<>>,Flags)),
    ?assertEqual(History,run(Repo,["codex",Id,"--history"])),
    ?assertEqual([],requests(<<"thread/resume">>)),
    ?assertMatch([_],requests(<<"turn/start">>)),
    #{<<"verification">>:=[],<<"items">>:=[#{<<"candidate">>:=Candidate,<<"patch">>:=Patch}]} =
        run(Repo,["status"]),
    ?assertMatch(#{<<"status_label">>:=<<"Merge blocked">>},run(Repo,["hint",Id])),
    %% A deliberate edit in the same conversation remains possible.
    ok = erm_codex_session:send(Q,<<"fixture-beta">>,#{revise=>true}),
    ?assertEqual(Thread,queued(Repo,I,Q,<<"beta">>)).

changed_failure(Repo) ->
    I = #{<<"id">>:=Id} = new(Repo,"failure changes"),
    {P,_} = open(Repo,I),
    ok = erm_codex_session:send(P,<<"fixture-alpha">>),
    Thread = queued(Repo,I,P,<<"alpha">>),
    _ = record_review_error(Repo,Id,<<"Cannot merge overlapping text changes to apps/erm/a.md">>),
    close(P),
    {Q,#{<<"recovery">>:=Advice}} = open(Repo,I),
    ?assert(is_binary(Advice)),
    _ = record_review_error(Repo,Id,<<"Candidate verification failed">>),
    ok = erm_codex_session:refresh(Q),
    receive
        {erm_codex,Q,#{<<"type">>:=<<"state">>,<<"state">>:=<<"review">>,
                       <<"recovery">>:=null}} -> ok
    after ?WAIT -> error(merge_advice_stale)
    end,
    ok = erm_codex_session:send(Q,<<"fixture-beta">>,#{revise=>true,diagnostics=>true}),
    ?assertEqual(Thread,queued(Repo,I,Q,<<"beta">>)).
