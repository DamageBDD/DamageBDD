%% Exercise the same request interface as the command line and desktop.
%% Each case owns a disposable repository, two apps and a private user state.
-module(erm_work_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git, [git/2, oid/2]).

-define(TASK, <<"Buy DAMAGE via Lightning once per invoice without NWC">>).
-define(EXAMPLE, <<"apps/damage/example">>).

commands_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun(C) -> ?_test(verify_and_accept(C)) end,
        fun(C) -> ?_test(failed_verification(C)) end,
        fun(C) -> ?_test(scoped_verification(C)) end,
        fun(C) -> ?_test(scoped_options(C)) end,
        fun(C) -> ?_test(conflicting_merge(C)) end,
        fun(C) -> {timeout,45,?_test(conflict_identity(C))} end,
        fun(C) -> {timeout,45,?_test(queued_resolution(C))} end,
        fun(C) -> ?_test(offline_merge_failure(C)) end,
        fun(C) -> ?_test(selection_guards(C)) end,
        fun(C) -> ?_test(merge_guards(C)) end,
        fun(C) -> ?_test(inbox_and_stale_headers(C)) end,
        fun(C) -> ?_test(wrong_scope_and_repair(C)) end,
        fun(C) -> ?_test(checkpoint_and_recover(C)) end,
        fun(C) -> ?_test(interrupted_advance(C)) end,
        fun(C) -> ?_test(learning_recovery(C)) end,
        fun(C) -> ?_test(unambiguous_selection(C)) end,
        fun(C) -> ?_test(trusted_checkouts(C)) end,
        fun(C) -> ?_test(claim_snapshot_finding(C)) end,
        fun(C) -> ?_test(literal_arguments(C)) end,
        fun(C) -> ?_test(protect_ledger(C)) end
    ]}.

setup() ->
    Root = <<"/tmp/erm work ", (erm_work_os:key())/binary>>,
    Repo = filename:join(Root, <<"main checkout">>),
    {ok, Cwd} = file:get_cwd(),
    Env = [{"HOME", Root}, {"XDG_STATE_HOME", filename:join(Root, <<"state">>)},
           {"XDG_CONFIG_HOME", filename:join(Root, <<"config">>)},
           {"ERM_WORK_ECAI", filename:join(Root, <<"snapshot">>)},
           {"ERM_WORK_DEPS", filename:join(Root, <<"missing-deps">>)},
           {"ERM_WORK_MODEL", false}],
    Before = [{Name, os:getenv(Name)} || {Name, _} <- Env],
    Context = #{root => Root, repo => Repo, cwd => Cwd, env => Before},
    ok = file:make_dir(Root),
    try
        ok = file:change_mode(Root, 8#700),
        lists:foreach(fun setenv/1, Env),
        ok = file:make_dir(Repo),
        ok = file:set_cwd(Repo),
        git(Repo, ["init", "-q", "-b", "main"]),
        git(Repo, ["config", "user.name", "Workbench test"]),
        git(Repo, ["config", "user.email", "test@example.invalid"]),
        lists:foreach(fun(Path) ->
            ok = filelib:ensure_dir(Path),
            ok = file:write_file(Path, <<"before\n">>)
        end, [?EXAMPLE, <<"apps/erm/example">>]),
        git(Repo, ["add", "apps"]),
        git(Repo, ["commit", "-qm", "baseline"]),
        Context#{base => oid(Repo, <<"HEAD">>)}
    catch
        Class:Reason:Stack -> cleanup(Context), erlang:raise(Class, Reason, Stack)
    end.

setenv({Key, false}) -> os:unsetenv(Key);
setenv({Key, Value}) -> os:putenv(Key, unicode:characters_to_list(Value)).

cleanup(#{root := Root, cwd := Cwd, env := Env}) ->
    ok = file:set_cwd(Cwd),
    lists:foreach(fun setenv/1, Env),
    ok = file:del_dir_r(Root).

work(Args) ->
    {ok, Result} = erm_work:request(Args),
    ?assert(is_map(Result)),
    _ = json:encode(Result),
    Result.

denied(Args) ->
    {error, Reason} = erm_work:request(Args),
    ?assert(is_binary(Reason) andalso byte_size(Reason) > 0),
    Reason.

exported() ->
    work(["new", ?TASK, "--app", "damage", "--export", "--json"]).

response(C, Item) -> response(C, Item, ?EXAMPLE).

response(#{root := Root}, Item, Name) ->
    Path = filename:join(Root, <<(erm_work_os:key())/binary, ".patch">>),
    Headers = case Item of
        unlabelled -> [];
        #{<<"token">> := Token, <<"base">> := Base} ->
            ["X-ERM-Export: ", Token, "\nX-ERM-Base: ", Base, "\n\n"]
    end,
    ok = file:write_file(Path, [Headers, "diff --git a/", Name, " b/", Name,
                               "\n--- a/", Name, "\n+++ b/", Name,
                               "\n@@ -1 +1 @@\n-before\n+after\n"]),
    Path.

only_item() ->
    #{<<"items">> := [I]} = work(["status", "--json"]),
    I.

checked(C) ->
    Export = exported(),
    Patch = response(C, Export),
    #{<<"state">> := <<"received">>} = work(["import", Patch, "--to", ?TASK]),
    denied(["import", Patch]),
    #{<<"inbox">> := []} = work(["inbox"]),
    #{<<"state">> := <<"review">>, <<"candidate">> := Candidate} = work(["prepare", ?TASK]),
    #{<<"diff">> := Diff} = work(["review", ?TASK]),
    ?assertNotEqual(nomatch, binary:match(Diff, <<"+after">>)),
    denied(["accept", ?TASK]),
    #{<<"state">> := <<"checked">>, <<"candidate">> := Candidate,
      <<"profile">> := <<"check">>, <<"log">> := Log} =
        Result = work(["verify", ?TASK, "--profile", "check"]),
    {ok, Bytes} = file:read_file(Log),
    ?assertNotEqual(nomatch, binary:match(Bytes, Candidate)),
    Result.

verify_and_accept(#{repo := Repo, base := Base} = C) ->
    #{<<"path">> := Path, <<"branch">> := Branch, <<"candidate">> := Candidate} = checked(C),
    ?assertEqual(Base, oid(Path, <<"HEAD">>)),
    Draft = filename:join(Path, <<"uncommitted draft">>),
    ok = file:write_file(Draft, <<"preserve">>),
    denied(["accept", ?TASK]),
    ?assertEqual({ok, <<"preserve">>}, file:read_file(Draft)),
    #{<<"findings">> := [_ | _]} = work(["status"]),
    ok = file:delete(Draft),
    git(Path, ["switch", "-qc", "elsewhere"]),
    denied(["accept", ?TASK]),
    git(Path, ["switch", "-q", Branch]),
    #{<<"state">> := <<"accepted">>} = work(["accept", ?TASK]),
    ?assertEqual(Candidate, oid(Path, <<"HEAD">>)),
    ?assertEqual({ok, <<"after\n">>}, file:read_file(filename:join(Path, ?EXAMPLE))),
    ?assertEqual(Base, oid(Repo, <<"HEAD">>)),
    #{<<"events">> := [_ | _]} = work(["history", ?TASK]).

scoped_options(C) ->
    #{<<"id">> := Id, <<"candidate">> := Commit} = checked(C),
    Before = only_item(),
    History = work(["history", Id]),
    lists:foreach(fun(Args) -> denied(Args) end, [
        ["verify", Id, "--module"], ["verify", Id, "--module="],
        ["verify", Id, "--module", "a,,b"], ["verify", Id, "--module", "a", "--module", "b"],
        ["verify", Id, "--profile", "check", "--module", "a"],
        ["verify", Id, "--module=a", "--profile=compile"],
        ["verify", Id, "--full", "--module=a"], ["verify", Id, "--full", "--full"],
        ["verify", Id, "--full", "--profile=check"], ["verify", Id, "--full=true"],
        ["merge", Id, "--full"], ["retry", Id, "--full"],
        ["merge", Id, "--module=a"], ["retry", Id, "--module=a"],
        ["worker", "start", "--module=a"], ["watch", "--once", "--module=a"]
    ]),
    ?assertEqual(History, work(["history", Id])),
    %% This fixture has no offline dependencies. Exercise both CLI forms
    %% through the real verifier without a network or a sandbox requirement.
    lists:foreach(fun(Args) ->
        Error = denied(["verify", Id | Args]),
        ?assertNotEqual(nomatch, binary:match(Error, <<"Scoped EUnit unavailable">>)),
        ?assertEqual(Before, only_item())
    end, [["--module=a_tests"], ["--profile", "eunit", "--module", "a_tests,b_tests", "--json"]]),
    #{<<"events">> := Events} = work(["history", Id]),
    [A,B] = [json:decode(D) || #{<<"action">> := <<"scoped_verification_finished">>,
                                <<"detail">> := D} <- Events],
    ?assertMatch(#{<<"commit">> := Commit, <<"modules">> := [<<"a_tests">>]}, A),
    #{<<"modules">> := [<<"a_tests">>,<<"b_tests">>], <<"result">> := <<"unavailable">>,
      <<"log">> := Log} = B,
    ?assertNotEqual(maps:get(<<"log">>, A), Log),
    {ok, Text} = file:read_file(Log),
    ?assertNotEqual(nomatch, binary:match(Text, <<"scoped modules a_tests,b_tests">>)).

scoped_verification(#{repo := Repo} = C) ->
    Item = exported(),
    work(["import", response(C, Item)]),
    #{<<"id">> := Id, <<"candidate">> := Commit} = work(["prepare", ?TASK]),
    Store = fun(F) -> erm_work_store:with(Repo, false, F) end,
    Read = fun() -> Store(fun(S) -> erm_work_store:resolve(S, Id) end) end,
    Verify = fun(Effect) ->
        erm_work_flow:verify_modules(Store, Id, <<"a_tests,b_tests">>,
            fun(R, Sha, Csv, _Log) ->
                ?assertEqual({Repo, Commit, <<"a_tests,b_tests">>}, {R, Sha, Csv}),
                Effect()
            end)
    end,
    Original = Read(),
    #{<<"state">> := <<"review">>, <<"scoped_verification">> :=
        #{<<"result">> := <<"passed">>, <<"commit">> := Commit}} = Verify(fun() -> true end),
    ?assertEqual(Original, Read()),
    denied(["accept", Id]),
    denied(["queue", Id]),
    denied(["merge", Id]),
    %% The start event is durable even while the verifier has the lease.
    %% No item transition is needed to recover from a killed diagnostic.
    ?assertMatch(#{<<"scoped_verification">> := #{<<"result">> := <<"unavailable">>,
                                                   <<"reason">> := <<"fixture failure">>}},
        Verify(fun() ->
            #{<<"events">> := Events} = work(["history", Id]),
            #{<<"action">> := <<"scoped_verification_started">>} = lists:last(Events),
            throw({work_error, <<"fixture failure">>})
        end)),
    ?assertEqual(Original, Read()),
    %% Even a failed diagnostic must preserve prior full verification and
    %% preview evidence, including the module hints and timestamps.
    Store(fun(S) ->
        erm_work_store:change(S, Original, <<"fixture">>,
            #{<<"state">> => <<"verified">>, <<"profile">> => <<"eunit">>,
              <<"preview">> => Commit, <<"auto_log">> => <<"full.log">>})
    end),
    Verified = Read(),
    ?assertMatch(#{<<"scoped_verification">> := #{<<"result">> := <<"failed">>}},
                 Verify(fun() -> false end)),
    ?assertEqual(Verified, Read()),
    %% A concurrent repair can supersede the candidate during the build.
    Stale = Verify(fun() -> work(["repair", Id]), true end),
    ?assertMatch(#{<<"state">> := <<"exported">>, <<"scoped_verification">> :=
                   #{<<"result">> := <<"stale">>, <<"commit">> := Commit}}, Stale),
    ?assertMatch(#{<<"candidate">> := null, <<"profile">> := null}, Read()).

failed_verification(C) ->
    checked(C),
    %% No network or build tool is required. The explicit source path is missing.
    denied(["verify", ?TASK, "--profile", "eunit"]),
    #{<<"state">> := <<"review">>, <<"profile">> := null,
      <<"eunit_scope">> := <<"apps/damage">>, <<"detail">> := Log} = only_item(),
    {ok,Scoped} = file:read_file(Log),
    ?assertNotEqual(nomatch,binary:match(Scoped,<<"profile eunit  scope apps/damage">>)),
    denied(["verify", ?TASK, "--full"]),
    #{<<"state">> := <<"review">>, <<"profile">> := null,
      <<"eunit_scope">> := <<"apps/damage">>, <<"detail">> := Log} = only_item(),
    denied(["accept", ?TASK]).

queued(C) ->
    checked(C),
    work(["accept", ?TASK]),
    #{<<"state">> := <<"queued">>} = work(["queue", ?TASK]).

conflicting_merge(#{repo := Repo} = C) ->
    #{<<"id">> := Id} = queued(C),
    ok = file:write_file(?EXAMPLE, <<"upstream\n">>),
    git(Repo, ["commit", "-qam", "conflicting upstream change"]),
    Head = oid(Repo, <<"HEAD">>),
    ?assertNotEqual(nomatch, binary:match(denied(["merge", ?TASK]), <<"Cannot merge">>)),
    ?assertEqual(Head, oid(Repo, <<"HEAD">>)),
    ?assertEqual({ok, <<"upstream\n">>}, file:read_file(?EXAMPLE)),
    #{<<"state">> := <<"queued">>, <<"status_label">> := <<"Merge blocked">>,
      <<"actions">> := Actions, <<"hint">> := Hint} = only_item(),
    ?assert(lists:member(<<"followup">>, Actions)),
    ?assertNotEqual(nomatch, binary:match(Hint, <<"Cannot merge">>)),
    #{<<"parent">> := Id, <<"base">> := Head} = work(["repair", ?TASK, "--onto-main"]).

%% A stale window cannot retarget its edits to a different chat or pair of
%% commits. Planning and invalid submissions leave no ledger evidence.
conflict_identity(#{repo:=Repo}=C) ->
    work(["trust",Repo]),
    #{<<"id">>:=Id,<<"path">>:=WT} = checked(C),
    ok = file:write_file(?EXAMPLE, <<"main\n">>),
    git(Repo,["commit","-qam","main change"]),
    Row = only_item(),
    Plan = fun() -> erm_work:perform(Repo,<<"conflicts">>,Row) end,
    History = fun() -> work(["history",Id]) end,
    Before = History(),
    B = erm_codex_store:bind(Repo,Id),
    D = (erm_codex_store:load(B))#{thread:=<<"prior-thread">>,history:=[#{<<"text">>=><<"first">>}]},
    D = erm_codex_store:save(B,D),
    {ok,#{<<"pin">>:=Pin,<<"conflicts">>:=[#{<<"path">>:=?EXAMPLE}]}} = Plan(),
    Edits = #{?EXAMPLE=><<"merged\n">>},
    Apply = fun() -> erm_work:resolve_conflicts(Repo,Row,Pin,Edits) end,
    L = erm_codex_store:lease(B),
    try
        ?assertMatch({error,<<"Close this item's Codex chat",_/binary>>},Plan()),
        ?assertMatch({error,<<"Close this item's Codex chat",_/binary>>},Apply())
    after erm_codex_store:release(L) end,
    erm_codex_store:save(B,D#{active:=true}),
    ?assertMatch({error,<<"Recover the interrupted Codex turn",_/binary>>},Apply()),
    New = erm_codex_store:save(B,erm_codex_store:append(D,#{<<"text">>=><<"second">>})),
    ?assertMatch({error,<<"The work item or Codex history changed",_/binary>>},Apply()),
    ?assertEqual(New,erm_codex_store:load(B)),
    {ok,#{<<"pin">>:=Pin2}} = Plan(),
    ?assertNotEqual(Pin,Pin2),
    ?assertMatch({error,_},erm_work:resolve_conflicts(Repo,Row,Pin2,#{})),
    Scratch = filename:join(WT,<<"scratch">>),
    ok = file:write_file(Scratch,<<"private">>),
    ?assertMatch({error,_},erm_work:resolve_conflicts(Repo,Row,Pin2,Edits)),
    ?assertEqual({ok,<<"private">>},file:read_file(Scratch)),
    ok = file:delete(Scratch),
    git(Repo,["commit","--allow-empty","-qm","advance main"]),
    ?assertMatch({error,_},erm_work:resolve_conflicts(Repo,Row,Pin2,Edits)),
    ?assertMatch({error,_},erm_work:resolve_conflicts(Repo,only_item(),Pin2,Edits)),
    ?assertEqual(New,erm_codex_store:load(B)),
    ?assertEqual(Before,History()).

%% A conflict can surface after acceptance. Missing dependencies deliberately
%% fail real EUnit startup. Retain the edit, never treat it as a passing check.
queued_resolution(#{repo:=Repo}=C) ->
    work(["trust",Repo]),
    #{<<"id">>:=Id,<<"candidate">>:=Candidate,<<"path">>:=WT,<<"token">>:=Token} = queued(C),
    ok = file:write_file(?EXAMPLE,<<"current\n">>),
    git(Repo,["commit","-qam","concurrent change"]),
    Head = oid(Repo,<<"HEAD">>),
    denied(["merge",Id]),
    Row = only_item(),
    Plan = fun(Item) -> erm_work:perform(Repo,<<"conflicts">>,Item) end,
    {ok,#{<<"pin">>:=Pin}} = Plan(Row),
    Draft = <<"current and proposed\n">>,
    ?assertMatch({error,_},erm_work:resolve_conflicts(Repo,Row,Pin,#{?EXAMPLE=>Draft})),
    Failed = #{<<"state">>:=<<"queued">>,<<"profile">>:=null,<<"candidate">>:=Candidate,
               <<"resolution">>:=#{<<"verified">>:=false,<<"commit">>:=Preview},
               <<"actions">>:=Actions} = only_item(),
    ?assertNot(lists:member(<<"merge">>,Actions)),
    ?assertEqual(Preview,maps:get(<<"preview">>,Failed)),
    ?assertEqual(Head,oid(Repo,<<Preview/binary,"^1">>)),
    ?assertEqual(Candidate,oid(Repo,<<Preview/binary,"^2">>)),
    ?assertMatch({ok,#{<<"conflicts">>:=[#{<<"proposed">>:=Draft}]}},Plan(Failed)),
    ?assertNotEqual(nomatch,binary:match(denied(["merge",Id]),<<"unverified">>)),
    ?assertMatch({error,_},erm_work:perform(Repo,<<"discard_resolution">>,Row)),
    ?assertMatch({ok,#{<<"state">>:=<<"queued">>,<<"resolution">>:=null,
                     <<"token">>:=Token,<<"preview">>:=null,<<"candidate">>:=Candidate}},
        erm_work:perform(Repo,<<"discard_resolution">>,Failed)),
    ?assertEqual(Head,oid(Repo,<<"HEAD">>)),
    ?assertEqual(Candidate,oid(WT,<<"HEAD">>)),
    ?assertEqual({ok,<<"current\n">>},file:read_file(?EXAMPLE)).

offline_merge_failure(#{repo := Repo, base := Base} = C) ->
    queued(C),
    denied(["merge", ?TASK, "--profile", "check"]),
    denied(["merge", ?TASK, "--profile", "eunit"]),
    work(["trust", Repo]),
    #{<<"state">> := <<"queued">>, <<"merge_status">> := <<"unmerged">>,
      <<"status_label">> := <<"Merge verification failed">>, <<"integration">> := Attempt,
      <<"actions">> := Actions, <<"detail">> := FirstLog} = Failed = only_item(),
    ?assert(lists:member(<<"log">>, Actions)),
    ?assert(lists:member(<<"merge">>, Actions)),
    ?assertNot(lists:member(<<"retry">>, Actions)),
    %% The displayed path is not authoritative. Only the ledger log is read.
    {ok, #{<<"log_text">> := Text}} =
        erm_work:perform(Repo, <<"log">>, Failed#{<<"detail">> := ?EXAMPLE}),
    ?assertNotEqual(nomatch, binary:match(Text, Attempt)),
    ?assertNotEqual(nomatch, binary:match(Text, <<"profile eunit  scope apps/damage">>)),
    ?assertMatch({error, _}, erm_work:perform(Repo, <<"merge">>, Failed)),
    #{<<"state">> := <<"queued">>, <<"detail">> := SecondLog, <<"id">> := Parent,
      <<"candidate">> := Candidate, <<"path">> := Path} = Latest = only_item(),
    ?assertNotEqual(FirstLog, SecondLog),
    ?assertMatch({error,_}, erm_work:perform(Repo, <<"report">>, Failed)),
    {ok, #{<<"item">> := #{<<"id">> := New, <<"parent">> := Parent, <<"candidate">> := Candidate,
                             <<"base">> := Base, <<"state">> := <<"review">>},
           <<"report_text">> := Draft}} = erm_work:perform(Repo, <<"report">>, Latest),
    ?assertNotEqual(nomatch, binary:match(Draft, <<"Stage merge">>)),
    ?assertNotEqual(New, Parent),
    #{<<"items">> := Items} = work(["status"]),
    ?assertEqual([<<"superseded">>], [maps:get(<<"state">>,I) || #{<<"id">>:=K}=I <- Items, K=:=Parent]),
    #{dir:=Private} = erm_work_codex:open(Repo,New),
    ?assertEqual({ok,<<"after\n">>},file:read_file(filename:join(Private,?EXAMPLE))),
    ?assertEqual(Candidate, oid(Path, <<"HEAD">>)),
    ?assertEqual(Base, oid(Repo, <<"HEAD">>)),
    ?assertEqual(<<>>, git(Repo, ["status", "--porcelain"])),
    #{<<"outbox">> := []} = work(["learning"]).

queued_diagnostic_test_() ->
    {setup,fun setup/0,fun cleanup/1,fun(C) -> {timeout,30,?_test(queued_diagnostic(C))} end}.

queued_diagnostic(#{repo:=Repo}=C) ->
    #{<<"id">>:=Id,<<"candidate">>:=Candidate} = queued(C),
    Args = ["verify",Id,"--module","a_tests"],
    denied(Args),
    denied(["merge",Id,"--profile","eunit"]),
    Store = fun(F) -> erm_work_store:with(Repo,false,F) end,
    Read = fun() -> Store(fun(S) -> erm_work_store:resolve(S,Id) end) end,
    Before = #{<<"state">>:=<<"queued">>,<<"integration">>:=Merge,<<"profile">>:=null} = Read(),
    ?assertNotEqual(Candidate,Merge),
    %% Exercise the real dispatcher and offline verifier, then simulate a
    %% passing module check without granting authority to merge.
    denied(Args),
    #{<<"events">>:=Events} = work(["history",Id]),
    #{<<"action">>:=<<"scoped_verification_finished">>,<<"detail">>:=D} = lists:last(Events),
    ?assertMatch(#{<<"target">>:=<<"integration">>,<<"commit">>:=Merge,
                   <<"result">>:=<<"unavailable">>},json:decode(D)),
    Verify = fun(F) -> erm_work_flow:verify_modules(Store,Id,<<"a_tests">>,F) end,
    ?assertMatch(#{<<"state">>:=<<"queued">>,<<"scoped_verification">>:=
                   #{<<"result">>:=<<"passed">>,<<"commit">>:=Merge}},
                 Verify(fun(_,Sha,_,_) -> Sha =:= Merge end)),
    ?assertEqual(Before,Read()),
    denied(["verify",Id,"--profile","eunit"]),
    Ref = <<"refs/erm/integration/",Id/binary,"/",Merge/binary>>,
    ?assertMatch(#{<<"scoped_verification">>:=#{<<"result">>:=<<"stale">>}},
                 Verify(fun(_,_,_,_) -> git(Repo,["update-ref","-d",Ref,Merge]), true end)),
    denied(Args),
    ?assertEqual(Before,Read()).

selection_guards(#{repo := Repo} = C) ->
    #{<<"path">> := Linked} = checked(C),
    work(["trust", Repo]),
    work(["trust", Linked]),
    #{<<"actions">> := Actions} = Row = only_item(),
    ?assert(lists:member(<<"verify">>, Actions)),
    ?assertNot(lists:member(<<"accept">>, Actions)),
    ?assertMatch({error, _}, erm_work:perform(Repo, <<"accept">>, Row#{<<"actions">> := [<<"accept">>]})),
    %% Both checkouts share the ledger, but approval is bound to the viewed one.
    ?assertMatch({error, _}, erm_work:perform(Linked, <<"repair">>, Row)),
    {ok, #{<<"state">> := <<"exported">>} = Fresh} = erm_work:perform(Repo, <<"repair">>, Row),
    work(["import", response(C, Fresh)]),
    work(["prepare"]),
    work(["verify", "--profile", "check"]),
    %% Even when the state and available actions match, the old export expired.
    #{<<"state">> := <<"checked">>, <<"actions">> := Actions} = Current = only_item(),
    ?assertMatch({error, _}, erm_work:perform(Repo, <<"repair">>, Row)),
    ?assertEqual(Current, only_item()).

merge_guards(#{repo := Repo, base := Base} = C) ->
    #{<<"candidate">> := Candidate} = queued(C),
    work(["trust", Repo]),
    #{<<"status_label">> := <<"Ready to merge">>, <<"actions">> := Ready} = Row = only_item(),
    ?assert(lists:member(<<"merge">>, Ready)),
    ok = file:write_file(<<"draft">>, <<"preserve">>),
    #{<<"status_label">> := <<"Merge blocked">>, <<"actions">> := Blocked} = only_item(),
    ?assertNot(lists:member(<<"merge">>, Blocked)),
    ?assertMatch({error, _}, erm_work:perform(Repo, <<"merge">>, Row)),
    ?assertEqual({ok, <<"preserve">>}, file:read_file(<<"draft">>)),
    ?assertEqual(Base, oid(Repo, <<"HEAD">>)),
    ok = file:delete(<<"draft">>),
    git(Repo, ["commit", "--allow-empty", "-qm", "another change"]),
    Before = work(["history"]),
    ?assertMatch({error, _}, erm_work:perform(Repo, <<"merge">>, Row)),
    ?assertEqual(Before, work(["history"])),
    %% Another Git client merged the exact candidate outside ERM.
    git(Repo, ["merge", "-q", "--no-edit", Candidate]),
    Main = oid(Repo, <<"HEAD">>),
    #{<<"state">> := <<"queued">>, <<"merge_status">> := <<"candidate_on_main">>,
      <<"merged_commit">> := Candidate, <<"actions">> := Landed} = Current = only_item(),
    ?assertNot(lists:member(<<"merge">>, Landed)),
    ?assertMatch({error, _}, erm_work:perform(Repo, <<"merge">>, Current)),
    ?assertEqual(Main, oid(Repo, <<"HEAD">>)),
    ?assertEqual(Before, work(["history"])),
    #{<<"outbox">> := []} = work(["learning"]).

inbox_and_stale_headers(C) ->
    Old = exported(),
    #{<<"token">> := Fresh} = work(["export", ?TASK]),
    ?assertNotEqual(Fresh, maps:get(<<"token">>, Old)),
    Stale = response(C, Old),
    denied(["import", Stale, "--to", ?TASK]),
    #{<<"inbox">> := [#{<<"digest">> := Digest}]} = work(["inbox"]),
    denied(["associate", Digest, "--to", ?TASK]),
    work(["dismiss", Digest, "--reason", "superseded"]),
    #{<<"inbox">> := []} = work(["inbox"]),
    Plain = response(C, unlabelled),
    denied(["import", Plain]),
    ok = file:delete(Plain),
    work(["associate", filename:basename(Plain), "--to", ?TASK]),
    #{<<"state">> := <<"review">>} = work(["prepare", ?TASK]).

wrong_scope_and_repair(C) ->
    Old = exported(),
    work(["import", response(C, Old, <<"apps/erm/example">>)]),
    denied(["prepare"]),
    #{<<"state">> := <<"repair">>} = only_item(),
    Fresh = work(["repair"]),
    ?assertNotEqual(maps:get(<<"token">>, Old), maps:get(<<"token">>, Fresh)),
    work(["import", response(C, Fresh)]),
    #{<<"state">> := <<"review">>} = work(["prepare"]).

checkpoint_and_recover(#{repo := Repo} = C) ->
    #{<<"path">> := Path, <<"base">> := Base} = Item = exported(),
    git(Repo, ["worktree", "remove", Path]),
    #{<<"path">> := Path} = work(["recover"]),
    ?assert(filelib:is_dir(Path)),
    ok = file:write_file(filename:join(Path, ?EXAMPLE), <<"local edit\n">>),
    git(Path, ["commit", "-qam", "manual change"]),
    denied(["export"]),
    #{<<"base">> := New} = work(["checkpoint"]),
    ?assertNotEqual(Base, New),
    denied(["import", response(C, Item)]),
    work(["rename", "--title", "Ledger update"]),
    #{<<"base">> := New, <<"title">> := <<"Ledger update">>} = work(["export", ?TASK]).

%% Simulate process interruption at the boundaries between a persisted
%% operation and its Git effect. Recovery must inspect the observed HEAD.
pending(Repo, Fields) ->
    erm_work_store:with(Repo, false, fun(Store) ->
        Item = erm_work_store:resolve(Store, ?TASK),
        erm_work_store:change(Store, Item, <<"advance">>, Fields)
    end).

interrupted_advance(#{repo := Repo} = C) ->
    #{<<"path">> := Path, <<"candidate">> := Candidate} = checked(C),
    pending(Repo, #{<<"state">> => <<"accepting">>}),
    #{<<"state">> := <<"review">>, <<"profile">> := null} = work(["recover"]),
    denied(["accept"]),
    work(["verify", "--profile", "check"]),
    pending(Repo, #{<<"state">> => <<"accepting">>}),
    git(Path, ["merge", "--ff-only", Candidate]),
    #{<<"state">> := <<"accepted">>} = work(["recover"]).

learning_recovery(#{repo := Repo, base := Base} = C) ->
    #{<<"candidate">> := Candidate} = queued(C),
    Head = erm_work_git:merge_candidate(Repo, Base, Candidate, <<"apps/damage">>, <<"test integration">>),
    pending(Repo, #{<<"state">> => <<"integrating">>, <<"onto">> => Base,
                    <<"integration">> => Head, <<"profile">> => <<"eunit">>}),
    git(Repo, ["merge", "--ff-only", Head]),
    git(Repo, ["commit", "--allow-empty", "-qm", "main advanced before recovery"]),
    Recovered = oid(Repo, <<"HEAD">>),
    work(["trust", Repo]),
    #{<<"merge_status">> := <<"merged">>, <<"merged_commit">> := Head} = Interrupted = only_item(),
    {ok, #{<<"state">> := <<"pending_learning">>}} = erm_work:perform(Repo, <<"recover">>, Interrupted),
    ?assertEqual(Recovered, oid(Repo, <<"HEAD">>)),
    work(["recover"]),
    #{<<"outbox">> := [#{<<"head">> := Head, <<"receipt">> := null}]} = work(["learning"]),
    git(Repo, ["commit", "--allow-empty", "-qm", "advance main"]),
    Later = oid(Repo, <<"HEAD">>),
    #{<<"state">> := <<"pending_learning">>, <<"main_head">> := Later,
      <<"merge_status">> := <<"merged">>, <<"merged_commit">> := Head,
      <<"status_label">> := <<"Merged · ECAI learning pending"/utf8>>, <<"actions">> := Actions} = only_item(),
    ?assertNot(lists:member(<<"merge">>, Actions)),
    denied(["learned"]),
    #{<<"state">> := <<"completed">>} = work(["learned", "--receipt", "test-cycle-1"]),
    #{<<"status_label">> := <<"Merged · Complete"/utf8>>, <<"merged_commit">> := Head} = only_item(),
    #{<<"outbox">> := [#{<<"receipt">> := <<"test-cycle-1">>}]} = work(["learning"]),
    #{<<"state">> := <<"retired">>} = work(["retire"]),
    #{<<"status_label">> := <<"Merged · Retired"/utf8>>, <<"merged_commit">> := Head} = only_item(),
    #{<<"findings">> := []} = work(["status"]).

unambiguous_selection(#{repo := Repo, base := Base} = C) ->
    #{<<"branch">> := Branch, <<"path">> := Path} = checked(C),
    work(["new", "another DAMAGE purchase"]),
    denied(["accept"]),
    ?assertEqual(Base, oid(Repo, Branch)),
    ok = file:set_cwd(Path),
    #{<<"state">> := <<"accepted">>} = work(["accept"]),
    #{<<"state">> := <<"queued">>} = work(["queue"]),
    ok = file:set_cwd(Repo),
    #{<<"items">> := [_, _]} = work(["find", "DAMAGE"]).

trusted_checkouts(#{repo := Repo}) ->
    denied(["--repo", Repo, "status"]),
    #{<<"trusted">> := Repo} = work(["trust", Repo]),
    #{<<"repos">> := [#{<<"path">> := Repo, <<"available">> := true}]} = work(["repos"]),
    work(["--repo", Repo, "status", "--json"]),
    work(["forget", Repo]),
    denied(["--repo", Repo, "status"]),
    #{<<"repos">> := []} = work(["repos"]).

claim_snapshot_finding(#{base := Head}) ->
    Path = os:getenv("ERM_WORK_ECAI"),
    Id = binary:copy(<<"a">>, 64),
    Source = #{producer => <<"erm_work_ecai">>, schema => 1, branch => <<"main">>,
               head => Head, created_at => erlang:system_time(second),
               learner => #{ready => false}, integration => [], repairs => [],
               vulnerabilities => [#{id => Id, app => <<"erm">>, module => <<"erm_voice">>}],
               modules => [#{module => <<"erm_panel">>, app => <<"erm">>,
                             related => [<<"erm_clock">>]}]},
    ok = file:write_file(Path, json:encode(Source)),
    ok = file:change_mode(Path, 8#600),
    work(["new", "fix panel colours"]),
    #{<<"items">> := [#{<<"title">> := <<"fix panel colours">>}]} = work(["find", "clock"]),
    #{<<"security">> := Id} = work(["claim", "erm_voice"]),
    denied(["claim", "erm_voice"]),
    ok = file:write_file(Path, <<"{">>),
    #{<<"ecai">> := #{<<"connected">> := false}} = work(["status"]).

literal_arguments(#{repo := Repo}) ->
    Title = <<"check $HOME * [wallet] 'quoted'">>,
    #{<<"intent">> := Title, <<"id">> := Id} = work([<<"new">>, Title]),
    #{<<"path">> := Path} = work(["path", Title]),
    #{<<"path">> := Path} = work(["path", Id]),
    denied(["new", "outside scope", "--app", "../other"]),
    denied(["verify", Id, "--profile", "eunit extra"]),
    denied(["merge", Id, "--profile", "check"]),
    #{<<"items">> := [#{<<"state">> := <<"active">>}]} = work(["status"]),
    ?assertEqual(<<>>, git(Repo, ["status", "--porcelain"])).

protect_ledger(#{repo := Repo}) ->
    exported(),
    Ledger = filename:join(Repo, <<".git/erm-work/ledger.etf">>),
    {ok, Original} = file:read_file(Ledger),
    Bytes = <<Original/binary, 1>>,
    ok = file:write_file(Ledger, Bytes),
    denied(["status"]),
    ?assertEqual({ok, Bytes}, file:read_file(Ledger)),
    ok = file:write_file(Ledger, Original),
    Wal = filename:join(Repo, <<".git/erm-work/ledger.sqlite-wal">>),
    ok = file:write_file(Wal, <<"pending">>),
    denied(["status"]),
    ?assertEqual({ok, Original}, file:read_file(Ledger)).
