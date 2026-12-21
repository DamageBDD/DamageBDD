-module(ecai_code_experience_tests).
-ifdef(TEST).
-define(INTEGRATION, true).
-export([exercise/1]).
-endif.
-include_lib("eunit/include/eunit.hrl").

-define(L,ecai_codebase_learning).
-define(X,ecai_code_experience).

missing_pin_test() ->
    ?assertEqual(undefined, ?X:advice(#{})),
    ?assertEqual(ok, ?X:record_verification(#{})).

-ifdef(INTEGRATION).
%% Real admission, real Git, real DETS, no shared application environment.
%% A disposable VM owns the named store. Never start the production release.
bridge_test_() -> {timeout,60,fun isolated/0}.

isolated() ->
    Temp = filename:absname(filename:join(os:getenv("TMPDIR","/tmp"),
        "ecai-experience-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(10))))),
    ok = file:make_dir(Temp),
    try
        Paths = lists:usort([filename:absname(filename:dirname(code:which(M))) ||
                             M <- [?MODULE,?X,ecai_verifier_observation_tests]]),
        Args = ["+S","1:1","+A","1","-noshell","-noinput","-no_dot_erlang","-pa"] ++
            Paths ++ ["-eval","[D]=init:get_plain_arguments(), ok=ecai_code_experience_tests:exercise(D), halt().",
                      "-extra",Temp],
        GitEnv = [{K,false} || K <- ["GIT_DIR","GIT_WORK_TREE","GIT_INDEX_FILE","GIT_COMMON_DIR",
                                       "GIT_OBJECT_DIRECTORY","GIT_ALTERNATE_OBJECT_DIRECTORIES"]],
        Port = open_port({spawn_executable,os:find_executable("erl")},
            [binary,exit_status,stderr_to_stdout,{cd,Temp},{args,Args},
             {env,[{"HOME",Temp},{"XDG_STATE_HOME",Temp},{"GIT_CONFIG_NOSYSTEM","1"},
                   {"GIT_CONFIG_GLOBAL","/dev/null"},{"ERL_CRASH_DUMP","/dev/null"}|GitEnv]}]),
        wait(Port,<<>>)
    after file:del_dir_r(Temp) end.

wait(P,B) ->
    receive
        {P,{data,Bytes}} -> wait(P,<<B/binary,Bytes/binary>>);
        {P,{exit_status,0}} -> ok;
        {P,{exit_status,N}} -> error({bridge_test_failed,N,B})
    after 50000 -> port_close(P), error({bridge_timeout,B})
    end.

git(Root,Args) ->
    {ok,Out} = ecai_repair_git:run(Root, ["-c","core.hooksPath=/dev/null",
        "-c","user.name=Example","-c","user.email=local@example.invalid",
        "-c","commit.gpgSign=false"|Args],5000),
    string:trim(Out).
commit(Root) ->
    git(Root,["add","-A"]),
    git(Root,["commit","-qm","revision"]),
    git(Root,["rev-parse","HEAD"]).
sha(B) -> binary:encode_hex(crypto:hash(sha256,B),lowercase).
trace(X,Y,R) -> [[X,<<"step">>,[],-1],[Y,<<"end">>,[],R]].

exercise(D) ->
    Repo = filename:join(D,"repo"),
    State = filename:join(D,"state"),
    Target = filename:join(Repo,"apps/erm/src/erm_tmux.erl"),
    ok = filelib:ensure_dir(Target),
    git(Repo,["init","-q","-b","main"]),
    Source = <<"-module(erm_tmux).\n">>,
    ok = file:write_file(Target,Source),
    Helper = filename:join(Repo,"test.erl"),
    ok = file:write_file(Helper,<<"v1">>),
    C = commit(Repo),
    Sha = sha(Source),
    %% No data from a deployed node should participate in this fixture.
    ok = application:set_env(ecai,test_system_state_root,State),
    ok = application:set_env(ecai,code_repo_root,Repo),
    ok = application:set_env(ecai,code_learning_branches,[]),
    ok = application:set_env(ecai,code_learning_require_clean_worktree,false),
    {error,disabled} = ?L:execution_open(#{}),
    ok = application:set_env(ecai,code_experience_enabled,true),
    {ok,FirstStore} = ecai_learning_store:start_link(#{state_root=>State}),
    {ok,Owner} = ?X:start_link(),
    Q = #{id => <<"first">>, traces => [trace(1,1,0),trace(2,1,0),trace(2,0,0)],
          tests => [[<<"one">>,0,[1,0]]]},
    Spec = #{application=>erm, module=>erm_tmux, base_commit=>C, source_sha256=>Sha,
             protocol=><<"fixture">>,profile_sha256=>sha(<<"v1">>),
             dependencies=>[<<"test.erl">>],request=>Q,bins=>[[2,0,8]],
             profiles=>[[<<"one">>,<<"first">>]]},
    {error,stale_source} = ?L:execution_open(Spec#{source_sha256=>sha(<<"wrong">>)}),
    {ok,#{session:=S,cache:=miss}} = ?L:execution_open(Spec),
    {error,busy} = ?L:execution_open(Spec),
    {error,incomplete} = ?L:execution_finish(S),
    {ok,#{receipt:=Receipt,id:=Id},_} = ?L:execution_next(S,[<<"one">>]),
    Parent = self(),
    spawn(fun() -> Parent ! {foreign,?L:execution_abort(S)} end),
    receive {foreign,{error,invalid_session}} -> ok after 3000 -> error(owner) end,
    {error,invalid_receipt} = ?L:execution_observe(S,<<"bogus">>,trace(1,0,7)),
    {ok,_} = ?L:execution_observe(S,Receipt,trace(1,0,7)),
    {error,invalid_receipt} = ?L:execution_observe(S,Receipt,trace(1,0,7)),
    done = ?L:execution_next(S,[]),
    {ok,#{changed:=1,wrong:=1,summary:=published}} = ?L:execution_finish(S),
    <<"one">> = Id,
    {error,invalid_session} = ?L:execution_open(Spec),
    Context = #{application=>erm,module=>erm_tmux,base_commit=>C,
                analysis=>#{source_sha256=>Sha}},
    #{latest_trace_batch:=#{changed:=1,wrong:=1}} = ?X:advice(Context),
    undefined = ?X:advice(Context#{module=>some_other_module}),
    exercise_feedback(State,Context,C,Sha),
    ok = gen_server:stop(Owner),
    ok = ecai_learning_store:stop(),
    ?assertNot(is_process_alive(FirstStore)),
    ?assertEqual(undefined, whereis(ecai_learning_store)),
    {ok,ReopenedStore} = ecai_learning_store:start_link(#{state_root=>State}),
    ?assertNotEqual(FirstStore, ReopenedStore),
    {ok,Restart} = ?X:start_link(),
    #{observed_verifier_outcomes:=#{eunit_failed:=1}} = ?X:advice(Context),
    git(Repo,["checkout","-qb","develop"]),
    {error,main_required} = ?L:execution_open(Spec),
    undefined = ?X:advice(Context),
    git(Repo,["checkout","-q","main"]),
    ok = file:write_file(filename:join(Repo,"other.txt"),<<"unrelated">>),
    {error,dirty_worktree} = ?L:execution_open(Spec),
    C2 = commit(Repo),
    undefined = ?X:advice(Context),
    Next = Spec#{base_commit=>C2,request=>Q#{id=><<"next">>,tests=>[[Id,0,[3,1]]]}},
    {ok,#{session:=S2,cache:={hit,1}}} = ?L:execution_open(Next),
    {ok,#{receipt:=R2},_} = ?L:execution_next(S2,[Id]),
    {ok,_} = ?L:execution_observe(S2,R2,trace(3,1,0)),
    ok = file:write_file(Helper,<<"v2">>),
    C3 = commit(Repo),
    {error,stale_base} = ?L:execution_finish(S2),
    {error,stale_commit} = ?L:execution_open(Next),
    Third = Spec#{base_commit=>C3},
    {ok,#{session:=S3,cache:=miss}} = ?L:execution_open(Third),
    ok = ?L:execution_abort(S3),
    {Kid,M} = spawn_monitor(fun() ->
        {ok,#{cache:=miss}} = ?L:execution_open(Third)
    end),
    receive {'DOWN',M,process,Kid,normal} -> ok after 5000 -> error(no_exit) end,
    idle(30),
    ok = gen_server:stop(Restart),
    ok = ecai_learning_store:stop(),
    ?assertNot(is_process_alive(ReopenedStore)).

idle(0) -> error(abandoned_run);
idle(N) ->
    case ?L:execution_status() of
        #{active:=false} -> ok;
        _ -> timer:sleep(10),idle(N-1)
    end.

exercise_feedback(State,Context,C,Sha) ->
    %% Deliberately unavailable external snapshot destination. The existing
    %% worker uses the live DETS store for attribution, not the JSON export.
    Blocked = filename:join(State,"file"),
    ok = file:write_file(Blocked,<<"no directory">>),
    Opts = #{state_root=>Blocked},
    Fixture = ecai_verifier_observation_tests:fixture(eunit_failed,C,Sha),
    R = Fixture#{fingerprint=><<"issue">>,finding_version=><<"1">>},
    {error,stale_worker_owner} = ecai_patch_worker:persist_repair(R,
            Opts#{worker_id=>{<<"issue">>,<<"1">>}}),
    #{observed_verifier_outcomes:=V0} = ?X:advice(Context),
    0 = map_size(V0),
    {ok,#{status:=failed}} = ecai_patch_worker:persist_repair(R,Opts),
    {ok,_} = ecai_patch_worker:persist_repair(R,Opts),
    #{execution_advice:=Hint} = ecai_patch_worker:compact_patch_context(Context),
    #{authority:=advisory, full_verification_required:=true,
      observed_verifier_outcomes:=#{eunit_failed:=1}} = Hint,
    Hint = ecai_code_repair:execution_advice(erm,erm_tmux,C,Sha),
    nomatch = binary:match(term_to_binary(Hint),<<"PRIVATE CONTENT">>),
    ok = application:set_env(ecai,code_experience_enabled,false),
    false = maps:is_key(execution_advice, ecai_patch_worker:compact_patch_context(Context)),
    ok = application:set_env(ecai,code_experience_enabled,true).
-endif.
