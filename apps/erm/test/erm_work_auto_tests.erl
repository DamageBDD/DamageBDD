%% Real native requests, Git objects, exported archives and downloaded files.
%% No network, GTK, assistant or successful sandbox build is needed.
-module(erm_work_auto_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git, [git/2, oid/2]).
-export([init/1]).
-define(EXAMPLE, <<"apps/erm/example">>).

automation_test_() ->
    [{Label,{timeout,30,fun() -> fixture(Test) end}} || {Label,Test} <- [
        {"scope expansion preserves journal and supersedes old export",fun expand_scope/1},
        {"parallel sessions with the same title and base", fun parallel/1},
        {"concurrent identical request IDs return one durable session",fun keyed_sessions/1},
        {"interrupted reservation recovers without a duplicate",fun keyed_recover/1},
        {"resume and explicit duplicate import are idempotent",fun resume_workflow/1},
        {"archive publication does not hold ledger or overwrite other items",fun detached_archive/1},
        {"timed-out archive publication leaves a resumable item and no orphan",fun archive_timeout/1},
        {"ledger timeout migrates, persists and bounds contention",fun ledger_timeout/1},
        {"stale or contradictory routing evidence", fun invalid/1},
        {"concatenated downloads cannot route to the first session", fun concatenated/1},
        {"token filename fallback and unrelated downloads", fun by_name/1},
        {"competing replacements require explicit review", fun competing/1},
        {"identical bytes tagged for different sessions", fun ambiguous_filename/1},
        {"competing downloads across background batches", fun split_polls/1},
        {"main drift uses ECAI before verification can pass", fun drift/1},
        {"a bad reply cannot block an independent session", fun isolated/1},
        {"offline verification failure leaves the task in review", fun offline/1},
        {"background polls settle then dispatch a worker", fun polling/1},
        {"watch reports failed checks with logs once", fun failure_report/1},
        {"watch keeps both outcomes across retries between polls", fun report_retry/1},
        {"abort queued verification without stopping the queue", fun queued_abort/1},
        {"abort a running verifier across workers and release its lease", fun running_abort/1},
        {"a late success cannot publish over an aborted and retried job", fun late_success/1},
        {"interrupted automatic verification reruns from durable candidate", fun interrupted/1},
        {"observer cannot start or mutate a worker", fun observer/1},
        {"trusted repos start inside ERM and stop persistently", fun embedded/1},
        {"independent repo queues, deduplicated linked trees", fun multiple/1},
        {"supervised scanner restarts independently of its job", fun supervised/1},
        {"hard exit in a live VM releases its verifier lease", fun killed_owner/1},
        {"parallel item leases isolate live attempts, crashes and manual verification",fun pool_parallel/1},
        {"supervised pool admits two distinct jobs and drains",fun pool_supervised/1},
        {"fail-fast mode persists and preserves other pool settings",fun verification_mode/1},
        {"verification strategy persists independently of failure policy",fun verification_strategy/1},
        {"merge-first tests only current main plus candidate and pins policy",fun merge_first/1},
        {"merge-first same base verifies exactly once",fun merge_first_same/1},
        {"merge-first conflict blocks every test and manual verification",fun merge_first_conflict/1},
        {"merge-first failure retains the tested preview and its log",fun merge_first_failed/1},
        {"merge-first requeues if main advances during the attempt",fun merge_first_stale/1},
        {"merge-first manual check uses private preview",fun merge_first_manual/1},
        {"candidate-first still stops before preview on original failure",fun candidate_first_failure/1},
        {"bulk baseline retry is selective, durable and merge-first",fun baseline_retry/1},
        {"service startup reconciles stale failures automatically",fun baseline_service/1},
        {"blocked sweep checks all items once and restores queued approvals",fun blocked_sweep/1},
        {"blocked sweep revisits legacy holds and current conflicts on a new main",fun blocked_backlog/1},
        {"blocked sweep retries failed approved previews only after main advances",fun blocked_approved_retry/1},
        {"blocked sweep holds real overlaps until main changes",fun blocked_changes/1},
        {"blocked sweep respects chat, manual work and batch locks",fun blocked_locks/1},
        {"baseline retry detects conflicts before running any tests",fun baseline_conflict/1},
        {"main rewind does not auto-retry",fun baseline_rewind/1},
        {"failed in-flight older baseline is retryable",fun baseline_inflight/1},
        {"candidate-first failure before preview retries the untested current main",fun baseline_unreached/1},
        {"failed attempt releases its lease while another verifier continues",fun pool_failure_isolated/1},
        {"forgetting a checkout revokes automatic intake", fun forgotten/1}
    ]].

%% Manual ticks in the routing tests use an empty job supervisor. The
%% lifecycle cases below run the production supervisor and discovery loop.
init(jobs) -> {ok,{#{strategy=>one_for_one},[]}}.

tick(Repo,Cursor,Profile) ->
    Service = #{repo=>Repo,profile=>Profile,supervisor=>whereis(erm_test_jobs),owner=>fixture},
    erm_work_auto:service_tick(Service,Cursor,false).

%% Keep the child at the claim gate until it is monitored. A fast check can
%% otherwise finish before the pool has even collected its active job list.
tick_worker(Repo,Cursor,Profile) ->
    Gate = filename:join(erm_work_worker:home(Repo),<<"verify-queue.lock">>),
    {Tick,Pid,Ref} = erm_work_os:lock(Gate,fun() ->
        {_,#{worker:=Worker,pool:=Pool}} = Result = tick(Repo,Cursor,Profile),
        ?assertMatch(#{<<"admission">>:= <<"ready">>,<<"active">>:=1},Pool),
        ?assert(is_pid(Worker)),
        {Result,Worker,monitor(process,Worker)}
    end),
    receive
        {'DOWN',Ref,process,Pid,normal} -> Tick;
        {'DOWN',Ref,process,Pid,Why} -> error({verifier_exit,Why})
    after 10000 -> error(verifier_timeout) end.

fixture(Test) ->
    Root = <<"/tmp/erm automatic ",(erm_work_os:key())/binary>>,
    Repo = filename:join(Root, <<"main checkout">>),
    Inbox = filename:join(Root, <<"incoming downloads">>),
    Env = [{"HOME",Root}, {"XDG_STATE_HOME",filename:join(Root,<<"state">>)},
           {"XDG_CONFIG_HOME",filename:join(Root,<<"config">>)},
           {"ERM_WORK_ECAI",filename:join(Root,<<"missing-snapshot">>)},
           {"ERM_WORK_MODEL",false}, {"ERM_WORK_DOWNLOADS",Inbox},
           {"ERM_WORK_POLL_MS","200"}, {"ERM_WORK_SCAN_LIMIT",false}, {"ERM_WORK_SCAN_MIB",false},
           {"ERM_WORK_DEPS",filename:join(Root,<<"missing-deps">>)}],
    Old = [{K,os:getenv(K)} || {K,_} <- Env],
    ok = erm_work_os:mkdir(Root),
    {ok,Jobs} = supervisor:start_link({local,erm_test_jobs},?MODULE,jobs),
    unlink(Jobs),
    try
        lists:foreach(fun env/1,Env),
        ok = file:make_dir(Repo),
        ok = file:make_dir(Inbox),
        git(Repo,["init","-qb","main"]),
        git(Repo,["config","user.name","Workbench fixture"]),
        git(Repo,["config","user.email","fixture@example.invalid"]),
        git(Repo,["config","commit.gpgsign","false"]),
        lists:foreach(fun(Path) ->
            Absolute = filename:join(Repo,Path),
            ok = filelib:ensure_dir(Absolute),
            ok = file:write_file(Absolute,<<"before\n">>)
        end,[?EXAMPLE,<<"apps/damage/example">>]),
        git(Repo,["add","apps"]),
        git(Repo,["commit","-qm","base"]),
        Head = oid(Repo,<<"HEAD">>),
        {ok,#{<<"trusted">> := Repo}} = erm_work:request(["trust",Repo]),
        Expected = case Test(Repo) of {advanced,NewHead} -> NewHead; _ -> Head end,
        ?assertEqual(Expected,oid(Repo,<<"HEAD">>)),
        ?assertEqual(<<>>,git(Repo,["status","--porcelain"]))
    after
        gen_server:stop(Jobs),
        lists:foreach(fun env/1,Old),
        ok = file:del_dir_r(Root)
    end.

env({K,false}) -> os:unsetenv(K);
env({K,V}) -> os:putenv(K,unicode:characters_to_list(V)).

request(Repo,Args) -> erm_work:request(["--repo",Repo|Args]).

run(Repo,Args) ->
    {ok,Result} = request(Repo,Args),
    _ = json:encode(Result),
    Result.

session(Repo,Title) ->
    #{<<"state">> := <<"exported">>, <<"token">> := Token, <<"base">> := Head,
      <<"archive">> := File} = Item = run(Repo,["session",Title,"--app","erm"]),
    {ok,Rows} = erl_tar:extract(File,[memory,compressed]),
    M = maps:from_list(Rows),
    ItemId = id(Item),
    Name = name(Item),
    ?assertMatch(#{<<"token">> := Token, <<"base">> := Head, <<"scope">> := <<"apps/erm">>,
                   <<"item">> := ItemId, <<"reply">> := Name, <<"target">> := <<"main">>},
                 json:decode(maps:get("ERM-WORKITEM.json",M))),
    ?assertNotEqual(nomatch,binary:match(maps:get("REQUEST.md",M),Token)),
    ?assertNotEqual(nomatch,binary:match(maps:get("REQUEST.md",M),Name)),
    ?assertEqual(<<"before\n">>,maps:get("apps/erm/example",M)),
    ?assertNot(maps:is_key("apps/damage/example",M)),
    Item.

expand_scope(Repo) ->
    A = session(Repo,<<"scope migration">>),
    Id = id(A),
    Binding = erm_codex_store:bind(Repo,Id),
    D = erm_codex_store:load(Binding),
    Saved = erm_codex_store:save(Binding,D#{thread:=<<"existing-thread">>,
        account:=<<"account">>,history:=[#{<<"text">>=><<"earlier turn">>}]}),
    ?assertMatch({error,_},request(Repo,["scope",Id,"--scope","apps/damage"])),
    New = run(Repo,["scope",Id,"--scope","apps/erm,apps/damage"]),
    ?assertEqual(Id,id(New)),
    ?assertEqual(<<"apps/erm,apps/damage">>,maps:get(<<"scope">>,New)),
    Next = erm_codex_store:bind(Repo,Id),
    ?assertNotEqual(maps:get(token,Binding),maps:get(token,Next)),
    ?assertEqual(Saved#{token:=maps:get(token,Next)},erm_codex_store:load(Next)),
    ?assertEqual(Saved,erm_codex_store:load(Binding)),
    {ok,Rows} = erl_tar:extract(maps:get(<<"archive">>,New),[memory,compressed]),
    ?assertEqual(<<"before\n">>,maps:get("apps/damage/example",maps:from_list(Rows))).

id(#{<<"id">> := Id}) -> Id.
name(#{<<"token">> := T}) -> <<"erm-",T/binary,".patch">>.

headers(#{<<"token">> := T, <<"base">> := B}) ->
    <<"X-ERM-Export: ",T/binary,"\nX-ERM-Base: ",B/binary,"\n\n">>.

diff(Path,Value) ->
    iolist_to_binary(["diff --git a/",Path," b/",Path,"\n--- a/",Path,"\n+++ b/",Path,
                      "\n@@ -1 +1 @@\n-before\n+",Value,"\n"]).

reply(Item, Value) -> iolist_to_binary([headers(Item),diff(?EXAMPLE,Value)]).

download(Name,Bytes) ->
    Path = filename:join(erm_work_watch:directory(),Name),
    ok = file:write_file(Path,Bytes,[exclusive]),
    Path.

item(Repo,Item) ->
    #{<<"items">> := Items} = run(Repo,["status"]),
    [Match] = [I || I <- Items, id(I) =:= id(Item)],
    Match.

state(Repo,Item) -> maps:get(<<"state">>,item(Repo,Item)).
history(Repo,Item) -> maps:get(<<"events">>,run(Repo,["history",id(Item)])).
inbox(Repo) -> maps:get(<<"inbox">>,run(Repo,["inbox"])).
check(Repo) -> erm_work_auto:once(Repo,<<"check">>).

untouched(#{<<"path">> := Path, <<"base">> := Base}) ->
    ?assertEqual(Base,oid(Path,<<"HEAD">>)),
    ?assertEqual(<<>>,git(Path,["status","--porcelain"])),
    ?assertEqual({ok,<<"before\n">>},file:read_file(filename:join(Path,?EXAMPLE))).

keyed_args(Key) -> ["session","same title","--app","erm","--request-id",Key].

keyed_sessions(Repo) ->
    Parent=self(), Args=keyed_args("logical-session-1"),
    Start=fun()->spawn_monitor(fun()->Parent!{session_result,self(),request(Repo,Args)} end) end,
    {A,RA}=Start(), {B,RB}=Start(),
    Get=fun(P)->receive {session_result,P,{ok,Result}}->Result after 10000->error(no_session) end end,
    First=Get(A), Second=Get(B),
    receive {'DOWN',RA,process,A,normal}->ok after 2000->error(no_exit) end,
    receive {'DOWN',RB,process,B,normal}->ok after 2000->error(no_exit) end,
    ?assertEqual(maps:with([<<"id">>,<<"token">>,<<"archive">>,<<"base">>],First),
                 maps:with([<<"id">>,<<"token">>,<<"archive">>,<<"base">>],Second)),
    ?assertEqual(<<"logical-session-1">>,maps:get(<<"request_id">>,First)),
    ?assertMatch(#{<<"items">>:=[_]},run(Repo,["status"])),
    ?assertMatch({error,_},request(Repo,["session","different description","--app","erm","--request-id","logical-session-1"])),
    ?assertMatch({error,_},request(Repo,["session","same title","--app","damage","--request-id","logical-session-1"])),
    ?assertMatch({error,_},request(Repo,keyed_args("../unsafe"))),
    Independent=run(Repo,keyed_args("logical-session-2")),
    ?assertNotEqual(id(First),id(Independent)),
    ?assertEqual(id(First),id(run(Repo,Args))),
    untouched(First), untouched(Independent).

keyed_recover(Repo) ->
    Key = <<"recovery-key">>, Text = <<"same title">>, Scope = <<"apps/erm">>,
    Hash=erm_work_flow:request_digest(<<"session">>,Text,Scope,null),
    %% Simulate a process dying after the durable reserve but before creating
    %% its worktree or archive. The retry must return the recorded identity.
    Pending=erm_work_store:with(Repo,true,fun(S)->
        {_,I}=erm_work_store:reserve(S,Text,Scope,null,null,
            #{<<"request_id">>=>Key,<<"request_digest">>=>Hash}), I
    end),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"new main\n">>),
    Recovered=run(Repo,keyed_args(Key)),
    ?assertEqual(id(Pending),id(Recovered)),
    ?assertEqual(maps:get(<<"base">>,Pending),maps:get(<<"base">>,Recovered)),
    ?assertEqual(<<"exported">>,maps:get(<<"state">>,Recovered)),
    ?assert(filelib:is_regular(maps:get(<<"archive">>,Recovered))),
    ?assertMatch(#{<<"items">>:=[_]},run(Repo,["status"])),
    untouched(Recovered), {advanced,Main}.

resume_workflow(Repo) ->
    A=run(Repo,keyed_args("resume-key")),
    Id=id(A), Patch=download(name(A),reply(A,<<"resume patch">>)),
    B=run(Repo,keyed_args("other-key")),
    #{<<"state">>:=<<"received">>}=Received=run(Repo,["import",Patch,"--to",Id]),
    ?assertEqual(Received,run(Repo,["import",Patch,"--to",Id])),
    ?assertMatch({error,_},request(Repo,["import",Patch,"--to",id(B)])),
    ?assertMatch({error,_},request(Repo,["import",Patch])),
    #{<<"state">>:=<<"verification_queued">>,<<"candidate">>:=Commit,
       <<"verification_order">>:=Order}=run(Repo,["resume",Id,"--patch",Patch]),
    ?assertMatch(#{<<"state">>:=<<"verification_queued">>,<<"candidate">>:=Commit,<<"verification_order">>:=Order},
        run(Repo,["resume",Id,"--patch",Patch])),
    ?assertEqual(id(A),id(run(Repo,keyed_args("resume-key")))),
    ?assertEqual(1,length([ok || #{<<"action">>:=<<"retry_verification">>}<-history(Repo,A)])),
    ?assertMatch(#{<<"state">>:=<<"checked">>},erm_work_auto:one_id(Repo,<<"check">>,fixture,Id)),
    ?assertMatch(#{<<"state">>:=<<"checked">>},run(Repo,["resume",Id,"--patch",Patch])),
    run(Repo,["retry",Id]),
    ?assertMatch(#{<<"state">>:=<<"review">>},
        erm_work_auto:one_id(Repo,<<"eunit">>,fixture,Id,fun(_,_,_)->throw({work_error,<<"failed">>}) end)),
    ?assertMatch(#{<<"state">>:=<<"review">>},run(Repo,["resume",Id,"--patch",Patch])),
    ?assertEqual(2,length([ok || #{<<"action">>:=<<"retry_verification">>}<-history(Repo,A)])),
    untouched(A), untouched(B).

detached_archive(Repo) ->
    A=run(Repo,["new","archive test","--app","erm","--request-id","archive-key"]),
    With=fun(F)->erm_work_store:with(Repo,true,F) end,
    Context=With(fun(S)->S end), Raw=erm_work_store:resolve(Context,id(A)),
    Parent=self(),
    {P,Ref}=spawn_monitor(fun()->
        R=erm_work_flow:keyed_export(With,Context,Raw,fun(Build)->
            Parent!{building,self()},receive continue->Build() after 5000->error(blocked) end
        end),
        Parent!{done,self(),R}
    end),
    receive {building,P}->ok after 3000->error(no_archive) end,
    B=run(Repo,keyed_args("independent")),
    P!continue,
    receive {done,P,#{<<"state">>:=<<"exported">>}}->ok after 5000->error(no_export) end,
    receive {'DOWN',Ref,process,P,normal}->ok after 1000->error(no_exit) end,
    ?assertEqual(<<"exported">>,state(Repo,A)),
    ?assertEqual(<<"exported">>,state(Repo,B)),
    untouched(A),untouched(B).

archive_timeout(Repo) ->
    A=run(Repo,["new","archive timeout","--app","erm","--request-id","archive-timeout-key"]),
    Home=erm_work_worker:home(Repo),
    run(Repo,["worker","pool","--workers","1","--schedulers","4","--lock-timeout-ms","100"]),
    With=fun(F)->erm_work_store:with(Repo,true,F) end,
    Context=With(fun(S)->S end), Raw=erm_work_store:resolve(Context,id(A)),
    Parent=self(), Path=filename:join(Home,<<"native.lock">>),
    try
        ?assertThrow({work_error,_},erm_work_flow:keyed_export(With,Context,Raw,fun(Build)->
            Archive={_,_,_,Dest,_,_}=Build(),
            put(archive_timeout_dest,Dest),
            {Holder,Ref}=spawn_monitor(fun()->erm_work_os:lock(Path,fun()->
                Parent!{locked,self()},receive unlock->ok after 3000->error(timeout) end
            end) end),
            put(archive_timeout_holder,{Holder,Ref}),
            receive {locked,Holder}->Archive after 2000->error(no_lock) end
        end)),
        ?assertNot(filelib:is_regular(erase(archive_timeout_dest)))
    after
        case erase(archive_timeout_holder) of
            {H,R}->H!unlock,receive {'DOWN',R,process,H,normal}->ok after 2000->error(no_release) end;
            _->ok
        end
    end,
    ?assertEqual(<<"active">>,state(Repo,A)),
    ?assertMatch(#{<<"state">>:=<<"exported">>},run(Repo,["resume",id(A)])),
    ?assertMatch(#{<<"items">>:=[_]},run(Repo,["status"])),
    untouched(A).

ledger_timeout(Repo) ->
    Home=erm_work_worker:home(Repo),
    ?assertEqual(30000,maps:get(lock_timeout_ms,erm_work_pool:settings(Home))),
    ok=erm_work_os:atomic_write(erm_work_worker:path(Home,<<"pool.json">>),json:encode(#{max_workers=>2,schedulers=>6})),
    ?assertEqual(30000,maps:get(lock_timeout_ms,erm_work_pool:settings(Home))),
    Set=fun(T)->run(Repo,["worker","pool","--workers","2","--schedulers","6","--lock-timeout-ms",T]) end,
    ?assertMatch(#{<<"lock_timeout_ms">>:=100},Set("100")),
    ?assertMatch({error,_},request(Repo,["worker","pool","--workers","2","--schedulers","6","--lock-timeout-ms","99"])),
    ?assertMatch({error,_},request(Repo,["worker","status","--lock-timeout-ms","100"])),
    ?assertMatch(#{<<"lock_timeout_ms">>:=100},run(Repo,["worker","pool","--workers","2","--schedulers","6"])),
    Path=filename:join(Home,<<"native.lock">>), Parent=self(),
    Hold=fun(Release)->spawn_monitor(fun()->erm_work_os:lock(Path,fun()->
        Parent!{locked,self()},receive unlock->ok after Release->ok end end) end) end,
    {P,R}=Hold(10000),
    receive {locked,P}->ok after 2000->error(no_lock) end,
    {error,Why}=request(Repo,keyed_args("timeout-key")),
    ?assertMatch(<<"Workbench is busy.",_/binary>>,Why),
    ?assertNotEqual(nomatch,binary:match(Why,<<"owner ">>)),
    P!unlock, receive {'DOWN',R,process,P,normal}->ok after 2000->error(no_release) end,
    ?assertMatch(#{<<"items">>:=[]},run(Repo,["status"])),
    ?assertMatch(#{<<"lock_timeout_ms">>:=1000},Set("1000")),
    {P2,R2}=Hold(350),
    receive {locked,P2}->ok after 2000->error(no_lock) end,
    A=run(Repo,keyed_args("timeout-key")),
    receive {'DOWN',R2,process,P2,normal}->ok after 2000->error(no_release) end,
    ?assertEqual(id(A),id(run(Repo,keyed_args("timeout-key")))),
    ?assertMatch(#{<<"pool">>:=#{<<"lock_timeout_ms">>:=1000}},run(Repo,["worker","status"])),
    untouched(A).

parallel(Repo) ->
    A = session(Repo,"fix the same panel"),
    B = session(Repo,"fix the same panel"),
    ?assertEqual(maps:get(<<"base">>,A),maps:get(<<"base">>,B)),
    [?assertNotEqual(maps:get(K,A),maps:get(K,B)) ||
        K <- [<<"token">>,<<"branch">>,<<"path">>,<<"id">>,<<"archive">>]],
    %% One reply arrives twice under unrelated browser filenames.
    ABin = reply(A,<<"alpha">>),
    BBin = reply(B,<<"beta">>),
    First = download(<<"a.patch">>,BBin),
    Copy = download(<<"a (1).patch">>,BBin),
    Last = download(<<"z.diff">>,ABin),
    run(Repo,["scan"]),
    lists:foreach(fun({I,Bytes}) ->
        Row = item(Repo,I),
        ?assertEqual(<<"verification_queued">>,maps:get(<<"state">>,Row)),
        ?assertEqual(erm_work_os:digest(Bytes),maps:get(<<"patch">>,Row)),
        ?assertMatch({error,_},request(Repo,["accept",id(I)])),
        untouched(I)
    end,[{A,ABin},{B,BBin}]),
    ?assertEqual([],inbox(Repo)),
    %% A new invocation must consume the durable queue without its downloads.
    [ok = file:delete(P) || P <- [First,Copy,Last]],
    check(Repo),
    lists:foreach(fun({I,Expected,Other}) ->
        ?assertEqual(<<"checked">>,state(Repo,I)),
        #{<<"diff">> := Diff} = run(Repo,["review",id(I)]),
        ?assertNotEqual(nomatch,binary:match(Diff,Expected)),
        ?assertEqual(nomatch,binary:match(Diff,Other)),
        untouched(I)
    end,[{A,<<"+alpha">>,<<"+beta">>},{B,<<"+beta">>,<<"+alpha">>}]),
    Before = [history(Repo,I) || I <- [A,B]],
    download(<<"another name.patch">>,ABin),
    check(Repo),
    ?assertEqual(Before,[history(Repo,I) || I <- [A,B]]),
    ?assertEqual([],inbox(Repo)).

invalid(Repo) ->
    Old = session(Repo,"first request"),
    A = run(Repo,["export",id(Old)]),
    B = session(Repo,"different request"),
    TA = maps:get(<<"token">>,A),
    Wrong = A#{<<"base">> := binary:copy(<<"0">>,40)},
    Malformed = iolist_to_binary(["X-ERM-Export: ", TA, "\n",reply(A,<<"duplicate">>)]),
    Files = [{<<"expired.patch">>,reply(Old,<<"stale">>)},
             {<<"base.patch">>,reply(Wrong,<<"wrong">>)},
             {<<"malformed.patch">>,Malformed},
             {name(B),reply(A,<<"contradiction">>)}],
    [download(N,Data) || {N,Data} <- Files],
    run(Repo,["scan"]),
    ?assertEqual([<<"exported">>,<<"exported">>],[state(Repo,I) || I <- [A,B]]),
    ?assertEqual(lists:sort([erm_work_os:digest(D) || {_,D} <- Files]),
                 lists:sort([maps:get(<<"digest">>,P) || P <- inbox(Repo)])),
    [untouched(I) || I <- [A,B]].

concatenated(Repo) ->
    A = session(Repo,"first"),
    B = session(Repo,"second"),
    Extra = [headers(B),diff(<<"apps/erm/second">>,<<"another change">>)],
    download(<<"combined.patch">>,[reply(A,<<"first change">>),Extra]),
    download(name(B),[diff(?EXAMPLE,<<"name only">>),headers(A)]),
    run(Repo,["scan"]),
    ?assertEqual(2,length(inbox(Repo))),
    ?assertEqual([<<"exported">>,<<"exported">>],[state(Repo,I) || I <- [A,B]]),
    %% Legitimate source text within a diff is never a control header.
    download(<<"valid.patch">>,reply(A,<<"X-ERM-Export: an example">>)),
    run(Repo,["scan"]),
    ?assertEqual(<<"verification_queued">>,state(Repo,A)),
    untouched(A), untouched(B).

by_name(Repo) ->
    A = session(Repo,"A"),
    B = session(Repo,"B"),
    download(<<"unrelated.patch">>,diff(?EXAMPLE,<<"do not associate">>)),
    download(<<"incomplete.patch.part">>,reply(B,<<"not complete">>)),
    download(name(A),diff(?EXAMPLE,<<"exact token">>)),
    check(Repo),
    ?assertEqual(<<"checked">>,state(Repo,A)),
    ?assertEqual(<<"exported">>,state(Repo,B)),
    ?assertEqual([],inbox(Repo)),
    untouched(A), untouched(B).

competing(Repo) ->
    os:putenv("ERM_WORK_SCAN_LIMIT","1"),
    A = session(Repo,"needs one review"),
    [download(Name,reply(A,Value)) || {Name,Value} <- [
        {<<"first.patch">>,<<"first replacement">>},
        {<<"second.patch">>,<<"second replacement">>}]],
    run(Repo,["scan"]),
    ?assertEqual(<<"exported">>,state(Repo,A)),
    ?assertEqual(2,length(inbox(Repo))),
    untouched(A).

ambiguous_filename(Repo) ->
    os:putenv("ERM_WORK_SCAN_LIMIT","1"),
    A = session(Repo,"first token"),
    B = session(Repo,"second token"),
    Data = diff(?EXAMPLE,<<"same unlabelled bytes">>),
    [download(name(I),Data) || I <- [A,B]],
    run(Repo,["scan"]),
    ?assertEqual([<<"exported">>,<<"exported">>],[state(Repo,I) || I <- [A,B]]),
    [#{<<"digest">> := Held}] = inbox(Repo),
    ?assertEqual(erm_work_os:digest(Data),Held),
    untouched(A), untouched(B).

split_polls(Repo) ->
    os:putenv("ERM_WORK_SCAN_LIMIT","1"),
    A = session(Repo,"two replies"),
    B = session(Repo,"duplicate"),
    C = session(Repo,"different label"),
    [download(name(I),diff(?EXAMPLE,<<"duplicate bytes">>)) || I <- [B,C]],
    download(<<"first.diff">>,reply(A,<<"one">>)),
    download(<<"second.patch">>,reply(A,<<"two">>)),
    lists:foldl(fun(_,S) ->
        {#{<<"verification">>:=[]},Next} = tick(Repo,S,<<"check">>),
        Next
    end,#{},lists:seq(1,12)),
    ?assertEqual(3,length(inbox(Repo))),
    [?assertEqual(<<"exported">>,state(Repo,I)) || I <- [A,B,C]].

isolated(Repo) ->
    A = session(Repo,"limited scope"),
    B = session(Repo,"independent"),
    download(name(A),[headers(A),diff(<<"apps/damage/example">>,<<"out of scope">>)]),
    download(name(B),reply(B,<<"right scope">>)),
    check(Repo),
    ?assertEqual(<<"checked">>,state(Repo,B)),
    ?assert(lists:member(state(Repo,A),[<<"exported">>,<<"repair">>])),
    ?assertEqual(null,maps:get(<<"candidate">>,item(Repo,A))),
    untouched(A), untouched(B).

offline(Repo) ->
    A = session(Repo,"unavailable dependencies"),
    download(name(A),reply(A,<<"needs tests">>)),
    %% The fixture deliberately points ERM_WORK_DEPS at a missing path.
    erm_work_auto:once(Repo,<<"eunit">>),
    ?assertMatch(#{<<"state">> := <<"review">>, <<"profile">> := null},item(Repo,A)),
    ?assertMatch({error,_},request(Repo,["accept",id(A)])),
    #{<<"state">>:=<<"verification_queued">>} = run(Repo,["retry",id(A)]),
    check(Repo),
    ?assertEqual(<<"checked">>,state(Repo,A)),
    untouched(A).

watch_notifications_test() ->
    Item = #{<<"id">>=><<"wallet">>,<<"candidate">>=><<"same">>,<<"verification_order">>=>45,
             <<"state">>=><<"auto_verifying">>,<<"auto_job">>=><<"first">>,
             <<"auto_log">>=><<"/private/first.log">>},
    Queue = fun(I) -> erm_work_auto:queue(#{items=>[I]}) end,
    [Entry] = Q = Queue(Item),
    ?assertEqual(Item,Entry),
    Report = #{<<"verification">>=>Q,<<"replies">>=>[],<<"results">>=>[],<<"changed">>=>true},
    Prev = #{queue=>Q},
    ?assert(erm_work_auto:announce(Report,#{})),
    ?assertNot(erm_work_auto:announce(Report,Prev)),
    ?assert(erm_work_auto:announce(Report#{<<"replies">>:=[#{<<"status">>=><<"held">>}]},Prev)),
    ?assert(erm_work_auto:announce(Report#{<<"results">>:=[#{<<"state">>=><<"review">>}]},Prev)),
    New = Queue(Item#{<<"auto_job">>:= <<"second">>,<<"auto_log">>:= <<"/private/second.log">>}),
    ?assert(erm_work_auto:announce(Report#{<<"verification">>:=New},Prev)),
    ?assert(erm_work_auto:announce(Report#{<<"verification">>:=[]},Prev)),
    [Waiting] = Queue(Item#{<<"state">>:= <<"verification_queued">>}),
    ?assertNot(maps:is_key(<<"auto_job">>,Waiting)),
    ?assertNot(maps:is_key(<<"auto_log">>,Waiting)).

polling(Repo) ->
    A = session(Repo,"background watch"),
    Path = download(name(A),reply(A,<<"arrived">>)),
    {#{<<"replies">> := []},Seen} = tick(Repo,#{},<<"check">>),
    ?assertEqual(<<"exported">>,state(Repo,A)),
    {#{<<"changed">> := true},Running} = tick_worker(Repo,Seen,<<"check">>),
    {#{<<"changed">> := true, <<"verification">> := [],<<"results">>:=[Result],
       <<"message">>:= <<"Structural check passed",_/binary>>},Done} =
        tick(Repo,Running,<<"check">>),
    ?assertEqual(id(A),id(Result)),
    ?assertMatch(#{<<"state">>:= <<"checked">>,<<"profile">>:= <<"check">>,
                   <<"auto_profile">>:= <<"check">>,<<"auto_error">>:=null},Result),
    ?assert(filelib:is_regular(maps:get(<<"log">>,Result))),
    {#{<<"changed">>:=false,<<"results">>:=[]},_} = tick(Repo,Done,<<"check">>),
    ?assertEqual(<<"checked">>,state(Repo,A)),
    ?assertEqual({ok,reply(A,<<"arrived">>)},file:read_file(Path)),
    untouched(A).

failure_report(Repo) ->
    A = session(Repo,"report the failure"),
    download(name(A),reply(A,<<"arrived">>)),
    {_,Seen} = tick(Repo,#{},<<"eunit">>),
    {#{<<"verification">>:=[#{<<"candidate">>:=Candidate}]},Running} =
        tick_worker(Repo,Seen,<<"eunit">>),
    {#{<<"changed">>:=true,<<"verification">>:=[],<<"results">>:=[R],
       <<"message">>:= <<"Verification failed",_/binary>>}=Report,Done} =
        tick(Repo,Running,<<"eunit">>),
    _ = json:encode(Report),
    ?assertEqual(id(A),id(R)),
    #{<<"state">>:= <<"review">>,<<"profile">>:=null,<<"candidate">>:=Candidate,
      <<"auto_profile">>:= <<"eunit">>,<<"auto_error">>:=Error,<<"log">>:=Log,
      <<"preview_log">>:=null,<<"eunit_scope">>:= <<"apps/erm">>} = R,
    ?assert(is_binary(Error) andalso Error=/= <<>>),
    ?assert(filelib:is_regular(Log)),
    {ok,LogText} = file:read_file(Log),
    ?assertNotEqual(nomatch,binary:match(LogText,<<"profile eunit  scope apps/erm">>)),
    {#{<<"results">>:=[],<<"changed">>:=false},_} = tick(Repo,Done,<<"eunit">>),
    %% Starting a new watcher must not replay historical results.
    {#{<<"results">>:=[]},_} = tick(Repo,#{},<<"eunit">>),
    untouched(A).

report_retry(Repo) ->
    A = session(Repo,"retry before the next poll"),
    {_,Seen} = tick(Repo,#{},<<"check">>),
    Path = download(name(A),reply(A,<<"two runs">>)),
    #{<<"results">>:=[Failed]} = erm_work_auto:once(Repo,<<"eunit">>),
    ?assertEqual(<<"review">>,maps:get(<<"state">>,Failed)),
    ok = file:delete(Path),
    run(Repo,["retry",id(A)]),
    #{<<"results">>:=[Passed]} = check(Repo),
    ?assertNotEqual(maps:get(<<"log">>,Failed),maps:get(<<"log">>,Passed)),
    {#{<<"results">>:=[Failed,Passed],<<"verification">>:=[],<<"changed">>:=true},Done} =
        tick(Repo,Seen,<<"check">>),
    run(Repo,["rename",id(A),"--title","nothing new to report"]),
    {#{<<"results">>:=[],<<"message">>:= <<"Watching Downloads">>},_} =
        tick(Repo,Done,<<"check">>),
    untouched(A).

abort(Repo,Selected) ->
    erm_work_store:with(Repo,true,fun(S) -> erm_work_auto:abort(S,Selected) end).

enqueue(Repo,Label) ->
    A = session(Repo,Label),
    download(name(A),reply(A,Label)),
    run(Repo,["scan"]),
    item(Repo,A).

queued_abort(Repo) ->
    A = enqueue(Repo,<<"first">>),
    B = enqueue(Repo,<<"second">>),
    #{<<"candidate">>:=C,<<"patch">>:=Patch} = A,
    {_,Before} = erm_work_auto:observe(Repo,#{}),
    #{<<"state">>:= <<"review">>,<<"auto_job">>:=null,<<"profile">>:=null,
      <<"candidate">>:=C,<<"patch">>:=Patch,<<"auto_error">>:= <<"Verification aborted">>} = abort(Repo,A),
    {#{<<"message">>:= <<"Verification aborted",_/binary>>,<<"results">>:=[Aborted],
       <<"verification">>:=[Waiting]},_} = tick_worker(Repo,Before,<<"check">>),
    ?assertEqual(id(A),id(Aborted)),
    ?assertEqual(id(B),id(Waiting)),
    ?assertThrow({work_error,_},abort(Repo,A)),
    ?assertMatch({error,_},request(Repo,["accept",id(A)])),
    ?assertEqual(<<"review">>,state(Repo,A)),
    ?assertEqual(<<"checked">>,state(Repo,B)),
    run(Repo,["retry",id(A)]),
    ?assertThrow({work_error,_},abort(Repo,A)),
    check(Repo),
    ?assertEqual(<<"checked">>,state(Repo,A)),
    untouched(A), untouched(B).

start_test_job(Repo,Run) ->
    Parent = self(),
    {Pid,Ref} = spawn_monitor(fun() ->
        discarded = erm_work_auto:one(Repo,<<"check">>,fixture,fun(_,Job,_) ->
            Parent ! {claimed,self(),Job},
            Run(Job)
        end)
    end),
    receive {claimed,Pid,Job} -> {Pid,Ref,Job} after 5000 -> error(missing_claim) end.

wait_for_abort() ->
    erm_work_os:checkpoint(),
    receive done -> error(missed_abort) after 20 -> wait_for_abort() end.

running_abort(Repo) ->
    A = enqueue(Repo,<<"running">>),
    B = enqueue(Repo,<<"next">>),
    Parent = self(),
    {Pid,Ref,Job} = start_test_job(Repo,fun(_) ->
        try wait_for_abort()
        catch throw:{work_cancelled,_}=Reason -> Parent ! {aborted,self()},throw(Reason) end
    end),
    ?assertEqual(id(A),id(Job)),
    try
        ?assertThrow({work_error,_},abort(Repo,Job#{<<"auto_job">>:=erm_work_os:key()})),
        ?assertMatch(#{<<"auto_log">>:=null},abort(Repo,Job)),
        receive {aborted,Pid} -> ok after 2000 -> error(cancellation_timeout) end,
        receive {'DOWN',Ref,process,Pid,normal} -> ok after 2000 -> error(lease_timeout) end
    after Pid ! done end,
    Home = erm_work_worker:home(Repo),
    ?assertEqual([],filelib:wildcard("*.verifying",binary_to_list(Home))),
    ?assertEqual({error,enoent},file:read_link_info(filename:join(Home,<<"verify-queue.lock">>))),
    check(Repo),
    ?assertEqual(<<"review">>,state(Repo,A)),
    ?assertEqual(<<"checked">>,state(Repo,B)),
    ?assertMatch(#{<<"action">>:= <<"auto_aborted">>},lists:last(history(Repo,A))),
    untouched(A), untouched(B).

late_success(Repo) ->
    A = enqueue(Repo,<<"slow">>),
    {Pid,Ref,Job} = start_test_job(Repo,fun(#{<<"candidate">>:=C}) ->
        receive done -> {passed,C,null} after 5000 -> error(missing_release) end
    end),
    try
        abort(Repo,Job),
        run(Repo,["retry",id(A)])
    after Pid ! done end,
    receive {'DOWN',Ref,process,Pid,normal} -> ok after 2000 -> error(lease_timeout) end,
    ?assertMatch(#{<<"state">>:= <<"verification_queued">>,<<"profile">>:=null},item(Repo,A)),
    ?assertMatch(#{<<"action">>:= <<"retry_verification">>},lists:last(history(Repo,A))),
    check(Repo),
    ?assertEqual(<<"checked">>,state(Repo,A)),
    untouched(A).

interrupted(Repo) ->
    A = session(Repo,"resume after interruption"),
    P = download(name(A),reply(A,<<"resumable">>)),
    run(Repo,["scan"]),
    ok = file:delete(P),
    %% A persisted claim without a live verifier lease models a dead VM.
    Stale = erm_work_os:key(),
    erm_work_store:with(Repo,true,fun(Store) ->
        Queued = erm_work_store:resolve(Store,id(A)),
        erm_work_store:change(Store,Queued,<<"auto_start">>,
            #{<<"state">> => <<"auto_verifying">>, <<"auto_job">> => Stale,
              <<"auto_profile">> => <<"eunit">>})
    end),
    check(Repo),
    ?assertMatch(#{<<"state">> := <<"checked">>, <<"profile">> := <<"check">>,
                   <<"auto_job">> := null},item(Repo,A)),
    Actions = [Action || #{<<"action">> := Action} <- history(Repo,A)],
    ?assert(lists:member(<<"verification_interrupted">>,Actions)),
    ?assertEqual(2,length([ok || <<"auto_start">> <- Actions])),
    untouched(A).

forgotten(Repo) ->
    A = session(Repo,"revoked checkout"),
    P = download(name(A),reply(A,<<"wrong checkout">>)),
    {ok,_} = erm_work:request(["forget",Repo]),
    ?assertMatch({error,_},request(Repo,["scan"])),
    ?assertMatch({error,_},request(Repo,["watch","--once"])),
    ?assertEqual({ok,reply(A,<<"wrong checkout">>)},file:read_file(P)),
    {ok,_} = erm_work:request(["trust",Repo]),
    ?assertEqual(<<"exported">>,state(Repo,A)),
    untouched(A).

drift(Repo) ->
    Name = <<"apps/erm/dashboard.erl">>,
    Path = filename:join(Repo,Name),
    Base = <<"-module(dashboard).\n-export([tab/1]).\ntab(home) -> home;\ntab(_) -> none.\n">>,
    ok = file:write_file(Path,Base),
    git(Repo,["add",Name]),
    git(Repo,["commit","-qm","base dashboard"]),
    A = session(Repo,"add wallet"),
    B = session(Repo,"collide with billing"),
    Line = <<"tab(billing) -> invoices;\n">>,
    Main = binary:replace(Base, <<"tab(_)">>, <<Line/binary,"tab(_)">>),
    ok = file:write_file(Path,Main),
    git(Repo,["commit","-qam","parallel billing"]),
    Upstream = oid(Repo,<<"HEAD">>),
    Reply = fun(I,Added) ->
        download(name(I),[headers(I),"diff --git a/",Name," b/",Name,"\n--- a/",Name,
            "\n+++ b/",Name,"\n@@ -3,2 +3,3 @@\n tab(home) -> home;\n+",
            Added,"\n tab(_) -> none.\n"])
    end,
    Reply(A,"tab(wallet) -> wallet;"),
    Reply(B,"tab(billing) -> payments;"),
    check(Repo),
    #{<<"state">>:=<<"checked">>,<<"preview">>:=Preview,<<"preview_main">>:=Upstream,
      <<"candidate">>:=Candidate} = item(Repo,A),
    ?assertEqual(Upstream,oid(Repo,<<Preview/binary,"^1">>)),
    ?assertEqual(Candidate,oid(Repo,<<Preview/binary,"^2">>)),
    #{<<"review_commit">>:=Preview,<<"diff">>:=Diff} = run(Repo,["review",id(A),"--preview"]),
    ?assertNotEqual(nomatch,binary:match(Diff,<<"+tab(wallet)">>)),
    ?assertEqual(nomatch,binary:match(Diff,<<"+tab(billing)">>)),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"auto_error">>:=<<"Cannot merge",_/binary>>,
                   <<"profile">>:=null},item(Repo,B)),
    ?assertMatch({error,_},request(Repo,["accept",id(B)])),
    ?assertEqual({ok,Main},file:read_file(Path)),
    untouched(A), untouched(B),
    ok = file:write_file(filename:join(Repo,?EXAMPLE),<<"changed after preview\n">>),
    git(Repo,["commit","-qam","main advances once more"]),
    ?assertMatch({error,_},request(Repo,["review",id(A),"--preview"])),
    {advanced,oid(Repo,<<"HEAD">>)}.

until_ready(F) -> until_ready(F,200).
until_ready(_,0) -> error(worker_timeout);
until_ready(F,N) ->
    case F() of
        false -> timer:sleep(30),until_ready(F,N-1);
        V -> V
    end.

observer(Repo) ->
    Home = erm_work_worker:home(Repo),
    A = session(Repo,"read-only"),
    download(name(A),reply(A,<<"must stay pending">>)),
    {ok,Files} = file:list_dir(Home),
    Before = history(Repo,A),
    ?assertMatch({error,_},request(Repo,["watch"])),
    ?assertMatch({error,_},request(Repo,["watch","--once","--profile","check"])),
    {_,_} = erm_work_auto:observe(Repo,#{}),
    ?assertEqual(<<"exported">>,state(Repo,A)),
    ?assertEqual(Before,history(Repo,A)),
    ?assertEqual(lists:sort(Files),lists:sort(element(2,file:list_dir(Home)))),
    ?assertNot(erm_work_worker:owns_queue(Home)).

with_node(Repos,F) ->
    Prev = application:get_env(erm,work_verification),
    application:set_env(erm,work_verification,#{profile=>check,fixture_repos=>Repos}),
    try
        {ok,Node} = erm_work_sup:start_link(),
        unlink(Node),
        try F() after gen_server:stop(Node) end
    after
        case Prev of
            undefined -> application:unset_env(erm,work_verification);
            {ok,V} -> application:set_env(erm,work_verification,V)
        end
    end.

ready(Repo) ->
    until_ready(fun() ->
        case request(Repo,["watch","--once"]) of
            {ok,#{<<"host">>:= <<"erm_sup">>,<<"state">>:= <<"running">>}=S} -> S;
            _ -> false
        end
    end).

embedded(Repo) ->
    Home = erm_work_worker:home(Repo),
    A = session(Repo,"intake on startup"),
    W = fun(Args) -> run(Repo,["worker"|Args]) end,
    ?assertMatch(#{<<"state">>:= <<"stopped">>},W(["status"])),
    ?assertMatch({error,_},request(Repo,["worker","status","--profile","check"])),
    download(name(A),reply(A,<<"nobody attached">>)),
    with_node([Repo],fun() ->
        until_ready(fun() -> state(Repo,A) =:= <<"checked">> end),
        Pid = list_to_integer(os:getpid()),
        #{<<"pid">>:=Pid,<<"observer">>:=true,<<"profile">>:= <<"check">>}=Snapshot = ready(Repo),
        ?assertMatch(#{<<"release_wall_ms">>:=1800000},W(["status"])),
        ?assertNot(maps:is_key(<<"instance">>,Snapshot)),
        ?assertNot(maps:is_key(<<"frames">>,Snapshot)),
        ?assertMatch(#{<<"pid">>:=Pid},W(["start"])),
        ?assertMatch({error,_},request(Repo,["worker","start","--profile","eunit"])),
        ?assertMatch({error,_},request(Repo,["watch","--once","--profile","eunit"])),
        until_ready(fun() ->
            case W(["status"]) of
                #{<<"last_results">>:=[#{<<"state">>:= <<"checked">>,<<"id">>:=Id}]} -> Id =:= id(A);
                _ -> false
            end
        end),
        ?assertEqual(1,length([ok || #{<<"action">>:= <<"auto_start">>} <- history(Repo,A)])),
        untouched(A),
        W(["stop"]),
        until_ready(fun() -> not erm_work_worker:owns_queue(Home) end)
    end),
    with_node([Repo],fun() ->
        timer:sleep(1150),
        ?assertMatch(#{<<"state">>:= <<"stopped">>},W(["status"])),
        ?assertMatch({error,_},request(Repo,["watch","--once"])),
        ?assertMatch(#{<<"profile">>:= <<"compile">>},W(["start","--profile","compile"])),
        {ok,_} = erm_work:request(["forget",Repo]),
        until_ready(fun() -> not erm_work_worker:owns_queue(Home) end),
        ?assertMatch({error,_},request(Repo,["worker","start"]))
    end),
    {ok,_} = erm_work:request(["trust",Repo]).

multiple(Repo) ->
    Other = filename:join(filename:dirname(Repo),<<"other checkout">>),
    git(Repo,["clone","-q",Repo,Other]),
    git(Other,["config","user.name","Fixture"]),
    git(Other,["config","user.email","fixture@example.invalid"]),
    A = session(Repo,"first"),
    with_node([Repo,Other],fun() ->
        ready(Repo),
        {ok,_} = erm_work:request(["trust",Other]),
        Linked = maps:get(<<"path">>,A),
        {ok,_} = erm_work:request(["trust",Linked]),
        B = session(Other,"second"),
        download(name(A),reply(A,<<"one">>)),
        download(name(B),reply(B,<<"two">>)),
        ready(Other),
        ready(Linked),
        until_ready(fun() -> state(Repo,A) =:= <<"checked">> andalso state(Other,B) =:= <<"checked">> end),
        ?assertEqual(2,length([P || {{repository,_},P,_,_} <- supervisor:which_children(erm_work_sup)])),
        ?assertEqual(1,length([ok || #{<<"action">>:= <<"auto_start">>} <- history(Repo,A)])),
        ?assertEqual(1,length([ok || #{<<"action">>:= <<"auto_start">>} <- history(Other,B)]))
    end).

supervised(Repo) ->
    A = session(Repo,"supervised intake"),
    Home = erm_work_worker:home(Repo),
    download(name(A),reply(A,<<"restart scanner">>)),
    run(Repo,["scan"]),
    with_node([Repo],fun() ->
        erm_work_os:lock(filename:join(Home,<<"verify-queue.lock">>),fun() ->
            ready(Repo),
            [Sup] = [P || {{repository,H},P,supervisor,_} <- supervisor:which_children(erm_work_sup),H=:=Home],
            {ok,Owner} = erm_work_worker:owner(Home),
            ?assert(erm_work_worker:can_claim(Home,Owner)),
            ?assertNot(erm_work_worker:can_claim(Home,<<Owner/binary,"0">>)),
            until_ready(fun() -> is_pid(erm_work_service:active(Sup)) end),
            Job = erm_work_service:active(Sup),
            Scanner = fun() ->
                {poller,Poll,_,_} = lists:keyfind(poller,1,supervisor:which_children(Sup)),
                Poll
            end,
            First = Scanner(),
            exit(First,kill),
            until_ready(fun() -> P = Scanner(),is_pid(P) andalso P =/= First end),
            ?assertEqual(Job,erm_work_service:active(Sup))
        end),
        until_ready(fun() -> state(Repo,A) =:= <<"checked">> end),
        ?assertEqual(1,length([ok || #{<<"action">>:= <<"auto_start">>} <- history(Repo,A)]))
    end).

killed_owner(Repo) ->
    Lock = filename:join(erm_work_worker:home(Repo),<<"verify-queue.lock">>),
    Parent = self(),
    Pid = spawn(fun() ->
        erm_work_os:lock(Lock,fun() -> Parent ! locked,receive done -> ok end end)
    end),
    receive locked -> ok after 2000 -> error(missing_lock) end,
    exit(Pid,kill),
    ?assertEqual(recovered,erm_work_os:lock(Lock,fun() -> recovered end)).

pool_parallel(Repo) ->
    A=enqueue(Repo,<<"parallel A">>), B=enqueue(Repo,<<"parallel B">>),
    Parent=self(), IA=id(A), IB=id(B),
    Start=fun(Id) ->
        spawn_monitor(fun() ->
            erm_work_auto:one_id(Repo,<<"check">>,fixture,Id,fun(_,Job,_) ->
                Parent ! {pool_claimed,self(),Job},
                receive finish -> {passed,maps:get(<<"candidate">>,Job),null} after 10000 -> error(timeout) end
            end)
        end)
    end,
    {PA,RA}=Start(IA), {PB,RB}=Start(IB),
    try
        receive {pool_claimed,PA,#{<<"id">>:=IA}} -> ok after 5000 -> error(no_a) end,
        receive {pool_claimed,PB,#{<<"id">>:=IB}} -> ok after 5000 -> error(no_b) end,
        ?assertEqual(<<"auto_verifying">>,state(Repo,A)),
        ?assertEqual(<<"auto_verifying">>,state(Repo,B)),
        ?assertEqual(idle,erm_work_auto:one_id(Repo,<<"check">>,fixture,IA,
                          fun(_,_,_)->error(duplicate_claim) end)),
        ?assertMatch({error,_},request(Repo,["recover",IA])),
        ?assertThrow({work_error,_},erm_work_auto:with_verifier(
            fun(F)->erm_work_store:with(Repo,true,F) end,fun()->error(manual_overlap) end)),
        exit(PA,kill),
        receive {'DOWN',RA,process,PA,killed}->ok after 2000->error(no_down) end,
        until_ready(fun()->case erm_work_auto:one_id(Repo,<<"check">>,fixture,IA) of
            idle->false; _->true end end),
        ?assertEqual(<<"checked">>,state(Repo,A)),
        ?assertEqual(<<"auto_verifying">>,state(Repo,B)),
        PB ! finish,
        receive {'DOWN',RB,process,PB,normal}->ok after 5000->error(no_finish) end,
        ?assertEqual(<<"checked">>,state(Repo,B)),
        ?assertEqual(2,length([ok || #{<<"action">>:=<<"auto_start">>}<-history(Repo,A)])),
        ?assertEqual(1,length([ok || #{<<"action">>:=<<"auto_start">>}<-history(Repo,B)]))
    after exit(PA,kill),exit(PB,kill) end.

pool_supervised(Repo) ->
    A=enqueue(Repo,<<"pool A">>), B=enqueue(Repo,<<"pool B">>),
    Home=erm_work_worker:home(Repo),
    Prev=application:get_env(erm,work_verification),
    try
        application:set_env(erm,work_verification,#{enabled=>true,profile=>check,fixture_repos=>[Repo],
                       pool=>#{reserve_gib=>1,worker_gib=>1}}),
        #{<<"max_workers">>:=2,<<"schedulers">>:=1}=run(Repo,
            ["worker","pool","--workers","2","--schedulers","1"]),
        ?assertMatch({error,_},request(Repo,["worker","pool","--workers","0","--schedulers","1"])),
        {ok,Node}=erm_work_sup:start_link(), unlink(Node),
        try
            %% Keep both admitted workers waiting at the manual gate so
            %% simultaneous supervisor ownership can be observed reliably.
            erm_work_os:lock(filename:join(Home,<<"verify-queue.lock">>),fun()->
                ready(Repo),
                [Sup]=[P || {{repository,H},P,supervisor,_}<-supervisor:which_children(erm_work_sup),H=:=Home],
                until_ready(fun()->length(erm_work_service:active_jobs(Sup))=:=2 end),
                ?assertEqual(lists:sort([id(A),id(B)]),
                             lists:sort([Id || {Id,_,1}<-erm_work_service:active_jobs(Sup)])),
                _=run(Repo,["worker","pool","--workers","1","--schedulers","1"]),
                ?assertEqual(2,length(erm_work_service:active_jobs(Sup))),
                _=run(Repo,["worker","stop"])
            end),
            until_ready(fun()->not erm_work_worker:owns_queue(Home) end),
            ?assertEqual(<<"verification_queued">>,state(Repo,A)),
            ?assertEqual(<<"verification_queued">>,state(Repo,B)),
            _=run(Repo,["worker","start"]),
            until_ready(fun()->state(Repo,A)=:=<<"checked">> andalso state(Repo,B)=:=<<"checked">> end),
            ?assertMatch(#{<<"pool">>:=#{<<"max_workers">>:=1,<<"schedulers">>:=1}},
                         run(Repo,["worker","status"]))
        after gen_server:stop(Node) end
    after
        case Prev of undefined->application:unset_env(erm,work_verification);
            {ok,V}->application:set_env(erm,work_verification,V) end
    end.

verification_mode(Repo) ->
    Home=erm_work_worker:home(Repo),
    ?assertEqual(<<"fail_fast">>,erm_work_pool:verification_mode(Repo)),
    %% A v1 pool file without a mode upgrades without changing its limits.
    ok=erm_work_os:atomic_write(erm_work_worker:path(Home,<<"pool.json">>),
                               json:encode(#{max_workers=>2,schedulers=>6})),
    ?assertMatch(#{max_workers:=2,schedulers:=6,verification_mode:=<<"fail_fast">>},
                 erm_work_pool:settings(Home)),
    Set=fun(Mode)->run(Repo,["worker","pool","--workers","2","--schedulers","6","--mode",Mode]) end,
    ?assertMatch(#{<<"verification_mode">>:=<<"collect_all">>},Set("collect_all")),
    ?assertMatch(#{<<"pool">>:=#{<<"verification_mode">>:=<<"collect_all">>}},run(Repo,["worker","status"])),
    ?assertMatch({error,_},request(Repo,["worker","pool","--workers","3","--schedulers","8","--mode","bogus"])),
    ?assertMatch({error,_},request(Repo,["worker","status","--mode","fail_fast"])),
    ?assertMatch(#{max_workers:=2,schedulers:=6,verification_mode:=<<"collect_all">>},erm_work_pool:settings(Home)),
    ?assertMatch(#{<<"verification_mode">>:=<<"collect_all">>},
        run(Repo,["worker","pool","--workers","3","--schedulers","8"])),
    erm_work_pool:with_verification_mode(<<"collect_all">>,fun()->
        Set("fail_fast"),
        ?assertEqual(<<"collect_all">>,erm_work_pool:verification_mode(Repo))
    end),
    ?assertEqual(<<"fail_fast">>,erm_work_pool:verification_mode(Repo)).

verification_strategy(Repo) ->
    Home=erm_work_worker:home(Repo),
    ok=erm_work_os:atomic_write(erm_work_worker:path(Home,<<"pool.json">>),
        json:encode(#{max_workers=>2,schedulers=>6,verification_mode=><<"collect_all">>})),
    ?assertEqual(<<"candidate_first">>,erm_work_pool:verification_strategy(Repo)),
    Set=fun(Options)->run(Repo,["worker","pool","--workers","2","--schedulers","6"|Options]) end,
    ?assertMatch(#{<<"verification_mode">>:=<<"collect_all">>,<<"verification_strategy">>:=<<"merge_first">>},
        Set(["--strategy","merge_first"])),
    ?assertMatch(#{<<"verification_mode">>:=<<"fail_fast">>,<<"verification_strategy">>:=<<"merge_first">>},
        Set(["--mode","fail_fast"])),
    ?assertMatch(#{<<"verification_strategy">>:=<<"merge_first">>},Set([])),
    ?assertMatch(#{<<"pool">>:=#{<<"verification_strategy">>:=<<"merge_first">>}},
        run(Repo,["worker","status"])),
    ?assertMatch({error,_},request(Repo,["worker","pool","--workers","2","--schedulers","6","--strategy","bogus"])),
    ?assertMatch({error,_},request(Repo,["worker","status","--strategy","merge_first"])),
    ?assertMatch(#{max_workers:=2,schedulers:=6,verification_strategy:=<<"merge_first">>},
        erm_work_pool:settings(Home)).

strategy(Repo,Name) ->
    run(Repo,["worker","pool","--workers","1","--schedulers","4","--strategy",Name]).

advance_main(Repo,Path,Value) ->
    ok=file:write_file(filename:join(Repo,Path),Value),
    git(Repo,["commit","-qam","advance main"]),
    oid(Repo,<<"HEAD">>).

%% The injection point is exactly the production verifier invocation, not
%% the semantic merge or publication. Count the executed Git objects.
targets(Repo,A,Profile,Run) ->
    erm_work_auto:one_id(Repo,Profile,fixture,id(A),fun(R,Job,Main)->
        erm_work_auto:verify_candidate(R,Job,Main,Run)
    end).

merge_first(Repo) ->
    A=enqueue(Repo,<<"candidate change">>),
    Candidate=maps:get(<<"candidate">>,A),
    Upstream=advance_main(Repo,<<"apps/damage/example">>,<<"upstream fix\n">>),
    strategy(Repo,"merge_first"),
    put(merge_first_calls,[]),
    Result=erm_work_auto:one_id(Repo,<<"eunit">>,fixture,id(A),fun(R,Job,Main)->
        %% Applying a different policy while running must not change its target.
        strategy(Repo,"candidate_first"),
        erm_work_auto:verify_candidate(R,Job,Main,fun(R1,Commit,Profile,Log)->
            put(merge_first_calls,[Commit|get(merge_first_calls)]),
            ?assertEqual(<<"eunit">>,Profile),
            case Commit =:= Candidate of
                true -> false;
                false ->
                    ?assertEqual(Upstream,oid(R1,<<Commit/binary,"^1">>)),
                    ?assertEqual(Candidate,oid(R1,<<Commit/binary,"^2">>)),
                    ?assertEqual(<<"upstream fix">>,git(R1,["show",<<Commit/binary,":apps/damage/example">>])),
                    ?assertEqual(<<"candidate change">>,git(R1,["show",<<Commit/binary,":apps/erm/example">>])),
                    ok=file:write_file(Log,<<"preview passed\n">>),
                    true
            end
        end)
    end),
    #{<<"state">>:=<<"verified">>,<<"preview">>:=Preview,<<"preview_main">>:=Upstream,
      <<"log">>:=Log,<<"preview_log">>:=Log,<<"verification_strategy">>:=<<"merge_first">>,
      <<"verification_mode">>:=<<"fail_fast">>}=Result,
    ?assertEqual([Preview],erase(merge_first_calls)),
    ?assertMatch(#{<<"review_commit">>:=Preview},run(Repo,["review",id(A),"--preview"])),
    ?assertEqual({ok,<<"preview passed\n">>},file:read_file(Log)),
    ?assertEqual(<<"Merged preview EUnit passed">>,maps:get(<<"status_label">>,run(Repo,["hint",id(A)]))),
    New=advance_main(Repo,<<"apps/damage/example">>,<<"new main\n">>),
    ?assertMatch({error,_},request(Repo,["accept",id(A)])),
    ?assertNot(lists:member(<<"accept">>,maps:get(<<"actions">>,run(Repo,["hint",id(A)])))),
    untouched(A),
    {advanced,New}.

merge_first_same(Repo) ->
    A=enqueue(Repo,<<"same base">>),
    Candidate=maps:get(<<"candidate">>,A),
    strategy(Repo,"merge_first"),
    put(merge_first_calls,[]),
    ?assertMatch(#{<<"state">>:=<<"verified">>,<<"preview">>:=Candidate,<<"preview_log">>:=null},
        targets(Repo,A,<<"eunit">>,fun(_,C,_,_)->put(merge_first_calls,[C|get(merge_first_calls)]),true end)),
    ?assertEqual([Candidate],erase(merge_first_calls)),
    untouched(A).

merge_first_failed(Repo) ->
    A=enqueue(Repo,<<"failed preview">>),
    Candidate=maps:get(<<"candidate">>,A),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"upstream\n">>),
    strategy(Repo,"merge_first"),
    put(merge_first_calls,[]),
    #{<<"state">>:=<<"review">>,<<"profile">>:=null,<<"preview">>:=Preview,
      <<"preview_main">>:=Main,<<"log">>:=Log,<<"preview_log">>:=Log,
      <<"auto_error">>:=<<"Merged preview failed">>}=
        targets(Repo,A,<<"eunit">>,fun(_,C,_,L)->
            put(merge_first_calls,[C|get(merge_first_calls)]),
            ok=file:write_file(L,<<"first failing test\n">>),false
        end),
    ?assertEqual([Preview],erase(merge_first_calls)),
    ?assertNotEqual(Candidate,Preview),
    ?assertEqual({ok,<<"first failing test\n">>},file:read_file(Log)),
    ?assertMatch({error,_},request(Repo,["accept",id(A)])),
    untouched(A), {advanced,Main}.

merge_first_conflict(Repo) ->
    A=enqueue(Repo,<<"conflicting proposal">>),
    B=enqueue(Repo,<<"manual conflict">>),
    Main=advance_main(Repo,?EXAMPLE,<<"incompatible main\n">>),
    strategy(Repo,"merge_first"),
    put(merge_first_calls,[]),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"profile">>:=null,<<"auto_error">>:=<<"Cannot merge",_/binary>>},
        targets(Repo,A,<<"eunit">>,fun(_,C,_,_)->put(merge_first_calls,[C]),true end)),
    ?assertEqual([],erase(merge_first_calls)),
    Failed = item(Repo,A),
    Log = maps:get(<<"auto_log">>,Failed),
    {ok,Diagnostic} = file:read_file(Log),
    ?assertNotEqual(nomatch,binary:match(Diagnostic,<<"Diagnostic only">>)),
    ?assertNotEqual(nomatch,binary:match(Diagnostic,<<"Cannot merge">>)),
    Context = erm_work_info:conflict_context(#{repo=>Repo},Failed),
    ?assertNotEqual(nomatch,binary:match(Context,<<"incompatible main">>)),
    abort(Repo,B),
    ?assertMatch({error,_},request(Repo,["verify",id(B),"--profile","check"])),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"profile">>:=null,<<"auto_error">>:=<<"Cannot merge",_/binary>>},item(Repo,B)),
    untouched(A), untouched(B),
    {advanced,Main}.

merge_first_stale(Repo) ->
    A=enqueue(Repo,<<"stale during tests">>),
    _=advance_main(Repo,<<"apps/damage/example">>,<<"main one\n">>),
    strategy(Repo,"merge_first"),
    ?assertMatch(#{<<"state">>:=<<"verification_queued">>,<<"profile">>:=null,<<"preview">>:=null},
        targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->
            _=advance_main(Repo,<<"apps/damage/example">>,<<"main two\n">>),true
        end)),
    New=oid(Repo,<<"HEAD">>),
    ?assertMatch(#{<<"state">>:=<<"checked">>,<<"preview_main">>:=New},
        erm_work_auto:one_id(Repo,<<"check">>,fixture,id(A))),
    untouched(A),
    {advanced,New}.

merge_first_manual(Repo) ->
    A=enqueue(Repo,<<"manual preview">>),
    Candidate=maps:get(<<"candidate">>,A),
    abort(Repo,A),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"upstream\n">>),
    strategy(Repo,"merge_first"),
    #{<<"state">>:=<<"checked">>,<<"preview">>:=Preview,<<"preview_main">>:=Main,
      <<"verification_strategy">>:=<<"merge_first">>,<<"preview_log">>:=Log,<<"log">>:=Log}=
        run(Repo,["verify",id(A),"--profile","check"]),
    ?assertEqual(Main,oid(Repo,<<Preview/binary,"^1">>)),
    ?assertEqual(Candidate,oid(Repo,<<Preview/binary,"^2">>)),
    ?assert(filelib:is_regular(Log)),
    untouched(A), {advanced,Main}.

candidate_first_failure(Repo) ->
    A=enqueue(Repo,<<"old candidate failure">>),
    Candidate=maps:get(<<"candidate">>,A),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"new main\n">>),
    put(merge_first_calls,[]),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"preview">>:=null,
                   <<"auto_error">>:=<<"Candidate verification failed">>},
        targets(Repo,A,<<"eunit">>,fun(_,C,_,_)->put(merge_first_calls,[C|get(merge_first_calls)]),false end)),
    ?assertEqual([Candidate],erase(merge_first_calls)),
    untouched(A), {advanced,Main}.

baseline_retry(Repo) ->
    A=enqueue(Repo,<<"failed candidate">>),
    B=enqueue(Repo,<<"passed candidate">>),
    C=enqueue(Repo,<<"aborted candidate">>),
    D=enqueue(Repo,<<"dirty candidate">>),
    E=enqueue(Repo,<<"accepted candidate">>),
    F=enqueue(Repo,<<"unattempted candidate">>),
    #{<<"log">>:=OldLog}=targets(Repo,A,<<"eunit">>,fun(_,_,_,L)->
        ok=file:write_file(L,<<"old failure">>),false end),
    targets(Repo,B,<<"eunit">>,fun(_,_,_,_)->true end),
    abort(Repo,C),
    targets(Repo,D,<<"eunit">>,fun(_,_,_,_)->false end),
    targets(Repo,E,<<"eunit">>,fun(_,_,_,_)->true end),
    run(Repo,["accept",id(E)]),
    Dirty=filename:join(maps:get(<<"path">>,D),<<"local-only">>),
    ok=file:write_file(Dirty,<<"preserve">>),
    ?assertMatch(#{<<"requeued">>:=[],<<"skipped">>:=[]},run(Repo,["retry-eligible"])),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"fixed upstream\n">>),
    %% Even with the worker stopped, stale automatic evidence cannot accept.
    ?assertMatch({error,_},request(Repo,["accept",id(B)])),
    ?assertNot(lists:member(<<"accept">>,maps:get(<<"actions">>,run(Repo,["hint",id(B)])))),
    #{<<"requeued">>:=Ids,<<"skipped">>:=[#{<<"id">>:=Blocked}]}=run(Repo,["retry-eligible"]),
    ?assertEqual(lists:sort([id(A),id(B)]),lists:sort(Ids)),
    ?assertEqual(id(D),Blocked),
    #{<<"verification_order">>:=Order,<<"candidate">>:=Candidate,<<"retry_main">>:=Main,
      <<"state">>:=<<"verification_queued">>,<<"profile">>:=null,<<"preview">>:=null}=item(Repo,A),
    ?assertEqual(maps:get(<<"candidate">>,A),Candidate),
    ?assertMatch(#{<<"requeued">>:=[]},run(Repo,["retry-eligible"])),
    ?assertMatch(#{<<"verification_order">>:=Order},item(Repo,A)),
    ?assertEqual(<<"review">>,state(Repo,C)),
    ?assertEqual(<<"review">>,state(Repo,D)),
    ?assertEqual(<<"accepted">>,state(Repo,E)),
    ?assertEqual(<<"verification_queued">>,state(Repo,F)),
    ?assertEqual({ok,<<"old failure">>},file:read_file(OldLog)),
    ?assert(lists:any(fun(#{<<"action">>:=X})-> X =:= <<"auto_failed">> end,history(Repo,A))),
    ?assertMatch(#{<<"state">>:=<<"verified">>,<<"preview_main">>:=Main,
        <<"verification_strategy">>:=<<"merge_first">>,<<"eunit_scope">>:=<<"apps/erm">>},
        targets(Repo,A,<<"eunit">>,fun(R,Commit,<<"eunit">>,_)->
            ?assertNotEqual(Candidate,Commit),
            ?assertEqual(Main,oid(R,<<Commit/binary,"^1">>)),
            ?assertEqual(Candidate,oid(R,<<Commit/binary,"^2">>)),
            true end)),
    ?assertMatch(#{<<"requeued">>:=[]},run(Repo,["retry-eligible"])),
    ?assertEqual({ok,<<"preserve">>},file:read_file(Dirty)),
    ok=file:delete(Dirty), untouched(A), untouched(B), untouched(C), untouched(D),
    {advanced,Main}.

baseline_service(Repo) ->
    A=enqueue(Repo,<<"startup candidate">>),
    targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->false end),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"new baseline\n">>),
    %% A passive desktop observer is deliberately not a ledger writer.
    _=erm_work_auto:observe(Repo,#{}),
    ?assertEqual(<<"review">>,state(Repo,A)),
    {#{<<"verification">>:=[#{<<"retry_main">>:=Main}]},Cursor}=tick_worker(Repo,#{},<<"check">>),
    ?assertMatch(#{<<"state">>:=<<"checked">>,<<"preview_main">>:=Main,
                   <<"verification_strategy">>:=<<"merge_first">>},item(Repo,A)),
    {#{<<"verification">>:=[]},_}=tick(Repo,Cursor,<<"check">>),
    untouched(A), {advanced,Main}.

baseline_conflict(Repo) ->
    A=enqueue(Repo,<<"overlap">>),
    targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->false end),
    Main=advance_main(Repo,?EXAMPLE,<<"conflict\n">>),
    ?assertMatch(#{<<"requeued">>:=[_]},run(Repo,["retry-eligible"])),
    put(baseline_calls,0),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"preview_main">>:=Main,
                   <<"auto_error">>:=<<"Cannot merge",_/binary>>},
        targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->put(baseline_calls,1),true end)),
    ?assertEqual(0,erase(baseline_calls)),
    ?assertMatch(#{<<"requeued">>:=[]},run(Repo,["retry-eligible"])),
    untouched(A), {advanced,Main}.

%% Seed persisted failures from before clean previews were supported.
mark_blocked(Repo,A,Extra) ->
    erm_work_store:with(Repo,true,fun(S) ->
        I = erm_work_store:resolve(S,id(A)),
        element(2,erm_work_store:change(S,I,<<"merge_diagnostic">>,maps:merge(#{
            <<"preview_main">>=>maps:get(main,S),<<"auto_job">>=>null,
            <<"preview">>=>null,<<"auto_error">>=><<"Cannot merge concurrent non-Erlang changes to apps/erm/example">>
        },Extra)))
    end).

sweep(Repo) -> erm_work_auto:recheck(Repo,{undefined,<<"eunit">>,fixture},service).

blocked_sweep(Repo) ->
    A=enqueue(Repo,<<"first blocked">>),
    B=enqueue(Repo,<<"already approved">>),
    abort(Repo,A),
    targets(Repo,B,<<"eunit">>,fun(_,_,_,_)->true end),
    run(Repo,["accept",id(B)]), run(Repo,["queue",id(B)]),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"new upstream\n">>),
    mark_blocked(Repo,A,#{}), mark_blocked(Repo,B,#{}),
    {ok,#{<<"blocked">>:=Blocked}}=erm_work:batch_plan(Repo),
    ?assertEqual(lists:sort([id(A),id(B)]),lists:sort([id(R)||R<-Blocked])),
    _=erm_work_auto:observe(Repo,#{}),
    false=erm_work_auto:recheck(Repo,{undefined,<<"eunit">>,fixture},drain),
    false=erm_work_auto:recheck(Repo,{undefined,<<"check">>,fixture},service),
    ?assertEqual(<<"review">>,state(Repo,A)),
    true=sweep(Repo),false=sweep(Repo),false=sweep(Repo),
    ?assertMatch(#{<<"findings">>:=[]},run(Repo,["doctor"])),
    Verify=fun(R,C,<<"eunit">>,Log)->
        ?assertEqual(Main,oid(R,<<C/binary,"^1">>)),ok=file:write_file(Log,C),true end,
    ?assertMatch(#{<<"state">>:=<<"verified">>,<<"verification_strategy">>:=<<"merge_first">>},
                 targets(Repo,A,<<"eunit">>,Verify)),
    %% Restart with a check profile must not weaken the recheck.
    ?assertMatch(#{<<"state">>:=<<"queued">>,<<"profile">>:=<<"eunit">>},
                 targets(Repo,B,<<"check">>,Verify)),
    {ok,#{<<"blocked">>:=[],<<"items">>:=[Ready]}}=erm_work:batch_plan(Repo),
    ?assertEqual(id(B),id(Ready)),
    ?assertEqual(maps:get(<<"candidate">>,B),oid(maps:get(<<"path">>,B),<<"HEAD">>)),
    untouched(A),{advanced,Main}.

%% A previous worker could leave the only conflict diagnostic in merge_check.
%% Persist the v1 key against the real candidate and the empty learning outbox.
legacy_hold(Repo,A,Main) ->
    Identity=maps:with([<<"id">>,<<"token">>,<<"codex_token">>,<<"base">>,
                        <<"candidate">>,<<"patch">>,<<"scope">>],item(Repo,A)),
    Empty=erm_work_os:digest(term_to_binary([],[deterministic])),
    Key=erm_work_os:digest(term_to_binary({recheck_v1,Main,Empty,Identity},[deterministic])),
    mark_blocked(Repo,A,#{<<"auto_error">>=>null,<<"profile">>=>null,
        <<"merge_check">>=>#{<<"main">>=>Main,<<"key">>=>Key,<<"status">>=><<"blocked">>,
                             <<"pending">>=>[?EXAMPLE]}}),
    Key.

approved_item(Repo,Title) ->
    A=enqueue(Repo,Title),
    #{<<"state">>:=<<"verified">>}=targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->true end),
    run(Repo,["accept",id(A)]),
    run(Repo,["queue",id(A)]),
    A.

blocked_backlog(Repo) ->
    strategy(Repo,"merge_first"),
    B=approved_item(Repo,<<"approved legacy">>),
    A=enqueue(Repo,<<"review legacy">>),
    C=enqueue(Repo,<<"current conflict">>),
    Held=advance_main(Repo,?EXAMPLE,<<"competing edit\n">>),
    lists:foreach(fun(I) ->
        ?assertMatch(#{<<"state">>:=<<"review">>,<<"auto_error">>:=<<"Cannot merge ",_/binary>>},
            targets(Repo,I,<<"eunit">>,fun(_,_,_,_)->error(unresolved_preview) end))
    end,[A,C]),
    Old=[{I,legacy_hold(Repo,I,Held)} || I <- [A,B]],
    Items=[A,B,C],
    {ok,#{<<"blocked">>:=Blocked}}=erm_work:batch_plan(Repo),
    ?assertEqual(lists:sort([id(I)||I<-Items]),lists:sort([id(I)||I<-Blocked])),
    Current=history(Repo,C),
    %% Let the service visit each legacy item. The current stamp is still valid.
    lists:foreach(fun(_) -> sweep(Repo) end,Old),
    lists:foreach(fun({I,Key}) ->
        #{<<"merge_check">>:=#{<<"status">>:=<<"blocked">>,<<"main">>:=Held,<<"key">>:=New}}=item(Repo,I),
        ?assertNotEqual(Key,New)
    end,Old),
    ?assertEqual(Current,history(Repo,C)),
    History=fun()->erm_work_store:with(Repo,true,fun(#{events:=E})->E end) end,
    Before=History(),
    false=sweep(Repo),
    ?assertEqual(Before,History()),
    Main=advance_main(Repo,?EXAMPLE,<<"before\n">>),
    lists:foreach(fun(_) -> sweep(Repo) end,Items),
    lists:foreach(fun({I,Origin}) ->
        #{<<"state">>:=<<"verification_queued">>,<<"recheck_from">>:=Origin,
          <<"retry_main">>:=Main,<<"verification_strategy">>:=<<"merge_first">>,
          <<"merge_check">>:=#{<<"status">>:=<<"clean">>,<<"main">>:=Main}}=item(Repo,I)
    end,[{A,<<"review">>},{B,<<"queued">>},{C,<<"review">>}]),
    Queued=History(),
    false=sweep(Repo),
    ?assertEqual(Queued,History()),
    untouched(A),untouched(C),
    ?assertEqual(maps:get(<<"candidate">>,B),oid(maps:get(<<"path">>,B),<<"HEAD">>)),
    {advanced,Main}.

blocked_approved_retry(Repo) ->
    A=approved_item(Repo,<<"approved preview">>),
    #{<<"candidate">>:=Candidate,<<"path">>:=Path}=A,
    %% Older merge attempts recorded a journal event without updating the item.
    Held=advance_main(Repo,?EXAMPLE,<<"upstream overlap\n">>),
    erm_work_store:with(Repo,true,fun(S) ->
        Details=#{<<"main">>=>Held,<<"candidate">>=>Candidate,
                  <<"reason">>=><<"Cannot merge concurrent non-Erlang changes to apps/erm/example">>},
        erm_work_store:save(erm_work_store:event(S,id(A),<<"merge_blocked">>,Details))
    end),
    ?assertMatch({ok,#{<<"items">>:=[],<<"blocked">>:=[#{<<"candidate">>:=Candidate}]}},
                 erm_work:batch_plan(Repo)),
    false=sweep(Repo),
    ?assertMatch(#{<<"state">>:=<<"queued">>,<<"merge_check">>:=#{<<"status">>:=<<"blocked">>,
                                                               <<"main">>:=Held}},item(Repo,A)),
    Main=advance_main(Repo,?EXAMPLE,<<"before\n">>),
    Verify=fun(Head,Outcome) -> fun(R,Preview,<<"eunit">>,Log) ->
        ?assertEqual(Head,oid(R,<<Preview/binary,"^1">>)),
        ?assertEqual(Candidate,oid(R,<<Preview/binary,"^2">>)),
        ok=file:write_file(Log,Preview,[exclusive]),Outcome
    end end,
    false=sweep(Repo),
    #{<<"state">>:=<<"queued">>,<<"profile">>:=null,<<"auto_error">>:=<<"Merged preview failed">>,
      <<"preview">>:=Failed}=targets(Repo,A,<<"check">>,Verify(Main,false)),
    ?assert(is_binary(Failed)),
    ?assertMatch({ok,#{<<"items">>:=[]}},erm_work:batch_plan(Repo)),
    ?assertEqual(Candidate,oid(Path,<<"HEAD">>)),
    Before=history(Repo,A),
    false=sweep(Repo),
    ?assertEqual(Before,history(Repo,A)),
    Fixed=advance_main(Repo,<<"apps/damage/example">>,<<"upstream fixed\n">>),
    false=sweep(Repo),
    ?assertMatch(#{<<"state">>:=<<"verification_queued">>,<<"recheck_from">>:=<<"queued">>,
                   <<"retry_main">>:=Fixed,<<"candidate">>:=Candidate},item(Repo,A)),
    #{<<"state">>:=<<"queued">>,<<"profile">>:=<<"eunit">>,<<"auto_error">>:=null,
      <<"preview">>:=Passed}=targets(Repo,A,<<"check">>,Verify(Fixed,true)),
    ?assertNotEqual(Failed,Passed),
    {ok,#{<<"items">>:=[Ready],<<"blocked">>:=[]}}=erm_work:batch_plan(Repo),
    ?assertEqual(id(A),id(Ready)),
    ?assertEqual(Candidate,oid(Path,<<"HEAD">>)),
    ?assertEqual(<<>>,git(Path,["status","--porcelain"])),
    Done=history(Repo,A),
    false=sweep(Repo),
    ?assertEqual(Done,history(Repo,A)),
    {advanced,Fixed}.

blocked_changes(Repo) ->
    A=enqueue(Repo,<<"overlapcheck">>), abort(Repo,A),
    _=advance_main(Repo,?EXAMPLE,<<"competing edit\n">>),
    mark_blocked(Repo,A,#{}),
    {#{<<"verification">>:=[]},_}=tick(Repo,#{},<<"eunit">>),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"merge_check">>:=#{<<"pending">>:=[?EXAMPLE]}},item(Repo,A)),
    Before=history(Repo,A),
    _=tick(Repo,#{},<<"eunit">>),
    ?assertEqual(Before,history(Repo,A)),
    Main=advance_main(Repo,?EXAMPLE,<<"before\n">>),
    false=sweep(Repo),
    ?assertEqual(<<"verification_queued">>,state(Repo,A)),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"preview">>:=P} when is_binary(P),
                 targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->false end)),
    Failed=history(Repo,A),
    false=sweep(Repo),
    ?assertEqual(Failed,history(Repo,A)),
    untouched(A),{advanced,Main}.

blocked_locks(Repo) ->
    A=enqueue(Repo,<<"guard sweep">>),abort(Repo,A),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"upstream\n">>),
    mark_blocked(Repo,A,#{<<"resolution">>=>#{<<"verified">>=>false}}),
    false=sweep(Repo),?assertEqual(<<"review">>,state(Repo,A)),
    mark_blocked(Repo,A,#{<<"resolution">>=>null,<<"codex_handoff">>=>#{}}),
    false=sweep(Repo),?assertEqual(<<"review">>,state(Repo,A)),
    mark_blocked(Repo,A,#{<<"codex_handoff">>=>null}),
    Gate=filename:join(erm_work_worker:home(Repo),<<"verify-queue.lock">>),
    erm_work_os:lock(Gate,fun()->false=sweep(Repo) end),
    ?assertEqual(<<"review">>,state(Repo,A)),
    %% A replacement committed after probing invalidates this result.
    S=erm_work_store:with(Repo,true,fun(X)->X end),
    {I,Key,Result}=erm_work_recheck:probe(S,erm_work_recheck:pending(S)),
    mark_blocked(Repo,A,#{<<"auto_error">>=><<"Verification aborted">>}),
    erm_work_store:with(Repo,true,fun(Now) ->
        ?assertEqual(Now,erm_work_recheck:publish(Now,I,Key,Result))
    end),
    untouched(A),{advanced,Main}.

baseline_rewind(Repo) ->
    A=enqueue(Repo,<<"rewind">>),
    Main0=oid(Repo,<<"HEAD">>),
    _=advance_main(Repo,<<"apps/damage/example">>,<<"new main\n">>),
    strategy(Repo,"merge_first"),
    targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->false end),
    git(Repo,["reset","--hard",Main0]),
    ?assertMatch(#{<<"requeued">>:=[],<<"skipped">>:=[#{<<"reason">>:=<<"Main was rewritten",_/binary>>}]},
        run(Repo,["retry-eligible"])),
    ?assertEqual(<<"review">>,state(Repo,A)), untouched(A).

baseline_inflight(Repo) ->
    A=enqueue(Repo,<<"fail during drift">>),
    _=targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->
        _=advance_main(Repo,<<"apps/damage/example">>,<<"new main during tests\n">>),false end),
    Main=oid(Repo,<<"HEAD">>),
    ?assertMatch(#{<<"requeued">>:=[_]},run(Repo,["retry-eligible"])),
    ?assertMatch(#{<<"state">>:=<<"verified">>,<<"preview_main">>:=Main},
        targets(Repo,A,<<"eunit">>,fun(_,_,_,_)->true end)),
    untouched(A), {advanced,Main}.

baseline_unreached(Repo) ->
    A=enqueue(Repo,<<"old candidate-only failure">>),
    Main=advance_main(Repo,<<"apps/damage/example">>,<<"new main\n">>),
    #{<<"candidate">>:=Candidate,<<"preview_main">>:=Main,<<"preview">>:=null,
      <<"auto_error">>:=<<"Candidate verification failed">>}=targets(Repo,A,<<"eunit">>,
        fun(_,_,_,_)->false end),
    ?assertMatch(#{<<"requeued">>:=[_]},run(Repo,["retry-eligible"])),
    ?assertMatch(#{<<"state">>:=<<"review">>,<<"preview_main">>:=Main,
        <<"auto_error">>:=<<"Merged preview failed">>},targets(Repo,A,<<"eunit">>,fun(_,Commit,_,_)->
            ?assertNotEqual(Candidate,Commit), false end)),
    ?assertMatch(#{<<"requeued">>:=[]},run(Repo,["retry-eligible"])),
    untouched(A), {advanced,Main}.

pool_failure_isolated(Repo) ->
    A=enqueue(Repo,<<"first failure">>), B=enqueue(Repo,<<"independent active">>),
    C=enqueue(Repo,<<"next queued">>),
    IA=id(A), IB=id(B), IC=id(C), Parent=self(),
    {PB,RB}=spawn_monitor(fun()->
        erm_work_auto:one_id(Repo,<<"check">>,fixture,IB,fun(_,Job,_)->
            Parent!{running,self()},
            receive finish -> {passed,maps:get(<<"candidate">>,Job),null} end
        end)
    end),
    try
        receive {running,PB}->ok after 5000->error(no_independent_job) end,
        Failed=erm_work_auto:one_id(Repo,<<"eunit">>,fixture,IA,fun(_,Job,_)->
            ok=file:write_file(maps:get(<<"auto_log">>,Job),<<"ERM FAIL FAST: first failure\n">>),
            throw({work_error,<<"Candidate verification failed">>})
        end),
        ?assertMatch(#{<<"state">>:=<<"review">>,<<"profile">>:=null,
                       <<"auto_error">>:=<<"Candidate verification failed">>},Failed),
        ?assertEqual(<<"auto_verifying">>,state(Repo,B)),
        ?assertMatch(#{<<"auto_job">>:=null,<<"preview">>:=null,<<"preview_log">>:=null},item(Repo,A)),
        ?assertMatch({ok,<<"ERM FAIL FAST:",_/binary>>},file:read_file(maps:get(<<"log">>,Failed))),
        ?assertMatch(#{<<"state">>:=<<"checked">>},erm_work_auto:one_id(Repo,<<"check">>,fixture,IC)),
        PB!finish,
        receive {'DOWN',RB,process,PB,normal}->ok after 5000->error(no_finish) end,
        ?assertEqual(<<"checked">>,state(Repo,B)),
        ?assertEqual(<<"review">>,state(Repo,A))
    after exit(PB,kill) end.
