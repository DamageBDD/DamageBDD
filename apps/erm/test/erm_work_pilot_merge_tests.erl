%% Real Git, ledger and Codex staging. The negative integration case uses
%% the production verifier. Positive checks use isolated recording doubles.
-module(erm_work_pilot_merge_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git,[git/2,oid/2]).
-import(erm_work_pilot_merge,[check/2,run/5]).

path_policy_test() ->
    [ ?assert(erm_work_pilot_merge:allowed(P)) || P <-
        [<<"apps/erm/README.md">>,<<"apps/erm/doc/layout.txt">>,<<"apps/demo/src/demo.erl">>,
         <<"apps/erm/src/erm_games_ui.erl">>,<<"apps/demo/docs/notes/index.rst">>]],
    [ ?assertNot(erm_work_pilot_merge:allowed(P)) || P <-
        [<<"apps/erm/src/demo.erl">>,<<"apps/demo/src/erm.erl">>,<<"apps/erm/test/example.erl">>,
         <<"apps/erm/src/erm_test_ui.erl">>,<<"apps/erm/src/erm_worker_ui.erl">>,
         <<"apps/erm/src/erm_work_pilot_ui.erl">>,<<"apps/erm/src/erm_release_ui.erl">>,
         <<"apps/erm/src/erm_verifier_ui.erl">>,<<"apps/erm/src/erm_wallet_view.erl">>,
         <<"apps/erm/src/erm_dm_ui.erl">>,<<"apps/erm/src/erm_crypto_ui.erl">>,
         <<"apps/btc/src/btc_ui.erl">>,<<"apps/ln/src/ln_view.erl">>,
         <<"apps/erm/src/erm_build_ui.erl">>,<<"apps/erm/src/erm_codex_ui.erl">>,
         <<"apps/erm/apps/erm/doc/README.md">>,<<"apps/erm/doc/../notes.md">>,
         <<"apps/erm/rebar.config">>,<<"apps/erm/doc/run.escript">>]].

pilot_test_() ->
    [{Name,{timeout,90,fun() -> fixture(Test) end}} ||
        {Name,Test} <- [{"immutable approval gates",fun guards/1},
                        {"integration fails closed",fun integration/1},
                        {"pilot proposal and local merge",fun isolated/1},
                        {"current main preview",fun drift/1},
                        {"sensitive and deleted paths",fun protected/1}]].

fixture(Test) ->
    Root = <<"/tmp/erm-pilot-merge-",(erm_work_os:key())/binary>>,
    Repo = filename:join(Root,<<"checkout">>),
    Env = [{"HOME",Root},{"XDG_STATE_HOME",filename:join(Root,<<"state">>)},
           {"XDG_CONFIG_HOME",filename:join(Root,<<"config">>)},
           {"ERM_WORK_DEPS",filename:join(Root,<<"missing">>)},{"ERM_WORK_MODEL",false}],
    Before = [{K,os:getenv(K)} || {K,_} <- Env],
    ok = file:make_dir(Root),
    try
        ok = file:change_mode(Root,8#700),
        lists:foreach(fun env/1,Env),
        [begin F=filename:join(Repo,P),ok=filelib:ensure_dir(F),ok=file:write_file(F,<<"old\n">>) end ||
            P <- [<<"apps/demo/README.md">>,<<"apps/demo/doc/change.md">>,<<"apps/demo/src/demo_worker_ui.erl">>]],
        git(Repo,["init","-qb","main"]),
        git(Repo,["config","user.name","Pilot test"]),
        git(Repo,["config","user.email","pilot@example.invalid"]),
        git(Repo,["add","apps"]),
        git(Repo,["commit","-qm","base"]),
        erm_work_trust:remember(Repo),
        Test(Repo)
    after
        lists:foreach(fun env/1,Before),
        ok = file:del_dir_r(Root)
    end.

env({K,false}) -> os:unsetenv(K);
env({K,V}) -> os:putenv(K,unicode:characters_to_list(V)).

get_item(Repo,Id) ->
    erm_work_store:with(Repo,true,fun(S) -> erm_work_store:resolve(S,Id) end).

stage(Repo,Path,What) ->
    Job = <<"pilot-",(erm_work_os:key())/binary>>,
    With = fun(F) -> erm_work_store:with(Repo,true,F) end,
    #{<<"id">>:=Id,<<"token">>:=Token,<<"base">>:=Base} =
        erm_work_flow:keyed(Repo,With,<<"pilot">>,<<"Pilot fixture">>,<<"apps/demo">>,null,Job,true),
    File = filename:join(Repo,Path),
    case What of delete -> ok = file:delete(File); _ -> ok = file:write_file(File,<<"new\n">>) end,
    Diff = erm_work_git:raw(Repo,["diff","--",Path]),
    git(Repo,["restore","--",Path]),
    Data = <<"X-ERM-Export: ",Token/binary,"\nX-ERM-Base: ",Base/binary,"\n\n",Diff/binary>>,
    erm_work_store:with(Repo,true,fun(S) ->
        I = erm_work_store:resolve(S,Id),
        Result = erm_work_inbox:codex(S,I,Data,undefined,false),
        B = erm_codex_store:binding(S,I),
        D = erm_codex_store:load(B),
        Event = Result#{<<"type">>=><<"result">>,<<"pilot">>=>true,<<"thread_id">>=><<"local-thread">>,<<"turn_id">>=><<"1">>},
        erm_codex_store:save(B,D#{thread:=<<"local-thread">>,history:=[Event]})
    end),
    Id.

pass(Repo,Id) ->
    #{<<"state">>:=<<"verified">>} = erm_work_auto:one_id(Repo,<<"eunit">>,fixture,Id,
        fun(R,Job,Main) ->
            erm_work_auto:verify_candidate(R,Job,Main,fun(_,_,_,Log) ->
                ok = file:write_file(Log,<<"passed">>), true
            end)
        end),
    get_item(Repo,Id).

candidate(Repo) -> pass(Repo,stage(Repo,<<"apps/demo/README.md">>,modify)).
enabled() -> true.

guards(Repo) ->
    #{<<"base">>:=Main,<<"id">>:=Id} = I = candidate(Repo),
    erm_work_store:with(Repo,true,fun(S) ->
        ?assertEqual(ok,check(S,I)),
        ?assertNot(erm_work_pilot_merge:owned(maps:remove(<<"pilot_id">>,I))),
        ?assertMatch({hold,_},check(S#{events:=[]},I)),
        ?assertMatch({hold,_},check(S#{inbox:=[]},I)),
        [begin J=maps:merge(I,Bad),?assertMatch({hold,_},check(S#{items:=[J]},J)) end || Bad <-
            [#{<<"profile">>=><<"compile">>},#{<<"security">>=><<"manual">>},#{<<"suspended">>=>true},
             #{<<"request_id">>=><<"unmanaged">>},#{<<"eunit_scope">>=><<"apps/erm">>},
             #{<<"auto_error">>=><<"Verification aborted">>},#{<<"codex_handoff">>=>#{}},
             #{<<"resolution">>=>#{<<"verified">>=>true}},#{<<"preview">>=>Main}]]
    end),
    ?assertMatch({error,_},run(Repo,I,Main,queue,fun enabled/0)),
    ?assertMatch({error,_},run(Repo,I,Main,accept,fun() -> false end)),
    ?assertMatch({error,_},run(Repo,I#{<<"updated">>:=0},Main,accept,fun enabled/0)),
    B = erm_codex_store:bind(Repo,Id),
    Lease = erm_codex_store:lease(B),
    try ?assertEqual(busy,run(Repo,I,Main,accept,fun enabled/0))
    after erm_codex_store:release(Lease) end,
    D = erm_codex_store:load(B),
    erm_codex_store:save(B,D#{history:=[#{<<"type">>=><<"user">>}]}),
    ?assertMatch({error,_},run(Repo,I,Main,accept,fun enabled/0)),
    erm_codex_store:save(B,D),
    File = filename:join(Repo,<<"untracked">>),
    ok = file:write_file(File,<<"mine">>),
    ?assertMatch({error,_},run(Repo,I,Main,accept,fun enabled/0)),
    ok = file:delete(File),
    erm_work_trust:forget(Repo),
    ?assertMatch({error,_},run(Repo,I,Main,accept,fun enabled/0)),
    ?assertEqual(I,get_item(Repo,Id)),
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)).

integration(Repo) ->
    #{<<"base">>:=Main,<<"id">>:=Id,<<"candidate">>:=C,<<"path">>:=Path} = I = candidate(Repo),
    ?assertEqual(ok,run(Repo,I,Main,accept,fun enabled/0)),
    ?assertEqual(C,oid(Path,<<"HEAD">>)),
    A = get_item(Repo,Id),
    ?assertEqual(<<"accepted">>,maps:get(<<"state">>,A)),
    ?assertMatch({error,_},run(Repo,I,Main,accept,fun enabled/0)),
    ?assertEqual(ok,run(Repo,A,Main,queue,fun enabled/0)),
    Q = get_item(Repo,Id),
    ?assertEqual(<<"queued">>,maps:get(<<"state">>,Q)),
    Home = erm_work_worker:home(Repo),
    Lock = filename:join(Home,<<"verify-item-",Id/binary,".lock">>),
    erm_work_os:lock(Lock,fun() -> ?assertEqual(busy,run(Repo,Q,Main,merge,fun enabled/0)) end),
    ?assertMatch({error,_},run(Repo,Q,Main,merge,fun enabled/0)),
    #{<<"state">>:=<<"queued">>,<<"integration">>:=Target,<<"profile">>:=null,
      <<"auto_error">>:=Reason,<<"auto_log">>:=Log} = F = get_item(Repo,Id),
    ?assert(is_binary(Reason) andalso byte_size(Reason) > 0),
    {ok,LogBytes} = file:read_file(Log),
    ?assertMatch({0,_},binary:match(LogBytes,<<"Candidate ",Target/binary,"  profile eunit  scope apps/demo">>)),
    ?assertEqual(<<Main/binary," ",C/binary>>,git(Repo,["show","-s","--format=%P",Target])),
    ?assertMatch({error,_},run(Repo,F,Main,merge,fun enabled/0)),
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)),
    ?assertEqual(<<>>,git(Repo,["status","--porcelain"])).

drift(Repo) ->
    Id = stage(Repo,<<"apps/demo/README.md">>,modify),
    git(Repo,["commit","--allow-empty","-qm","advanced"]),
    Main = oid(Repo,<<"HEAD">>),
    #{<<"preview">>:=P,<<"candidate">>:=C,<<"base">>:=Base} = I = pass(Repo,Id),
    ?assertNotEqual(P,C),
    ?assertEqual(ok,erm_work_store:with(Repo,true,fun(S) -> check(S,I) end)),
    ?assertMatch({error,_},run(Repo,I,Base,accept,fun enabled/0)),
    git(Repo,["commit","--allow-empty","-qm","moved again"]),
    ?assertMatch({error,_},run(Repo,I,Main,accept,fun enabled/0)),
    ?assertEqual(I,get_item(Repo,Id)).

protected(Repo) ->
    Main = oid(Repo,<<"HEAD">>),
    [begin
        I = pass(Repo,stage(Repo,Path,Op)),
        ?assertMatch({hold,_},erm_work_store:with(Repo,true,fun(S) -> check(S,I) end)),
        ?assertMatch({error,_},run(Repo,I,Main,accept,fun enabled/0))
    end || {Path,Op} <- [{<<"apps/demo/src/demo_worker_ui.erl">>,modify},{<<"apps/demo/doc/change.md">>,delete}]],
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)).

%% Never swap a verification module in the caller's VM. The child is
%% private to this temporary checkout, using stdio without distribution.
isolated(Repo) ->
    Dirs = lists:usort([filename:dirname(code:which(M)) || M <- [?MODULE,erm_work,ecai_semantic_merge]]),
    {ok,P,_} = peer:start_link(#{connection=>standard_io,args=>["+S","1:1","-pa"|Dirs]}),
    try ok = peer:call(P,erlang,apply,[fun resolved/1,[Repo]],60000)
    after peer:stop(P) end.

resolved(Repo) ->
    File = filename:join(filename:dirname(Repo),<<"erm_work_verify.erl">>),
    ok = file:write_file(File, <<
        "-module(erm_work_verify).\n-export([run_candidate/5]).\n"
        "run_candidate(Repo,C,<<\"eunit\">>,Log,<<\"apps/demo\">>) ->\n"
        "  C = erm_work_git:oid(Repo,C),\n"
        "  ok = file:write_file(Log,C,[exclusive]), true.\n">>, [exclusive]),
    {ok,erm_work_verify,Beam} = compile:noenv_file(binary_to_list(File),[binary,warnings_as_errors]),
    {module,erm_work_verify} = code:load_binary(erm_work_verify,binary_to_list(File),Beam),
    Path = <<"apps/demo/README.md">>,
    Id = stage(Repo,Path,modify),
    ok = file:write_file(filename:join(Repo,Path),<<"main\n">>),
    git(Repo,["commit","-qam","overlap"]),
    Main = oid(Repo,<<"HEAD">>),
    #{<<"state">>:=<<"review">>} = erm_work_auto:one_id(Repo,<<"eunit">>,fixture,Id,
        fun(R,Job,M) -> erm_work_auto:verify_candidate(R,Job,M,fun(_,_,_,_) -> true end) end),
    With = fun(F) -> erm_work_store:with(Repo,true,F) end,
    Before = With(fun erm_work_merge_memory:revision/1),
    B = erm_codex_store:bind(Repo,Id),
    #{history:=[Event]} = D = erm_codex_store:load(B),
    Proposal = Event#{<<"status">>:=<<"unchanged">>,<<"turn_id">>:=<<"2">>,<<"pilot_proposal">>=>true},
    erm_codex_store:save(B,D#{history:=[Event,Proposal]}),
    erm_work_auto:with_verifier(With,fun() ->
        With(fun(S) ->
            I = erm_work_store:resolve(S,Id),
            #{<<"pin">>:=Pin,<<"conflicts">>:=[#{<<"path">>:=Path}]} = erm_work_resolution:plan(S,I),
            erm_work_flow:verify_pilot_resolution(S,I,Pin,#{Path=><<"main and new\n">>})
        end)
    end),
    #{<<"resolution">>:=#{<<"pilot">>:=true,<<"automatic">>:=true,<<"verified">>:=true},
      <<"preview">>:=Preview,<<"auto_log">>:=First} = Verified = get_item(Repo,Id),
    ?assertEqual({ok,Preview},file:read_file(First)),
    ?assertEqual(ok,With(fun(S) -> check(S,Verified) end)),
    ok = run(Repo,Verified,Main,accept,fun enabled/0),
    ok = run(Repo,get_item(Repo,Id),Main,queue,fun enabled/0),
    ok = run(Repo,get_item(Repo,Id),Main,merge,fun enabled/0),
    #{<<"state">>:=<<"pending_learning">>,<<"integration">>:=Preview} = get_item(Repo,Id),
    ?assertEqual(Preview,oid(Repo,<<"HEAD">>)),
    ?assertEqual({ok,<<"main and new\n">>},file:read_file(filename:join(Repo,Path))),
    ?assertEqual(Before,With(fun erm_work_merge_memory:revision/1)),
    [First,Second] = With(fun(#{events:=Events}) ->
        [maps:get(<<"log">>,json:decode(Raw)) ||
            #{<<"action">>:=<<"verification">>,<<"detail">>:=Raw} <- Events]
    end),
    ?assertNotEqual(First,Second),
    ?assertEqual({ok,Preview},file:read_file(Second)),
    revoke_after_tests(Repo,Preview).

%% Operator pauses after scoped integration succeeds. Preserve the tested
%% commit and logs, but do not publish it or create a learning receipt.
revoke_after_tests(Repo,Main) ->
    #{<<"id">>:=Id} = I = pass(Repo,stage(Repo,<<"apps/demo/doc/change.md">>,modify)),
    ok = run(Repo,I,Main,accept,fun enabled/0),
    ok = run(Repo,get_item(Repo,Id),Main,queue,fun enabled/0),
    Notify = fun({merge,rechecking,Commit}) -> put(pause_after_verification,Commit);
                (_) -> ok end,
    Guard = fun() -> get(pause_after_verification) =:= undefined end,
    Result = erm_work_os:with_progress(Notify,fun() ->
        run(Repo,get_item(Repo,Id),Main,merge,Guard)
    end),
    ?assertMatch({error,_},Result),
    Target = erase(pause_after_verification),
    ?assert(is_binary(Target)),
    ?assertMatch(#{<<"state">>:=<<"queued">>,<<"integration">>:=Target},get_item(Repo,Id)),
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)),
    ?assertEqual(false,erm_work_store:with(Repo,true,fun(#{learning:=Jobs}) ->
        lists:any(fun(J) -> maps:get(<<"item">>,J) =:= Id end,Jobs)
    end)).
