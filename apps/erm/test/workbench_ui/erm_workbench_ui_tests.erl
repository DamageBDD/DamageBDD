-module(erm_workbench_ui_tests).
-include_lib("eunit/include/eunit.hrl").

-ifdef(ERM_WORKBENCH_UI_ISOLATED).
-export([conflict_checks/0, release_checks/0]).

workbench_test_() -> {timeout, 90, fun workbench/0}.
%% Run the release controls without needing a prior merge or a particular layout.
release_checks() ->
    with_window(fun(Pid, Repo, _Downloads, _Window, Widgets) ->
        W = widget_lookup(Pid, Widgets),
        Read = reader(W),
        Click = fun(K) ->
            ?assert(Read(K, show)),
            ?assert(Read(K, enable)),
            press(Pid, W, K)
        end,
        State = fun() -> sys:get_state(Pid) end,
        Head = fun() -> erm_work_git:oid(Repo, <<"refs/heads/main">>) end,
        ok = gtkgs:config(W(wb_repo), {text, Repo}),
        press(Pid, W, wb_trust),
        wait(fun() -> case State() of
            #{target := Repo, job := idle} -> true;
            _ -> false
        end end),
        with_verifier(fun() -> release_checks(Pid, Repo, Read, Click, State, Head, Head()) end)
    end).

conflict_checks() ->
    with_window(fun(Pid, Repo, _Downloads, _Window, Widgets) ->
        W = widget_lookup(Pid, Widgets),
        ok = gtkgs:config(W(wb_repo), {text, Repo}),
        press(Pid, W, wb_trust),
        wait(fun() -> case sys:get_state(Pid) of
            #{target := Repo, job := idle} -> true;
            _ -> false
        end end),
        conflict_suite(Pid, Repo, Widgets),
        %% Finish any pending refresh before removing the temporary checkout.
        press(Pid, W, wb_forget),
        wait(fun() -> case sys:get_state(Pid) of
            #{target := undefined, job := idle, poll := idle} -> true;
            _ -> false
        end end)
    end).

conflict_suite(Pid, Repo, Widgets) ->
    with_verifier(fun() ->
        Unapproved = queued_preview(Repo),
        clean_previews(Pid, Repo, Widgets),
        resolve_conflicts(Pid, Repo, Widgets),
        merge_ready(Pid, Repo, Widgets, Unapproved)
    end).

with_window(Fun) ->
    Repo = unicode:characters_to_binary(os:getenv("WB_TEST_DIR")),
    Downloads = filename:join(os:getenv("HOME"), "Downloads"),
    ok = file:make_dir(Downloads),
    true = os:putenv("ERM_WORK_DOWNLOADS", Downloads),
    true = os:putenv("ERM_WORK_DEPS", filename:join(os:getenv("HOME"), "missing-deps")),
    erm_work_git:git(Repo, ["config", "user.name", "Test"]),
    erm_work_git:git(Repo, ["config", "user.email", "test@example.invalid"]),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_chat_test_backend,
                                         gs => #{test_mode => true}}),
    unlink(Sup),
    try
        {ok, Pid} = erm_workbench:show(),
        ok = erm_workbench:show(),
        Window = maps:get(window, sys:get_state(Pid)),
        Widgets = collect(Window, #{}),
        wait(fun() -> maps:get(job, sys:get_state(Pid)) =:= idle end),
        default_workflow(Pid, Widgets),
        Fun(Pid, Repo, Downloads, Window, Widgets)
    after
        erm_workbench:close(), gen_server:stop(Sup)
    end.

workbench() ->
    with_window(fun(Pid, Repo, Downloads, Window, Widgets) ->
        W = widget_lookup(Pid, Widgets),
        Read = reader(W),
        Set = fun(K, T) -> ok = gtkgs:config(W(K), {text, T}) end,
        Click = fun(K, Prefix) ->
            %% Wait for the specific action, not the pre-click idle state.
            press(Pid, W, K),
            wait(fun() ->
                binary:match(Read(wb_note, label), Prefix) =:= {0, byte_size(Prefix)}
                    andalso maps:get(job, sys:get_state(Pid)) =:= idle
            end)
        end,
        ?assertEqual(<<>>, Read(wb_repo, text)),
        ?assertEqual(false, Read(wb_copy, enable)),
        %% Static controls are visible even when disabled. Contextual
        %% confirmation controls must remain hidden until requested.
        [?assertEqual({K, true}, {K, Read(K, show)}) ||
            K <- [wb_copy, wb_refresh, wb_release, wb_workflow]],
        [?assertEqual({K, false}, {K, Read(K, show)}) ||
            K <- [wb_confirm, wb_cancel, wb_abort]],
        Set(wb_repo, <<"relative">>),
        ?assertEqual(scrolled, Read(wb_browser, type)),
        lists:foreach(fun({Width, Mode, Columns, Settings}) ->
            Pid ! {gtkgs, wb_window, configure, undefined, [Width, 640]},
            ?assertEqual(Mode, maps:get(layout, sys:get_state(Pid))),
            ?assertEqual(Columns, maps:get(homogeneous, Read(wb_columns, options))),
            ?assertEqual(Settings, maps:get(homogeneous, Read(wb_settings, options))),
            ?assertEqual(<<"relative">>, Read(wb_repo, text))
        end, [{1100, medium, false, true},
              {1360, wide, true, false},
              {0, wide, true, false},
              {1359, medium, false, true},
              {1099, stacked, false, false}]),
        Click(wb_refresh, <<"Enter the absolute">>),
        Set(wb_repo, Repo),
        Click(wb_refresh, <<"Inspect this checkout">>),
        ?assertEqual([], Read(wb_recent, items)),
        Click(wb_trust, <<"0 work items">>),
        ?assertEqual([Repo], Read(wb_recent, items)),
        ?assertMatch(<<"Describe a task", _/binary>>, Read(wb_hint, label)),
        ?assertMatch(<<"ECAI snapshot unavailable", _/binary>>, Read(wb_ecai, label)),
        wait(fun()->Read(wb_pool,show) andalso Read(wb_pool_mode,enable) andalso
                    Read(wb_pool_workers,text)=:=<<"1">> end),
        ?assertEqual(true,Read(wb_retry_eligible,enable)),
        Click(wb_retry_eligible,<<"Requeued 0 stale candidate(s); 0 blocked.">>),
        ?assertEqual(<<"Fail fast">>,Read(wb_pool_mode,label)),
        ?assertEqual(<<"Candidate first">>,Read(wb_pool_strategy,label)),
        ?assertEqual(<<"30000">>,Read(wb_pool_timeout,text)),
        ?assertEqual(true,Read(wb_pool_strategy,enable)),
        press(Pid, W, wb_pool_strategy),
        wait(fun()->Read(wb_pool_strategy,label)=:=<<"Merge first">> end),
        press(Pid, W, wb_pool_mode),
        wait(fun()->Read(wb_pool_mode,label)=:=<<"Collect all failures">> end),
        Set(wb_pool_workers,<<"2">>),
        Set(wb_pool_schedulers,<<"8">>),
        Set(wb_pool_timeout,<<"45000">>),
        Click(wb_pool_apply,<<"Verifier pool settings saved">>),
        ?assertMatch(#{max_workers:=2,schedulers:=8,verification_mode:=<<"collect_all">>,verification_strategy:=<<"merge_first">>,lock_timeout_ms:=45000},
                     erm_work_pool:settings(erm_work_worker:home(Repo))),
        Set(wb_pool_timeout,<<"99">>),
        Click(wb_pool_apply,<<"Invalid verifier pool setting">>),
        ?assertEqual(45000,maps:get(lock_timeout_ms,erm_work_pool:settings(erm_work_worker:home(Repo)))),
        Set(wb_pool_timeout,<<"45000">>),
        Set(wb_pool_workers,<<"0">>),
        Click(wb_pool_apply,<<"Invalid verifier pool setting">>),
        ?assertEqual(2,maps:get(max_workers,erm_work_pool:settings(erm_work_worker:home(Repo)))),
        wait(fun()->Read(wb_pool_mode,label)=:=<<"Collect all failures">> end),
        press(Pid, W, wb_pool_mode),
        wait(fun()->Read(wb_pool_mode,label)=:=<<"Fail fast">> end),
        Set(wb_pool_workers,<<"1">>),
        Set(wb_pool_schedulers,<<"4">>),
        Click(wb_pool_apply,<<"Verifier pool settings saved">>),
        ?assertEqual(<<"fail_fast">>,erm_work_pool:verification_mode(Repo)),
        ?assertEqual(<<"merge_first">>,erm_work_pool:verification_strategy(Repo)),
        ?assertEqual(<<"Merge first">>,Read(wb_pool_strategy,label)),
        Click(wb_new, <<"Describe">>),
        Set(wb_query, <<"Repair wallet $(touch injected)">>),
        Click(wb_find, <<"0 work items">>),
        ?assertEqual([], Read(wb_rows, children)),
        ?assertNot(filelib:is_dir(filename:join(Repo, <<".git/worktrees">>))),
        Click(wb_new, <<"Worktree created">>),
        ?assertMatch([_], Read(wb_rows, children)),
        ?assertEqual(true, Read(wb_export, show)),
        ?assertEqual(<<"↑  Create snapshot"/utf8>>, Read(wb_export, label)),
        ?assertMatch(#{accessible_label := <<"Create snapshot">>}, Read(wb_export, options)),
        ?assertEqual(false, Read(wb_merge, show)),
        ?assertEqual(true, Read(wb_copy, enable)),
        ?assertMatch(<<"Prepare an archive", _/binary>>, Read(wb_hint, label)),
        ?assertNotEqual(nomatch, binary:match(Read(wb_command, label), <<" export ">>)),
        Click(wb_copy_command, <<"Command copied.">>),
        ?assertEqual(Read(wb_command, label), Read(wb_window, clipboard_text)),
        ?assertEqual(nomatch, binary:match(Read(wb_command, label), <<"injected">>)),
        Click(wb_copy, <<"Worktree path copied.">>),
        Path = Read(wb_window, clipboard_text),
        ?assert(filelib:is_file(filename:join(Path, <<"apps/erm/example.erl">>))),
        ?assertNot(filelib:is_file(filename:join(Repo, <<"injected">>))),
        Draft = filename:join(Path, <<"untracked">>),
        ok = file:write_file(Draft, <<"changes">>),
        Click(wb_refresh, <<"1 work item">>),
        ?assertEqual(false, Read(wb_export, show)),
        ?assertMatch([_ | _], Read(wb_attention, items)),
        ?assertEqual({ok, <<"changes">>}, file:read_file(Draft)),
        ?assertMatch(<<"Preserve uncommitted", _/binary>>, Read(wb_hint, label)),
        ?assertEqual(<<"git -C '", Path/binary, "' status --short">>, Read(wb_command, label)),
        Click(wb_copy, <<"Worktree path copied.">>),
        Set(wb_query, <<"wallet">>),
        Click(wb_find, <<"1 work item">>),
        ?assertMatch([_], Read(wb_rows, children)),
        Set(wb_query, <<"unrelated">>),
        Click(wb_find, <<"0 work items">>),
        ?assertEqual([], Read(wb_rows, children)),
        ?assertEqual(false, Read(wb_copy, enable)),
        ?assertEqual(false, Read(wb_copy_command, enable)),
        ?assertEqual(<<>>, Read(wb_command, label)),
        Other = unicode:characters_to_binary(os:getenv("WB_OTHER_DIR")),
        Set(wb_repo, Other),
        Click(wb_trust, <<"0 work items">>),
        wait(fun() -> Read(wb_recent, items) =:= [Other, Repo] andalso
                      maps:get(job, sys:get_state(Pid)) =:= idle end),
        wait(fun()->Read(wb_pool_strategy,label)=:=<<"Candidate first">> andalso
                    Read(wb_pool_strategy,enable) andalso Read(wb_pool_timeout,text)=:=<<"30000">> end),
        ok = gtkgs:inject(W(wb_recent), selection_changed, #{index => 1}),
        wait(fun() -> Read(wb_repo, text) =:= Repo andalso
                      Read(wb_rows, children) =/= [] andalso
                      maps:get(job, sys:get_state(Pid)) =:= idle end),
        wait(fun()->Read(wb_pool_strategy,label)=:=<<"Merge first">> andalso Read(wb_pool_timeout,text)=:=<<"45000">> end),
        press(Pid, W, wb_pool_strategy),
        wait(fun()->Read(wb_pool_strategy,label)=:=<<"Candidate first">> end),
        Click(wb_pool_apply,<<"Verifier pool settings saved">>),
        ok = gtkgs:inject(Window, hidden, #{}),
        wait(fun() -> whereis(erm_workbench) =:= undefined end),
        ?assertEqual([], gtkgs:stylesheets()),
        PreviousModels = application:get_env(erm, codex_models),
        ok = application:set_env(erm, codex_models, #{<<"fixture">> => [<<"one">>, <<"two">>]}),
        {ok, Pid2} = erm_workbench:show(),
        wait(fun() -> maps:get(job, sys:get_state(Pid2)) =:= idle end),
        Second = collect(maps:get(window, sys:get_state(Pid2)), #{}),
        default_workflow(Pid2, Second),
        ?assertEqual(Repo, gtkgs:read(maps:get(wb_repo, Second), text)),
        ?assertMatch([_], gtkgs:read(maps:get(wb_rows, Second), children)),
        ?assertMatch(<<"Preserve uncommitted", _/binary>>, gtkgs:read(maps:get(wb_hint, Second), label)),
        {ok, WorkSup} = erm_work_sup:start_link(),
        unlink(WorkSup),
        {Id, Base} = try session(Pid2, Repo, Downloads, Second)
                     after gen_server:stop(WorkSup) end,
        with_verifier(fun() -> merge(Pid2, Repo, Id, Base, Second) end),
        try codex(Pid2, Repo, Second)
        after
            case PreviousModels of
                undefined -> application:unset_env(erm, codex_models);
                {ok, OldModels} -> application:set_env(erm, codex_models, OldModels)
            end
        end,
        conflict_suite(Pid2, Repo, Second),
        ok = gtkgs:inject(maps:get(wb_forget, Second), clicked, #{}),
        wait(fun() -> gtkgs:read(maps:get(wb_repo, Second), text) =:= <<>> andalso
                      maps:get(job, sys:get_state(Pid2)) =:= idle end),
        ?assertEqual([Other], gtkgs:read(maps:get(wb_recent, Second), items)),
        ?assertEqual([], gtkgs:read(maps:get(wb_rows, Second), children)),
        ?assertEqual([], gtkgs:read(maps:get(wb_action_host, Second), children)),
        ?assertEqual({ok, <<"changes">>}, file:read_file(Draft))
    end).

default_workflow(Pid, Widgets) ->
    W = widget_lookup(Pid, Widgets),
    ?assert(maps:is_key(workflow, sys:get_state(Pid))),
    ?assert(gtkgs:read(W(wb_flow_host), show)),
    ?assertNot(gtkgs:read(W(wb_browser), show)),
    ?assertNot(gtkgs:read(W(wb_feedback_cancel), show)),
    ?assert(gtkgs:read(W(wb_provider), show)),
    ?assert(gtkgs:read(W(wb_model), show)),
    Resize = fun(Width, Axis, QueueWidth) ->
        ok = gtkgs:config(W(wb_window), {allocated_width, Width}),
        wait(fun() ->
            Flow = maps:get(workflow, sys:get_state(Pid)),
            maps:get(axis, Flow) =:= Axis andalso maps:get(queue_width, Flow, 0) =:= QueueWidth
        end),
        ?assertEqual(QueueWidth, maps:get(min_width, gtkgs:read(W(wb_flow_queue), options)))
    end,
    Resize(2048, horizontal, 655),
    Resize(1366, horizontal, 437),
    Resize(800, vertical, 338),
    #{feedback_on := Enabled,feedback_toggle := Stamp} = sys:get_state(Pid),
    ok = gtkgs:inject(W(wb_feedback_toggle), clicked, #{}),
    wait(fun() -> maps:get(feedback_on,sys:get_state(Pid)) =/= Enabled end),
    Pid ! {gtkgs,wb_feedback_toggle,click,Stamp,[]},
    ?assertEqual(not Enabled,maps:get(feedback_on,sys:get_state(Pid))),
    ok = gtkgs:inject(W(wb_feedback_toggle), clicked, #{}),
    wait(fun() -> maps:get(feedback_on,sys:get_state(Pid)) =:= Enabled end),
    press(Pid, W, wb_workflow),
    wait(fun() -> not maps:is_key(workflow, sys:get_state(Pid)) end),
    ?assert(gtkgs:read(W(wb_browser), show)).

%% Open the same failed item with updates enabled, then paused after review.
%% The workflow owns its controls and timer, never the card's review or job.
workflow_panel(Pid, W, Watching) ->
    State = fun() -> sys:get_state(Pid) end,
    Snapshot = fun() ->
        {maps:with([selected, rows, reviewed, previewed, viewer, job, watching, confirm], State()),
         gtkgs:read(W(wb_query), text)}
    end,
    #{selected := Id, job := idle, watching := Watching} = State(),
    Before = Snapshot(),
    press(Pid, W, wb_workflow),
    wait(fun() -> maps:is_key(workflow, State()) end),
    Flow = fun() -> maps:get(workflow, State()) end,
    #{item := #{<<"id">> := Id} = Item, gate := none, stamp := Stamp} = Flow(),
    ?assert(is_reference(Stamp)),
    ?assert(erm_work_visual_model:retryable(Item)),
    Host = W(wb_flow_host),
    ?assert(gtkgs:read(Host, show)),
    ?assertNot(gtkgs:read(W(wb_browser), show)),
    #{wb_flow_page := Page, wb_flow_list := List, wb_flow_retry := Retry,
      wb_flow_cancel := Cancel} = collect(Host, #{}),
    ?assertEqual(listbox, gtkgs:read(List, type)),
    ?assertMatch([_ | _], gtkgs:read(List, items)),
    ?assertEqual(Watching, gtkgs:read(Retry, show)),
    case Watching of
        true ->
            feedback_cancel(Pid, W, Item),
            ?assertEqual(Stamp, gtkgs:read(Retry, data)),
            ok = gtkgs:inject(Retry, clicked, #{}),
            wait(fun() -> maps:get(gate, Flow()) =/= none end),
            #{gate := {#{<<"id">> := Id}, _}, stamp := Armed} = Flow(),
            ?assertNotEqual(Stamp, Armed),
            ?assertEqual(Armed, gtkgs:read(Cancel, data)),
            ok = gtkgs:inject(Cancel, clicked, #{}),
            wait(fun() -> maps:get(gate, Flow()) =:= none end),
            ?assertNotEqual(Armed, maps:get(stamp, Flow()));
        false ->
            %% Even a direct event for the paused selection must not arm retry.
            Pid ! {gtkgs, wb_flow_retry, click, Stamp, []},
            ?assertEqual(none, maps:get(gate, Flow()))
    end,
    Timer = maps:get(timer, Flow()),
    ?assert(is_reference(Timer)),
    press(Pid, W, wb_workflow),
    wait(fun() -> not maps:is_key(workflow, State()) end),
    ?assertEqual(false, erlang:read_timer(Timer)),
    ?assertMatch({error, {object_not_found, _}}, gtkgs:read(Page, name)),
    ?assertNot(gtkgs:read(Host, show)),
    ?assert(gtkgs:read(W(wb_browser), show)),
    ?assertEqual(Before, Snapshot()),
    case Watching of
        true ->
            workflow_expiry(Pid, W, Item),
            ?assertEqual(Before, Snapshot());
        false -> ok
    end,
    Stamp.

%% Exercise the real pinned cancel control without launching a Codex turn.
%% Simulate the local preparation reply with a ticket that has no thread.
feedback_cancel(Pid,W,Item) ->
    Ref = make_ref(), Mon = make_ref(),
    sys:replace_state(Pid, fun(#{feedback_jobs := Jobs}=S) ->
        Preparing = S#{feedback_on := true, feedback := #{ref => Ref,phase => preparing,item => Item},
                       feedback_jobs := Jobs#{Mon => {prepare,Ref,Item}}},
        erm_work_feedback_ui:done(Mon,{feedback_result,{ok,#{}}},Preparing)
    end),
    Cancel = W(wb_feedback_cancel),
    ?assert(gtkgs:read(Cancel,show)),
    ?assertEqual(Ref,gtkgs:read(Cancel,data)),
    Pid ! {gtkgs,wb_feedback_cancel,click,make_ref(),[]},
    ?assertMatch(#{feedback := #{phase := countdown}},sys:get_state(Pid)),
    ok = gtkgs:inject(Cancel,clicked,#{}),
    wait(fun() -> not gtkgs:read(Cancel,show) end),
    Pid ! {feedback_tick,Ref},
    ?assertMatch(#{feedback := #{phase := notice}, feedback_jobs := #{}},sys:get_state(Pid)),
    ?assertEqual(0,map_size(maps:get(feedback_jobs,sys:get_state(Pid)))).

%% Advance the deadline inside the GTKGS owner. Intercept the request
%% before Workbench dispatch so this test never queues a real retry.
workflow_expiry(Pid, W, Item) ->
    press(Pid, W, wb_workflow),
    wait(fun() -> maps:is_key(workflow, sys:get_state(Pid)) end),
    sys:replace_state(Pid, fun(#{workflow := #{ref := Ref}} = S) ->
        Tick = {work_visual,Ref,tick},
        Due = fun(#{workflow := #{stamp := Stamp}} = Current, Pin, Offset) ->
            #{workflow := F} = Armed =
                erm_work_visual:event({gtkgs,wb_flow_retry,click,Stamp,[]},Current),
            #{gate := {Item,_},timer := Timer} = F,
            erlang:cancel_timer(Timer),
            End = erlang:monotonic_time(millisecond) + Offset,
            erm_work_visual:event(Tick,Armed#{workflow := F#{gate := {Pin,End}}})
        end,
        #{workflow := #{gate := none}} = Stale = Due(S,Item#{<<"candidate">> := <<"old">>},0),
        #{workflow := #{gate := none}} = Late = Due(Stale,Item,-2000),
        {dispatch,wb_retry,Item,Closed} = Due(Late,Item,0),
        false = maps:is_key(workflow,Closed),
        Closed
    end),
    ?assertNot(maps:is_key(workflow,sys:get_state(Pid))).

session(Pid, Repo, Downloads, Widgets) ->
    State = fun() -> sys:get_state(Pid) end,
    W = widget_lookup(Pid, Widgets),
    Read = reader(W),
    Click = fun(K) -> press(Pid, W, K) end,
    ?assertEqual(true, maps:get(watching, State())),
    Click(wb_watch),
    %% A double-click must pause once, even when the first event finishes immediately.
    ok = gtkgs:inject(W(wb_watch), clicked, #{}),
    wait(fun() -> maps:get(watching, State()) =:= false andalso maps:get(poll, State()) =:= idle end),
    PausedCursor = maps:get(cursor, State()),
    ?assertEqual(<<"Resume updates">>, Read(wb_watch, label)),
    Query = <<"Parallel wallet tab">>,
    ok = gtkgs:config(W(wb_query), {text, Query}),
    Home = erm_work_worker:home(Repo),
    wait(fun()->maps:get(<<"state">>,erm_work_worker:status(Home))=:=<<"running">> end),
    _=erm_work_pool:configure(Repo,1,4,undefined,undefined,100),
    Parent=self(), Lock=filename:join(Home,<<"native.lock">>),
    {Holder,Ref}=spawn_monitor(fun()->erm_work_os:lock(Lock,fun()->
        Parent!locked,receive unlock->ok after 5000->error(lock_timeout) end
    end) end),
    receive locked->ok after 2000->error(no_lock) end,
    try
        Click(wb_session),
        wait(fun()-> binary:match(Read(wb_note,label),<<"Workbench is busy">>)=/=nomatch
             andalso maps:get(job,State())=:=idle end)
    after Holder!unlock end,
    receive {'DOWN',Ref,process,Holder,normal}->ok after 2000->error(no_release) end,
    RequestDigest=erm_work_flow:request_digest(<<"session">>,Query,<<"apps/erm">>,null),
    Draft=filename:join(Home,<<"ui-request-",RequestDigest/binary>>),
    {ok,RequestKey}=file:read_file(Draft),
    _=erm_work_pool:configure(Repo,1,4,undefined,undefined,30000),
    Click(wb_session),
    wait(fun() -> binary:match(Read(wb_note, label), <<"Snapshot ready">>) =/= nomatch end),
    [#{<<"token">> := Token, <<"base">> := Base, <<"archive">> := Archive, <<"id">> := Id,
       <<"request_id">>:=RequestKey}] = maps:get(rows, State()),
    wait(fun()->not filelib:is_regular(Draft) end),
    ?assert(filelib:is_regular(Archive)),
    ?assertEqual(<<"Copy archive path">>, Read(wb_copy_extra, label)),
    Click(wb_copy_extra),
    wait(fun() -> Read(wb_window, clipboard_text) =:= Archive end),
    Click(wb_copy_prompt),
    wait(fun() -> binary:match(Read(wb_note, label), <<"Prompt copied">>) =/= nomatch end),
    Prompt = Read(wb_window, clipboard_text),
    ?assertNotEqual(nomatch, binary:match(Prompt, <<"erm-",Token/binary,".patch">>)),
    ?assertNotEqual(nomatch, binary:match(Prompt, <<"X-ERM-Export: ",Token/binary,"\nX-ERM-Base: ",Base/binary>>)),
    ?assertEqual(nomatch, binary:match(Prompt, Repo)),
    %% An active search and a draft for the next task must survive a watcher refresh.
    ok = gtkgs:config(W(wb_query), {text, <<"Parallel">>}),
    Click(wb_find),
    wait(fun() -> element(2, maps:get(view, State())) =:= {find, <<"Parallel">>}
                 andalso maps:get(job, State()) =:= idle end),
    ok = gtkgs:config(W(wb_query), {text, <<"My next feature">>}),
    Patch = filename:join(Downloads, <<"erm-", Token/binary, ".patch">>),
    ok = file:write_file(Patch, [
        "X-ERM-Export: ",Token,"\nX-ERM-Base: ",Base,"\n\n",
        "diff --git a/apps/erm/example.erl b/apps/erm/example.erl\n",
        "--- a/apps/erm/example.erl\n+++ b/apps/erm/example.erl\n",
        "@@ -1 +1 @@\n-test\n+example\n"]),
    %% A paused view cannot pause automatic intake on the ERM node.
    wait(fun() ->
        case erm_work:request(["--repo",Repo,"status"]) of
            {ok,#{<<"items">>:=Rows}} ->
                lists:any(fun(I) -> maps:get(<<"id">>,I)=:=Id andalso
                                    maps:get(<<"state">>,I)=:= <<"review">> end, Rows);
            _ -> false
        end
    end),
    ?assertEqual(PausedCursor, maps:get(cursor, State())),
    [#{<<"state">> := <<"exported">>}] = maps:get(rows, State()),
    Click(wb_watch),
    wait(fun() -> maps:get(watching, State()) end),
    wait(fun() ->
        case maps:get(rows, State()) of
            [#{<<"id">> := Id, <<"patch">> := Digest, <<"state">> := <<"review">>,
               <<"auto_error">> := Error}] when is_binary(Digest), is_binary(Error) -> true;
            _ -> false
        end
    end),
    ?assertEqual(<<"My next feature">>, Read(wb_query, text)),
    ?assertEqual(Id, maps:get(selected, State())),
    ?assertEqual(undefined, maps:get(prompt, State())),
    ?assertEqual(<<"Copy log path">>, Read(wb_copy_extra, label)),
    ?assertEqual(Base, erm_work_git:oid(Repo, <<"refs/heads/main">>)),
    ?assert(filelib:is_file(Patch)),
    FirstStamp = workflow_panel(Pid, W, true),
    Click(wb_watch),
    wait(fun() -> not maps:get(watching, State()) andalso maps:get(poll, State()) =:= idle end),
    Label = Read(title, label),
    ?assertMatch(<<"⚠"/utf8, _/binary>>, Label),
    ?assertNotEqual(nomatch, binary:match(Label, <<"Verification failed">>)),
    ?assertEqual(false, Read(wb_merge, show)),
    ?assertEqual(false, Read(wb_accept, show)),
    ?assertEqual(true, Read(wb_verify, show)),
    [#{<<"candidate">> := SHA}] = maps:get(rows, State()),
    responsive_layout(Pid, W, Read),
    inspect(Pid, Widgets, wb_log, <<"Candidate ", SHA/binary>>),
    inspect(Pid, Widgets, wb_history, <<"auto_failed">>),
    inspect(Pid, Widgets, wb_review, <<"+example">>),
    ?assertNotEqual(undefined, maps:get(reviewed, State())),
    ?assertNotEqual(FirstStamp, workflow_panel(Pid, W, false)),
    ?assertEqual(false, Read(wb_accept, show)),
    %% A downloaded patch has no Codex thread. Only confirmation may bind
    %% a new chat to the failed candidate, and opening it must not send.
    ?assert(Read(wb_report, show)),
    Click(wb_report),
    wait(fun() -> Read(wb_confirm, show) end),
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm, show) end),
    ?assertEqual(#{}, maps:get(chats, State())),
    ?assertMatch([#{<<"token">> := Token}], maps:get(rows, State())),
    Click(wb_report),
    wait(fun() -> Read(wb_confirm, show) end),
    Click(wb_confirm),
    wait(fun() ->
        #{job := Job, chats := Chats} = State(),
        Job =:= idle andalso map_size(Chats) =:= 1
    end),
    [{{Repo, Id, Fresh}, Chat}] = maps:to_list(maps:get(chats, State())),
    try
        ?assert(is_binary(Fresh) andalso Fresh =/= Token),
        ?assertMatch([#{<<"id">> := Id, <<"token">> := Fresh, <<"candidate">> := SHA,
                        <<"state">> := <<"review">>}], maps:get(rows, State())),
        Controls = collect(maps:get(window, sys:get_state(Chat)), #{}),
        Composer = maps:get(cd_composer, Controls),
        wait(fun() -> gtkgs:read(maps:get(cd_send_report, Controls), show)
                      andalso gtkgs:read(Composer, editable) end),
        Report = gtkgs:read(Composer, text),
        ?assertNotEqual(nomatch, binary:match(Report, SHA)),
        ?assertNotEqual(nomatch, binary:match(Report, <<"Verification unavailable">>)),
        ?assertNot(gtkgs:read(Composer, submit_on_enter)),
        ?assertNot(maps:get(busy, erm_chat:status(Chat))),
        ?assertEqual([], codex_requests())
    after
        ok = erm_chat:stop(Chat)
    end,
    %% Pause updates did not disable the persistent worker. Its separate
    %% stop control should persist the policy even in this paused window.
    ?assert(Read(wb_stop_worker, show)),
    Click(wb_stop_worker),
    wait(fun() -> maps:get(job, State()) =:= idle andalso Read(wb_start_worker, show) end),
    {ok, #{<<"policy_enabled">> := false}} = erm_work:request(["--repo",Repo,"worker","status"]),
    {Id, Base}.

%% Exercise the live window with a selected card, a draft and polling paused.
%% Set the fake GTK allocation, then wait for a complete measurement even
%% when the width should leave the layout unchanged.
responsive_layout(Pid, W, Read) ->
    ?assertEqual([W(wb_checkout), W(wb_automation)], Read(wb_controls, children)),
    ?assertEqual([W(wb_queue_pane), W(wb_inspector)], Read(wb_workspace, children)),
    ?assertEqual(W(wb_queue_pane), Read(wb_list, parent)),
    ?assertEqual(W(wb_inspector), Read(wb_viewer, parent)),
    ?assertEqual(W(wb_inspector), Read(wb_action_host, parent)),
    ?assertEqual(1, length(Read(wb_action_host, children))),
    [Group] = Read(wb_action_host, children),
    ?assert(gtkgs:read(Group, show)),
    ?assertEqual(W(wb_inspector), Read(wb_attention, parent)),
    ?assertEqual(Read(wb_browser, parent), Read(wb_confirmation, parent)),
    ?assertEqual(Read(wb_browser, parent), Read(wb_conflict_panel, parent)),
    Snapshot = fun() ->
        {maps:with([selected, cards, viewer, watching, confirm], sys:get_state(Pid)),
         Read(wb_query, text), Read(wb_item_title, label), Read(wb_diff, text)}
    end,
    Resize = fun(Width, Direction) ->
        ok = gtkgs:config(W(wb_window), {allocated_width, Width}),
        Ref = maps:get(layout_ref, sys:get_state(Pid)),
        wait(fun() -> Ref =/= maps:get(layout_ref, sys:get_state(Pid)) end),
        lists:foreach(fun(Name) ->
            Options = Read(Name, options),
            ?assertEqual(Direction, maps:get(orientation, Options)),
            ?assertEqual(Direction =:= horizontal, maps:get(homogeneous, Options))
        end, [wb_controls, wb_workspace])
    end,
    ?assertEqual(<<"Parallel wallet tab">>, Read(wb_item_title, label)),
    Before = Snapshot(),
    ok = gtkgs:config(W(wb_window), {allocated_height, 1102}),
    Resize(1040, vertical),
    ?assertNot(Read(wb_controls, show)),
    Resize(1360, horizontal),
    ?assert(Read(wb_controls, show)),
    ok = gtkgs:config(W(wb_window), {allocated_height, 768}),
    Resize(1366, horizontal),
    ?assertNot(Read(wb_controls, show)),
    ok = gtkgs:config(W(wb_window), {allocated_height, 1102}),
    Resize(1330, horizontal),
    Resize(0, horizontal),
    ?assertEqual(Before, Snapshot()),
    press(Pid, W, wb_log),
    wait(fun() -> Read(wb_viewer, show) andalso maps:get(job, sys:get_state(Pid)) =:= idle end),
    Open = Snapshot(),
    Resize(1300, vertical),
    Resize(1330, vertical),
    Resize(2048, horizontal),
    Resize(760, vertical),
    ?assertEqual(Open, Snapshot()),
    ?assert(Read(wb_viewer, show)),
    ?assertNot(Read(wb_attention, show)),
    ?assertNot(Read(wb_controls, show)),
    press(Pid, W, wb_toggle_setup),
    wait(fun() -> Read(wb_controls, show) end),
    Resize(1040, vertical),
    ?assert(Read(wb_controls, show)),
    ?assertEqual(Open, Snapshot()),
    Appearance = erm_theme:settings(),
    try
        ok = erm_theme:save(Appearance#{scale := 120}),
        ok = erm_workbench:show(),
        Resize(1366, vertical),
        Resize(1632, horizontal),
        ?assertEqual(Open, Snapshot())
    after
        ok = erm_theme:save(Appearance),
        ok = erm_workbench:show()
    end,
    Resize(1040, vertical),
    press(Pid, W, wb_close_view),
    wait(fun() -> Read(wb_attention, show) end).

inspect(Pid, Widgets, Button, Expected) ->
    W = widget_lookup(Pid, Widgets),
    ?assertEqual(true, gtkgs:read(W(Button), show)),
    press(Pid, W, Button),
    wait(fun() -> gtkgs:read(W(wb_viewer), show) andalso maps:get(job, sys:get_state(Pid)) =:= idle end),
    ?assertEqual(false, gtkgs:read(W(wb_diff), editable)),
    ?assertNotEqual(nomatch, binary:match(gtkgs:read(W(wb_diff), text), Expected)),
    ?assertEqual(Button =:= wb_log, gtkgs:read(W(wb_log_bar), show)),
    case Button of
        wb_log ->
            Log = gtkgs:read(W(wb_diff), text),
            Click = fun(Name) -> press(Pid,W,Name) end,
            Result = fun(Label) ->
                wait(fun() -> gtkgs:read(W(wb_log_result), label) =:= Label end)
            end,
            ok = gtkgs:config(W(wb_log_query), {text, <<"missing-erm-log-fixture">>}),
            Click(wb_log_find),
            Result(<<"No match">>),
            ok = gtkgs:config(W(wb_log_query), {text, Expected}),
            Click(wb_log_find),
            Result(<<"Found">>),
            ?assertEqual(Expected, gtkgs:read(W(wb_diff), selected_text)),
            [Click(wb_log_find) || _ <- binary:matches(Log, Expected)],
            Result(<<"Wrapped">>),
            Click(wb_log_bottom),
            Result(<<>>),
            wait(fun() -> gtkgs:read(W(wb_viewer), scroll_y) ==
                          gtkgs:read(W(wb_viewer), scroll_max) end),
            Click(wb_log_top),
            wait(fun() -> gtkgs:read(W(wb_viewer), scroll_y) == 0 end),
            ?assertEqual(Log, gtkgs:read(W(wb_diff), text));
        _ -> ok
    end,
    case Button of
        B when B =:= wb_review; B =:= wb_preview ->
            ?assert(gtkgs:read(W(wb_patch_color),show)),
            ?assertEqual(gtkgs:read(W(wb_diff),text),gtkgs:read(W(wb_patch_color),text));
        _ -> ?assertNot(gtkgs:read(W(wb_patch_color),show))
    end,
    press(Pid, W, wb_close_view),
    wait(fun() -> not gtkgs:read(W(wb_viewer), show) end).

%% The isolated test VM has no offline dependency cache. Double only the
%% sandbox build and record the exact Git object each EUnit run received.
with_verifier(Fun) ->
    {erm_work_verify, Original, Path} = code:get_object_code(erm_work_verify),
    File = filename:join(os:getenv("HOME"), "erm_work_verify.erl"),
    ok = file:write_file(File, <<
        "-module(erm_work_verify).\n-export([run/4,run_candidate/5,run_candidate_result/5,run_clean/4,release_wall_ms/0]).\n"
        "release_wall_ms() -> 1800000.\n"
        "run_candidate_result(R,C,P,L,S) -> run_candidate(R,C,P,L,S).\n"
        "run_clean(Repo,Commit,Profile,Log) -> verify(Repo,Commit,Profile,Log,clean).\n"
        "run(Repo,Commit,Profile,Log) -> verify(Repo,Commit,Profile,Log,reuse).\n"
        "run_candidate(Repo,Commit,Profile,Log,<<\"apps/erm\">>) -> run(Repo,Commit,Profile,Log).\n"
        "verify(Repo, Commit, <<\"eunit\">>, Log, Policy) ->\n"
        "    Repo = unicode:characters_to_binary(os:getenv(\"WB_TEST_DIR\")),\n"
        "    Commit = erm_work_git:oid(Repo, Commit),\n"
        "    ok = file:write_file(Log, Commit, [exclusive]),\n"
        "    case whereis(wb_slow_verifier) of\n"
        "        undefined -> true;\n"
        "        Pid -> Pid ! {verifying, Commit, Policy}, pause(500)\n"
        "    end.\n"
        "pause(0) -> error(abort_timeout);\n"
        "pause(N) -> erm_work_os:checkpoint(), receive wb_verifier_continue -> true;\n"
        "    wb_verifier_fail -> false after 20 -> pause(N - 1) end.\n">>, [exclusive]),
    {ok, erm_work_verify, Beam} = compile:noenv_file(File, [binary, warnings_as_errors]),
    {module, erm_work_verify} = code:load_binary(erm_work_verify, File, Beam),
    %% This is the single test in a disposable escript VM. If the test
    %% body fails, leave the double loaded until that VM exits rather than
    %% masking its assertion with a cleanup failure while a job is active.
    try Fun() of
        Result ->
            %% A completed UI operation does not guarantee that its
            %% monitored worker has already left the old BEAM code.
            wait(fun() -> code:soft_purge(erm_work_verify) end),
            {module, erm_work_verify} = code:load_binary(erm_work_verify, Path, Original),
            wait(fun() -> code:soft_purge(erm_work_verify) end),
            Result
    after
        _ = file:delete(File)
    end.

merge(Pid, Repo, Id, Base, Widgets) ->
    W = widget_lookup(Pid, Widgets),
    Read = reader(W),
    Click = fun(K) ->
        %% Include the widget name in failures and require a genuine
        %% available control, not just an injected click on a hidden one.
        ?assertEqual({K, true}, {K, Read(K, show)}),
        ?assertEqual({K, true}, {K, Read(K, enable)}),
        press(Pid, W, K)
    end,
    State = fun() -> sys:get_state(Pid) end,
    Head = fun() -> erm_work_git:oid(Repo, <<"refs/heads/main">>) end,
    Await = fun(Status) ->
        wait(fun() ->
            case State() of
                #{job := idle, selected := Id, rows := [#{<<"id">> := Id, <<"state">> := Status}]} -> true;
                _ -> false
            end
        end)
    end,
    [#{<<"candidate">> := Candidate, <<"path">> := Path}] = maps:get(rows, State()),
    %% The persistent worker is down. This abort targets its queued job
    %% even with automatic display updates paused.
    Click(wb_retry),
    Await(<<"verification_queued">>),
    Click(wb_abort_checks),
    Await(<<"review">>),
    ?assertMatch([#{<<"candidate">> := Candidate, <<"status_label">> := <<"Verification aborted">>}],
                 maps:get(rows, State())),
    ?assertNot(Read(wb_abort_checks, show)),
    ?assertNot(Read(wb_report, show)),
    Abort = fun(Button, Expected) ->
        %% Wait for the verifier itself to enter the cancellable phase.
        true = register(wb_slow_verifier, self()),
        try
            Click(Button),
            Policy = reuse,
            Commit = receive {verifying, Sha, Policy} -> Sha after 5000 -> error(verifier_not_started) end,
            ?assertEqual(true, Read(wb_abort, enable)),
            case Button of
                wb_confirm ->
                    wait(fun() -> maps:get(phase, maps:get(merge_progress, State())) =:= testing end),
                    ?assert(Read(wb_merge_progress, show)),
                    ?assertNotEqual(nomatch, binary:match(Read(title, label), <<"Merge in progress">>)),
                    ?assertNotEqual(nomatch, binary:match(Read(wb_merge_progress, label), <<"Running EUnit">>)),
                    ?assertNotEqual(nomatch, binary:match(Read(wb_merge_progress, label), binary:part(Commit, 0, 12))),
                    %% The real ledger lock is held by this slow integration.
                    %% GTK selection, copying and drafting still respond.
                    [ ?assert(Read(N, enable)) || N <- [wb_rows, wb_query, wb_refresh, wb_find] ],
                    [ ?assertNot(Read(N, enable)) || N <- [wb_merge, wb_confirm, wb_new, wb_pool_apply, wb_retry_eligible, wb_release] ],
                    ?assertEqual(ok, gen_server:call(Pid, show, 1000)),
                    ?assertEqual(erm_work_git:oid(Repo, <<Commit/binary, "^1">>), Head()),
                    Job = maps:get(job, State()),
                    Click(wb_select),
                    Click(wb_copy),
                    wait(fun() -> Read(wb_window, clipboard_text) =:= Path end),
                    ok = gtkgs:config(W(wb_query), {text, <<"My next feature">>}),
                    Click(wb_refresh),
                    wait(fun() -> maps:get(deferred_view, State()) =:= {Repo, status} end),
                    ?assertEqual(Job, maps:get(job, State())),
                    ?assertMatch([_], Read(wb_rows, children)),
                    %% An injected stale confirmation must not start a second job.
                    ok = gtkgs:inject(W(wb_confirm), clicked, #{}),
                    ?assertEqual(Job, maps:get(job, State()));
                _ -> ok
            end,
            Click(wb_abort),
            case Button of
                wb_confirm ->
                    %% The explicitly deferred Refresh is a full status
                    %% request, not the previously filtered Parallel view.
                    %% It must retain the selected item and show the other
                    %% (dirty) worktree as well, without changing the draft.
                    wait(fun() ->
                        case State() of
                            #{job := idle, deferred_view := none,
                              view := {_, status}, selected := Id} -> true;
                            _ -> false
                        end
                    end),
                    AllRows = maps:get(rows, State()),
                    ?assertEqual(2, length(AllRows)),
                    ?assertMatch([#{<<"state">> := Expected,
                                    <<"status_label">> := <<"Verification aborted">>,
                                    <<"profile">> := null}],
                        [Row || Row <- AllRows, maps:get(<<"id">>, Row) =:= Id]),
                    ?assertMatch([#{<<"intent">> := <<"Repair wallet $(touch injected)">>,
                                    <<"state">> := <<"active">>}],
                        [Row || Row <- AllRows, maps:get(<<"id">>, Row) =/= Id]),
                    ?assertEqual(2, length(Read(wb_rows, children))),
                    ?assertEqual(<<"My next feature">>, Read(wb_query, text)),
                    %% Return to the filtered view for the remaining single-
                    %% item assertions, then restore the unsent draft.
                    ok = gtkgs:config(W(wb_query), {text, <<"Parallel">>}),
                    Click(wb_find),
                    Await(Expected),
                    ?assertMatch({_, {find, <<"Parallel">>}}, maps:get(view, State())),
                    ok = gtkgs:config(W(wb_query), {text, <<"My next feature">>});
                _ -> ok
            end,
            Await(Expected),
            ?assertMatch([#{<<"status_label">> := <<"Verification aborted">>, <<"profile">> := null}],
                         maps:get(rows, State())),
            ?assertNotEqual(nomatch, binary:match(Read(wb_status, label), <<"Verification aborted">>)),
            ?assertEqual(false, Read(wb_abort, show)),
            Commit
        after unregister(wb_slow_verifier) end
    end,
    Candidate = Abort(wb_verify, <<"review">>),
    ?assertEqual(Base, Head()),
    ?assertEqual(Base, erm_work_git:oid(Path, <<"HEAD">>)),
    ?assertEqual(false, Read(wb_accept, show)),
    Click(wb_verify),
    Await(<<"verified">>),
    ?assertEqual(false, Read(wb_accept, show)),
    ok = gtkgs:inject(W(wb_accept), clicked, #{}),
    wait(fun() -> maps:get(job, State()) =:= idle end),
    ?assertEqual(Base, erm_work_git:oid(Path, <<"HEAD">>)),
    inspect(Pid, Widgets, wb_review, <<"+example">>),
    Click(wb_accept),
    Await(<<"accepted">>),
    ?assertEqual(Candidate, erm_work_git:oid(Path, <<"HEAD">>)),
    ?assertEqual(false, Read(wb_merge, show)),
    Click(wb_queue),
    Await(<<"queued">>),
    Confirm = fun() ->
        Click(wb_merge),
        wait(fun() -> Read(wb_confirm, show) end)
    end,
    Confirm(),
    OldConfirmation = Read(wb_confirm, data),
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm, show) end),
    ?assertEqual(Base, Head()),
    Confirm(),
    ?assertNotEqual(OldConfirmation, Read(wb_confirm, data)),
    Pid ! {gtkgs, wb_confirm, click, OldConfirmation, []},
    ?assertMatch(#{job := idle, confirm := {<<"merge">>, _}}, State()),
    %% An external change between the two clicks must invalidate approval.
    ok = file:write_file(filename:join(Repo, <<"unrelated">>), <<"preserved\n">>),
    erm_work_git:git(Repo, ["add", "unrelated"]),
    erm_work_git:git(Repo, ["commit", "-qm", "advance main"]),
    NewMain = Head(),
    Click(wb_confirm),
    wait(fun() -> not Read(wb_confirm, show) andalso maps:get(job, State()) =:= idle end),
    Await(<<"queued">>),
    ?assertEqual(NewMain, Head()),
    Confirm(),
    AbortedMerge = Abort(wb_confirm, <<"queued">>),
    OldAbort = Read(wb_abort, data),
    ?assertEqual(NewMain, Head()),
    ?assertEqual(Candidate, erm_work_git:oid(Path, <<"HEAD">>)),
    ?assertEqual(false, Read(wb_confirm, show)),
    Click(wb_refresh),
    wait(fun() ->
        #{job := J, selected := Selected, cards := Loaded} = State(),
        J =:= idle andalso Selected =:= Id andalso map_size(Loaded) =:= 2
    end),
    Cards = maps:get(cards, State()),
    [Other] = maps:keys(Cards) -- [Id],
    Confirm(),
    OldMerge = W(wb_merge),
    true = register(wb_slow_verifier, self()),
    try
        Click(wb_confirm),
        Checked = receive {verifying, Sha, reuse} -> Sha after 5000 -> error(verifier_not_started) end,
        wait(fun() -> maps:get(phase, maps:get(merge_progress, State())) =:= testing end),
        ?assertEqual(NewMain, Head()),
        %% The UI remains responsive even when display updates are paused.
        ?assertEqual(ok, gen_server:call(Pid, show, 1000)),
        {MergePid, MergeRef, _} = maps:get(job, State()),
        ?assertEqual(MergeRef, Read(wb_abort, data)),
        ?assertNotEqual(OldAbort, MergeRef),
        Pid ! {gtkgs, wb_abort, click, OldAbort, []},
        Pid ! {work_progress, self(), {merge, applying, Checked}},
        Pid ! {work_done, self(), stale},
        Pid ! {'DOWN', MergeRef, process, self(), stale},
        Pid ! {gtkgs, wb_refresh, click, {work_item, Id, wb_merge}, []},
        ?assertMatch(#{job := {MergePid, MergeRef, _}, deferred_view := none,
                       merge_progress := #{phase := testing}}, State()),
        ?assertMatch(#{merge_progress := #{id := Id, stopping := false}}, State()),
        %% Browse a second card while the verifier holds the ledger. A
        %% delayed merge click cannot retarget either selection or worker.
        ok = gtkgs:inject(maps:get(wb_select, maps:get(Other, Cards)), clicked, #{}),
        wait(fun() -> maps:get(selected, State()) =:= Other end),
        Pid ! {gtkgs, OldMerge, click, {work_item, Id, wb_merge}, []},
        ?assertMatch(#{selected := Other, confirm := none, job := {MergePid, MergeRef, _},
                       merge_progress := #{id := Id, phase := testing}}, State()),
        ok = gtkgs:config(W(wb_query), {text, <<"Parallel">>}),
        Click(wb_find),
        wait(fun() -> maps:get(deferred_view, State()) =:= {Repo, {find, <<"Parallel">>}} end),
        ok = gtkgs:config(W(wb_query), {text, <<"My next feature">>}),
        MergePid ! wb_verifier_continue,
        Await(<<"pending_learning">>),
        ?assertEqual(Checked, Head())
    after unregister(wb_slow_verifier) end,
    ?assertNot(Read(wb_merge_progress, show)),
    ?assert(Read(wb_rows, enable)),
    Landed = Head(),
    ?assertEqual(<<NewMain/binary, " ", Candidate/binary>>,
                 erm_work_git:git(Repo, ["show", "-s", "--format=%P", Landed])),
    ?assertEqual({ok, <<"preserved\n">>}, file:read_file(filename:join(Repo, <<"unrelated">>))),
    ?assertEqual({ok, <<"example\n">>}, file:read_file(filename:join(Repo, <<"apps/erm/example.erl">>))),
    Label = Read(title, label),
    ?assertNotEqual(nomatch, binary:match(Label, <<"Merged">>)),
    ?assertEqual(false, Read(wb_merge, show)),
    ?assertEqual(false, Read(wb_confirm, show)),
    ?assertNotEqual(nomatch, binary:match(Read(wb_hint, label), binary:part(Landed, 0, 12))),
    Pid ! {gtkgs, OldMerge, click, {work_item, Id, wb_merge}, []},
    ok = gtkgs:inject(W(wb_confirm), clicked, #{}),
    Await(<<"pending_learning">>),
    ?assertEqual(Landed, Head()),
    ?assertEqual(false, Read(wb_confirm, show)),
    ?assertEqual(<<"My next feature">>, Read(wb_query, text)),
    release_checks(Pid, Repo, Read, Click, State, Head, Landed),
    {ok, #{<<"events">> := Events}} = erm_work:request(["--repo", Repo, "history", Id]),
    Logs = [maps:get(<<"log">>, json:decode(D)) ||
            #{<<"action">> := <<"verification">>, <<"detail">> := D} <- Events],
    ?assertEqual([{ok, Candidate}, {ok, Candidate}, {ok, AbortedMerge}, {ok, Landed}],
                 [file:read_file(L) || L <- Logs]).

release_checks(Pid, Repo, Read, Click, State, Head, Landed) ->
    %% Merge never creates a release tag. Only an explicitly confirmed
    %% repository-level release executes the clean umbrella verifier.
    ReleaseRef = <<"refs/tags/erm-verified-",Landed/binary>>,
    ?assertEqual(<<>>, erm_work_git:oid(Repo,ReleaseRef)),
    ?assert(Read(wb_release, enable)),
    Click(wb_release),
    wait(fun() -> Read(wb_confirm, show) end),
    ?assertEqual(<<"Confirm release">>, Read(wb_confirm,label)),
    ?assertNotEqual(nomatch,binary:match(Read(wb_question,label),<<"30 min build limit">>)),
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm, show) end),
    ?assertEqual(<<>>, erm_work_git:oid(Repo,ReleaseRef)),
    Click(wb_release),
    wait(fun() -> Read(wb_confirm, show) end),
    true = register(wb_slow_verifier,self()),
    try
        Click(wb_confirm),
        receive {verifying,Landed,clean} -> ok after 5000 -> error(release_not_started) end,
        ?assertEqual(<<>>,erm_work_git:oid(Repo,ReleaseRef)),
        ?assertNot(Read(wb_release,enable)),
        ?assertEqual(ok,gen_server:call(Pid,show,1000)),
        {ReleasePid,_,_} = maps:get(job,State()),
        ReleasePid ! wb_verifier_continue,
        wait(fun() -> maps:get(job,State()) =:= idle andalso
            binary:match(Read(wb_release_status,label),<<"verified release">>) =/= nomatch end)
    after unregister(wb_slow_verifier) end,
    ?assertEqual(Landed,erm_work_git:oid(Repo,ReleaseRef)),
    ?assertEqual(Landed,Head()),
    {ok, #{<<"result">>:=<<"released">>,<<"main">>:=Landed,<<"eunit_scope">>:=<<"umbrella">>,
           <<"wall_ms">>:=1800000,<<"verifier_wall_ms">>:=1800000}} =
        erm_work:request(["--repo",Repo,"release-status"]).

%% The GTKGS controller drives the real session, staging and verification
%% modules. The only Codex binary in this fixture is a local protocol double.
codex(WB, Repo, Widgets) ->
    W = widget_lookup(WB, Widgets),
    Click = fun(N) -> press(WB, W, N) end,
    State = fun() -> sys:get_state(WB) end,
    ?assertEqual(undefined, W(wb_codex)),
    ?assertNot(maps:get(watching, State())),
    Session = fun(Text) ->
        ok = gtkgs:config(W(wb_query), {text, Text}),
        Click(wb_session),
        wait(fun() ->
            case maps:get(rows,State()) of
                [#{<<"intent">> := Text, <<"state">> := <<"exported">>}] -> true;
                _ -> false
            end
        end),
        [#{<<"token">> := T, <<"id">> := I}] = maps:get(rows,State()),
        ?assertEqual(true, gtkgs:read(W(wb_codex), show)),
        {Repo,I,T}
    end,
    Open = fun(K) ->
        Click(wb_codex),
        wait(fun() ->
            P = maps:get(K,maps:get(chats,State()),undefined),
            is_pid(P) andalso is_process_alive(P) andalso maps:get(job,State()) =:= idle
        end),
        P = maps:get(K,maps:get(chats,State())),
        wait(fun() -> maps:get(state,erm_chat:status(P)) =:= <<"exported">> end),
        {P,collect(maps:get(window,sys:get_state(P)),#{})}
    end,
    Click(wb_provider),
    wait(fun() -> maps:get(selection,State()) =:= {<<"fixture">>,<<"one">>} end),
    Click(wb_model),
    wait(fun() -> maps:get(selection,State()) =:= {<<"fixture">>,<<"two">>} end),
    K1 = Session(<<"fixture-nochange">>),
    {A,WA} = Open(K1),
    ?assertEqual(gtkgs:read(W(wb_model),label),gtkgs:read(maps:get(cd_model,WA),label)),
    Click(wb_provider),
    wait(fun() -> maps:get(selection,State()) =:= erm_codex_models:default() end),
    K2 = {Repo,Id,_} = Session(<<"fixture-wait">>),
    {B,WB2} = Open(K2),
    ?assertNotEqual(A,B),
    ok = gtkgs:inject(maps:get(cd_model,WA),clicked,#{}),
    wait(fun() -> maps:get(selection,sys:get_state(A)) =:= {<<"fixture">>,<<"one">>} end),
    ?assertEqual(erm_codex_models:default(),maps:get(selection,sys:get_state(B))),
    ?assertEqual(erm_codex_models:default(),maps:get(selection,State())),
    ?assertEqual(<<"fixture-nochange">>,gtkgs:read(maps:get(cd_composer,WA),text)),
    ?assertEqual(<<"fixture-wait">>,gtkgs:read(maps:get(cd_composer,WB2),text)),
    ?assertEqual([], filelib:wildcard(filename:join(os:getenv("CODEX_HOME"),"requests-*.jsonl"))),
    %% Rejection before a turn ID must leave the edited draft available.
    ComposerA = maps:get(cd_composer,WA),
    ok = gtkgs:config(ComposerA,{text,<<"fixture-expired">>}),
    ok = gtkgs:inject(maps:get(cd_send,WA), clicked, #{}),
    wait(fun() ->
        binary:match(gtkgs:read(maps:get(cd_status,WA),label),<<"codex login status">>) =/= nomatch
            andalso gtkgs:read(maps:get(cd_send,WA),show)
    end),
    ?assertEqual(<<"fixture-expired">>,gtkgs:read(ComposerA,text)),
    ok = gtkgs:config(ComposerA,{text,<<"fixture-nochange">>}),
    ok = gtkgs:inject(maps:get(cd_send,WA), clicked, #{}),
    ok = gtkgs:inject(maps:get(cd_send,WB2), clicked, #{}),
    wait(fun() -> lists:member(<<"Fixture wait">>,labels(B)) end),
    wait(fun() -> lists:member(<<"Fixture nochange">>,labels(A)) andalso
                  not maps:get(busy,erm_chat:status(A)) end),
    ?assertNot(lists:member(<<"Fixture wait">>,labels(A))),
    ?assertNot(lists:member(<<"Fixture nochange">>,labels(B))),
    ?assertNot(gtkgs:read(maps:get(cd_provider,WA),enable)),
    ?assertNot(gtkgs:read(maps:get(cd_model,WB2),enable)),
    ?assertEqual(true,gtkgs:read(maps:get(cd_stop,WB2),show)),
    ?assertEqual(true,gtkgs:read(maps:get(cd_steer,WB2),show)),
    ?assertEqual(false,gtkgs:read(maps:get(cd_steer,WA),show)),
    ok = gtkgs:config(maps:get(cd_composer,WB2),{text,<<"Use native GTKGS">>}),
    ok = gtkgs:inject(maps:get(cd_steer,WB2), clicked, #{}),
    wait(fun() -> lists:member(<<"Use native GTKGS">>,labels(B)) andalso
                  gtkgs:read(maps:get(cd_composer,WB2),text) =:= <<>> end),
    ?assertNot(lists:member(<<"Use native GTKGS">>,labels(A))),
    ?assertEqual(true,maps:get(busy,erm_chat:status(B))),
    ok = gtkgs:inject(maps:get(cd_stop,WB2), clicked, #{}),
    wait(fun() -> not maps:get(busy,erm_chat:status(B)) end),
    ?assertEqual(false,gtkgs:read(maps:get(cd_steer,WB2),show)),
    ?assertEqual(<<>>,gtkgs:read(maps:get(cd_composer,WB2),text)),
    ok = gtkgs:config(maps:get(cd_composer,WB2), {text,<<"fixture-alpha">>}),
    ok = gtkgs:inject(maps:get(cd_send,WB2), clicked, #{}),
    wait(fun() -> maps:get(state,erm_chat:status(B)) =:= <<"verification_queued">> end),
    ?assertEqual(false,gtkgs:read(maps:get(cd_send,WB2),show)),
    ?assertEqual(false,gtkgs:read(maps:get(cd_diff,WB2),editable)),
    ok = gtkgs:inject(maps:get(cd_changes,WB2), clicked, #{}),
    wait(fun() -> gtkgs:read(maps:get(cd_patch,WB2),show) end),
    ?assertMatch(<<"diff --git",_/binary>>,gtkgs:read(maps:get(cd_diff,WB2),text)),
    ?assertMatch({error,_},erm_chat:send(B,<<"do not replace">>)),
    %% Return now acts as Revise. The ordinary send API still cannot replace a candidate.
    erm_work_auto:once(Repo,<<"eunit">>),
    wait(fun() -> gtkgs:read(maps:get(cd_diagnostics,WB2),show) end),
    ?assertMatch({error,_},erm_chat:send(B,<<"do not replace">>)),
    ok = gtkgs:config(maps:get(cd_composer,WB2),{text,<<"fixture-beta">>}),
    ?assertEqual(true,gtkgs:read(maps:get(cd_composer,WB2),submit_on_enter)),
    ok = gtkgs:inject(maps:get(cd_composer,WB2), keypress, #{key=>return,text=><<"fixture-beta">>}),
    wait(fun() -> maps:get(state,erm_chat:status(B)) =:= <<"verification_queued">> end),
    {ok, #{<<"diff">>:=Diff}} = erm_work:request(["--repo",Repo,"review",Id]),
    ?assertNotEqual(nomatch,binary:match(Diff,<<"+beta">>)),
    ?assertEqual(nomatch,binary:match(Diff,<<"preview-only">>)),
    ok = erm_chat:stop(B),
    ok = erm_chat:stop(A),
    ?assert(is_process_alive(WB)),
    ?assertEqual(1,length(gtkgs:stylesheets())),
    %% Reopening a saved chat restores local history without another turn.
    Files = codex_requests(),
    {_,FirstId,_} = K1,
    #{dir:=CodexDir} = erm_work_codex:open(Repo,FirstId),
    Identity = filename:join(filename:dirname(CodexDir),<<"identity">>),
    ok = file:write_file(Identity,binary:copy(<<"0">>,64)),
    {ok, Reopened} = erm_chat:open_codex(Repo,FirstId),
    RecoveryWidgets = collect(maps:get(window,sys:get_state(Reopened)),#{}),
    Recover = maps:get(cd_recover,RecoveryWidgets),
    CancelRecovery = maps:get(cd_cancel_recovery,RecoveryWidgets),
    wait(fun() -> gtkgs:read(Recover,show) end),
    ?assertEqual(false,gtkgs:read(maps:get(cd_retry,RecoveryWidgets),show)),
    ok = gtkgs:inject(Recover,clicked,#{}),
    wait(fun() -> gtkgs:read(Recover,label) =:= <<"Confirm recovery">> end),
    ok = gtkgs:inject(CancelRecovery,clicked,#{}),
    wait(fun() -> gtkgs:read(Recover,label) =:= <<"Recover workspace">> end),
    ?assertEqual({ok,binary:copy(<<"0">>,64)},file:read_file(Identity)),
    ok = gtkgs:inject(Recover,clicked,#{}),
    wait(fun() -> gtkgs:read(Recover,label) =:= <<"Confirm recovery">> end),
    ok = gtkgs:inject(Recover,clicked,#{}),

    wait(fun() -> lists:member(<<"Fixture nochange">>,labels(Reopened)) andalso
                  not gtkgs:read(Recover,show) end),
    ?assertEqual(Files, codex_requests()),
    ?assertEqual({<<"fixture">>,<<"one">>},maps:get(selection,sys:get_state(Reopened))),
    ok = erm_chat:stop(Reopened),
    codex_report(WB, K2, Widgets),
    scope_ui(WB,Repo,FirstId,Widgets).

scope_ui(WB,Repo,Id,Widgets) ->
    State = fun() -> sys:get_state(WB) end,
    W = widget_lookup(WB, Widgets),
    Read = reader(W),
    Click = fun(N) -> press(WB, W, N) end,
    {ok,Before} = erm_work:request(["--repo",Repo,"codex",Id,"--history"]),
    Old = erm_codex_store:bind(Repo,Id),
    Requests = codex_requests(),
    ok = gtkgs:config(W(wb_query),{text,<<"fixture-nochange">>}),
    Click(wb_find),
    wait(fun() ->
        case State() of
            #{job:=idle,view:={_,{find,<<"fixture-nochange">>}},rows:=Rows} ->
                lists:any(fun(R)->maps:get(<<"id">>,R) =:= Id end,Rows);
            _ -> false
        end
    end),
    #{cards := #{Id := #{wb_select := Select}}} = State(),
    ready(WB, wb_select),
    ok = gtkgs:inject(Select, clicked, #{}),
    wait(fun()->maps:get(selected,State()) =:= Id andalso Read(wb_scope_expand,show) end),
    ok = gtkgs:config(W(wb_scope),{text,<<"apps/erm,apps/ecai">>}),
    Click(wb_scope_expand),
    wait(fun()-> Read(wb_confirm,show) andalso Read(wb_confirm,label) =:= <<"Confirm scope">> end),
    OldConfirmation = Read(wb_confirm, data),
    Click(wb_cancel),
    wait(fun()->not Read(wb_confirm,show) end),
    ?assertEqual(Old,erm_codex_store:bind(Repo,Id)),
    Click(wb_scope_expand),
    wait(fun()->Read(wb_confirm,show) end),
    ?assertNotEqual(OldConfirmation, Read(wb_confirm, data)),
    WB ! {gtkgs, wb_confirm, click, OldConfirmation, []},
    ?assertMatch(#{job := idle, confirm := {scope, #{<<"id">> := Id}, <<"apps/erm,apps/ecai">>}}, State()),
    ok = gtkgs:config(W(wb_scope),{text,<<"apps/erm">>}),
    Click(wb_confirm),
    wait(fun()->not Read(wb_confirm,show) end),
    ?assertEqual(Old,erm_codex_store:bind(Repo,Id)),
    ok = gtkgs:config(W(wb_scope),{text,<<"apps/erm,apps/ecai">>}),
    Click(wb_scope_expand),
    wait(fun()->Read(wb_confirm,show) end),
    Click(wb_confirm),
    wait(fun()->maps:get(job,State()) =:= idle andalso
        case maps:get(item,State()) of
            #{<<"id">>:=Id,<<"scope">>:=<<"apps/erm,apps/ecai">>} -> true;
            _ -> false
        end end),
    New = erm_codex_store:bind(Repo,Id),
    ?assertNotEqual(maps:get(token,Old),maps:get(token,New)),
    ?assertEqual({ok,Before},erm_work:request(["--repo",Repo,"codex",Id,"--history"])),
    {ok,Chat} = erm_chat:open_codex(Repo,Id),
    wait(fun()->lists:member(<<"Fixture nochange">>,labels(Chat)) end),
    ?assertEqual(Requests,codex_requests()),
    ok = erm_chat:stop(Chat).


codex_requests() ->
    filelib:wildcard(filename:join(os:getenv("CODEX_HOME"), "requests-*.jsonl")).

codex_report(WB, {Repo, Id, _} = Key, Widgets) ->
    State = fun() -> sys:get_state(WB) end,
    W = widget_lookup(WB, Widgets),
    Click = fun(Name) -> press(WB, W, Name) end,
    Chat = fun() -> maps:get(Key, maps:get(chats, State()), undefined) end,
    {ok, #{<<"thread_id">> := Thread}} = erm_work:request(["--repo", Repo, "codex", Id, "--history"]),
    ?assert(is_binary(Thread)),
    Files = codex_requests(),
    %% Fail beta after closing both windows. The paused list needs an explicit refresh.
    #{<<"results">> := [#{<<"id">> := Id, <<"state">> := <<"review">>, <<"candidate">> := Candidate}]} =
        erm_work_auto:once(Repo, <<"eunit">>),
    Click(wb_refresh),
    wait(fun() ->
        #{rows := Rows, job := Job} = State(),
        Job =:= idle andalso lists:any(fun(Row) ->
            maps:get(<<"id">>, Row) =:= Id andalso maps:get(<<"state">>, Row) =:= <<"review">>
        end, Rows)
    end),
    %% A queued click from a hidden group must not open a report for
    %% another worktree. Select the original item before acting on it.
    Cards = maps:get(cards, State()),
    [Other | _] = maps:keys(Cards) -- [Id],
    ready(WB, wb_select),
    ok = gtkgs:inject(maps:get(wb_select, maps:get(Other, Cards)), clicked, #{}),
    wait(fun() -> maps:get(selected, State()) =:= Other end),
    ReportButton = maps:get(wb_report, maps:get(Id, Cards)),
    ?assert(gtkgs:read(ReportButton, show)),
    ?assertEqual({work_item, Id, wb_report}, gtkgs:read(ReportButton, data)),
    Original = maps:get(actions, maps:get(Id, Cards)),
    Active = maps:get(actions, maps:get(Other, Cards)),
    ?assertNot(gtkgs:read(Original, show)),
    ?assert(gtkgs:read(Active, show)),
    WB ! {gtkgs, ReportButton, click, {work_item, Id, wb_report}, []},
    ?assertMatch(#{selected := Other, job := idle, confirm := none}, State()),
    ready(WB, wb_select),
    ok = gtkgs:inject(maps:get(wb_select, maps:get(Id, Cards)), clicked, #{}),
    wait(fun() -> maps:get(selected, State()) =:= Id end),
    ?assertNot(gtkgs:read(Active, show)),
    ?assert(gtkgs:read(Original, show)),
    ready(WB, wb_report),
    ok = gtkgs:inject(ReportButton, clicked, #{}),
    wait(fun() ->
        case State() of
            #{job := idle, selected := Id, chats := #{Key := P}} -> is_process_alive(P);
            _ -> false
        end
    end),
    Pid = Chat(),
    Controls = collect(maps:get(window, sys:get_state(Pid)), #{}),
    Read = fun(Name, Prop) -> gtkgs:read(maps:get(Name, Controls), Prop) end,
    Press = fun(Name) -> ok = gtkgs:inject(maps:get(Name, Controls), clicked, #{}) end,
    Composer = maps:get(cd_composer, Controls),
    wait(fun() -> Read(cd_send_report, show) andalso Read(cd_composer, editable) end),
    ?assert(lists:member(<<"Fixture beta">>, labels(Pid))),
    ?assertNot(lists:member(<<"Fixture nochange">>, labels(Pid))),
    Report = Read(cd_composer, text),
    ?assertNotEqual(nomatch, binary:match(Report, Candidate)),
    ?assertNotEqual(nomatch, binary:match(Report, <<"Verification unavailable">>)),
    ?assertNot(Read(cd_composer, submit_on_enter)),
    ?assertNot(Read(cd_revise, show)),
    ?assertNot(Read(cd_diagnostics, show)),
    ?assertMatch({error, _}, erm_chat:send(Pid, Report)),
    Reopen = fun() ->
        Click(wb_report),
        wait(fun() -> Read(cd_composer, text) =:= Report andalso Read(cd_send_report, show)
                      andalso maps:get(job, State()) =:= idle end),
        ?assertEqual(Pid, Chat())
    end,
    %% Hold the session so Stop wins deterministically before it handles the request.
    Session = maps:get(session, sys:get_state(Pid)),
    Stop = fun(Start) ->
        ok = sys:suspend(Session),
        try
            Start(),
            wait(fun() -> Read(cd_stop, show) end),
            Press(cd_stop),
            wait(fun() -> not Read(cd_stop, show) orelse not Read(cd_stop, enable) end)
        after
            ok = sys:resume(Session)
        end
    end,
    %% Returning to the live chat must preserve an unsent message on discard.
    Press(cd_discard_report),
    wait(fun() -> Read(cd_composer, text) =:= <<>> andalso Read(cd_revise, show) end),
    Draft = <<"An unrelated draft">>,
    ok = gtkgs:config(Composer, {text, Draft}),
    Reopen(),
    Press(cd_discard_report),
    wait(fun() -> Read(cd_composer, text) =:= Draft andalso Read(cd_revise, show) end),
    %% Cancelling report preparation must not overwrite the old message on a late reply.
    Stop(fun() -> Click(wb_report) end),
    wait(fun() -> maps:get(job, State()) =:= idle andalso not Read(cd_stop, show) end),
    ?assertNot(Read(cd_send_report, show)),
    ?assertEqual(Draft, Read(cd_composer, text)),
    Reopen(),
    ?assertEqual(Files, codex_requests()),
    Edited = <<"fixture-nochange\n", Report/binary>>,
    ok = gtkgs:config(Composer, {text, Edited}),
    %% A delayed send must not start a turn after Stop.
    Stop(fun() -> Press(cd_send_report) end),
    wait(fun() -> Read(cd_send_report, show) andalso not maps:get(busy, erm_chat:status(Pid)) end),
    ?assertEqual(Edited, Read(cd_composer, text)),
    ?assertEqual(Files, codex_requests()),
    %% Check the exact edited text and saved thread on the wire.
    Press(cd_send_report),
    wait(fun() -> lists:member(<<"Fixture nochange">>, labels(Pid)) andalso
                  not maps:get(busy, erm_chat:status(Pid)) end),
    Sent = codex_requests(),
    [File] = Sent -- Files,
    {ok, Bytes} = file:read_file(File),
    Calls = [json:decode(Line) || Line <- binary:split(Bytes, <<"\n">>, [global, trim_all])],
    ?assertMatch([{<<"thread/resume">>, #{<<"threadId">> := Thread}},
                  {<<"turn/start">>, #{<<"threadId">> := Thread, <<"input">> := [#{<<"text">> := Edited}]}}],
                 [{M, Params} || #{<<"method">> := M, <<"params">> := Params} <- Calls,
                     lists:member(M, [<<"thread/start">>, <<"thread/resume">>, <<"turn/start">>])]),
    %% The same candidate can fail again. A draft from the old attempt is now stale.
    ?assertNot(Read(cd_send_report, show)),
    ?assertEqual(Draft, Read(cd_composer, text)),
    Reopen(),
    {ok, _} = erm_work:request(["--repo", Repo, "retry", Id]),
    #{<<"results">> := [#{<<"id">> := Id, <<"state">> := <<"review">>, <<"candidate">> := Candidate}]} =
        erm_work_auto:once(Repo, <<"eunit">>),
    Press(cd_send_report),
    wait(fun() -> binary:match(Read(cd_status, label), <<"stale">>) =/= nomatch
                  andalso Read(cd_discard_report, show) end),
    ?assertEqual(Report, Read(cd_composer, text)),
    ?assertEqual(Sent, codex_requests()),
    ok = erm_chat:stop(Pid).

%% A declaration on main and a disjoint function edit used to stop at
%% attribute_context_changed. The queued worker must run without a UI click.
queued_preview(Repo) ->
    Git = fun(Args) -> erm_work_git:git(Repo, Args) end,
    Run = fun(Args) -> {ok, Result} = erm_work:request(["--repo", Repo | Args]), Result end,
    Path = <<"apps/erm/preview.erl">>,
    Source = <<"-module(preview).\n-define(VERSION, 1).\n-export([value/0]).\n\nvalue() -> old.\n">>,
    File = filename:join(Repo, Path),
    ok = file:write_file(File, Source),
    Git(["add", "--", Path]),
    Git(["commit", "-qm", "declaration fixture"]),
    #{<<"id">> := Id} = Run(["session", "clean worker preview", "--scope", "apps/erm"]),
    Context = #{dir := Workspace} = erm_work_codex:open(Repo, Id),
    Change = fun(B) -> binary:replace(B, <<"old">>, <<"new">>) end,
    ok = file:write_file(filename:join(Workspace, Path), Change(Source)),
    #{<<"status">> := <<"verification_queued">>} = erm_work_codex:submit(Context),
    Updated = binary:replace(Source, <<"VERSION, 1">>, <<"VERSION, 2">>),
    ok = file:write_file(File, Updated),
    Git(["commit", "-qam", "change declaration"]),
    Main = Git(["rev-parse", "HEAD"]),
    _ = erm_work_pool:configure(Repo, 1, 4, undefined, <<"merge_first">>),
    #{<<"results">> := [#{<<"id">> := Id, <<"state">> := <<"verified">>,
                           <<"preview">> := Preview, <<"preview_log">> := Log}]} =
        erm_work_auto:once(Repo, <<"eunit">>),
    ?assertEqual({ok, Preview}, file:read_file(Log)),
    ?assertEqual(Change(Updated), erm_work_git:raw(Repo, ["cat-file","blob",<<Preview/binary,":",Path/binary>>])),
    ?assertMatch(#{<<"resolution">> := #{<<"automatic">> := true, <<"verified">> := true,
                                      <<"commit">> := Preview}}, Run(["hint", Id])),
    ?assertEqual(Main, Git(["rev-parse", "HEAD"])),
    Id.

%% A single confirmation covers the ready queue, including approved items
%% outside the current search. A verified but unapproved item stays put.
merge_ready(WB, Repo, Widgets, Unapproved) ->
    Run = fun(Args) -> {ok, Result} = erm_work:request(["--repo", Repo | Args]), Result end,
    Head = fun() -> erm_work_git:oid(Repo, <<"refs/heads/main">>) end,
    Before = Head(),
    Make = fun(Name) ->
        Path = <<"apps/erm/",Name/binary,".txt">>,
        #{<<"id">> := Id, <<"base">> := Before} = Run(["session", Name, "--scope", "apps/erm"]),
        Patch = filename:join(os:getenv("HOME"), <<Name/binary,".patch">>),
        ok = file:write_file(Patch, ["diff --git a/",Path," b/",Path,
            "\nnew file mode 100644\n--- /dev/null\n+++ b/",Path,"\n@@ -0,0 +1 @@\n+",Name,"\n"]),
        Run(["import", Patch, "--to", Id]),
        #{<<"candidate">> := Candidate} = Run(["prepare", Id]),
        #{<<"state">> := <<"verified">>} = Run(["verify", Id, "--profile", "eunit"]),
        #{<<"state">> := <<"accepted">>} = Run(["accept", Id]),
        #{<<"state">> := <<"queued">>} = Run(["queue", Id]),
        {Id, Candidate, Path, Name}
    end,
    [{First,_,_,_},{Second,_,_,_}] = Items = [Make(<<"batchalpha">>), Make(<<"batchbeta">>)],
    {ok, #{<<"main">> := Before, <<"pin">> := Pin, <<"items">> := Ready}} = erm_work:batch_plan(Repo),
    ?assertEqual([First,Second], [Id || #{<<"id">> := Id} <- Ready]),
    W = widget_lookup(WB, Widgets),
    Read = reader(W),
    Click = fun(K) ->
        ?assertEqual({K,true,true}, {K,Read(K,show),Read(K,enable)}),
        press(WB, W, K)
    end,
    ok = gtkgs:config(W(wb_query), {text, <<"batchalpha">>}),
    Click(wb_find),
    wait(fun() -> case sys:get_state(WB) of
        #{job := idle, rows := [#{<<"id">> := First}]} -> true;
        _ -> false
    end end),
    Ask = fun() ->
        Click(wb_merge_ready),
        wait(fun() -> Read(wb_confirm,show) andalso maps:get(job,sys:get_state(WB)) =:= idle end),
        ?assertMatch(#{confirm := {merge_ready, Repo, Pin}}, sys:get_state(WB)),
        Read(wb_confirm,data)
    end,
    Old = Ask(),
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm,show) end),
    ?assertEqual(Before, Head()),
    ?assertNotEqual(Old, Ask()),
    WB ! {gtkgs, wb_confirm, click, Old, []},
    ?assertMatch(#{job := idle, confirm := {merge_ready, Repo, Pin}}, sys:get_state(WB)),
    Click(wb_confirm),
    wait(fun() -> case sys:get_state(WB) of
        #{job := idle, confirm := none} -> true;
        _ -> false
    end end, 1200),
    Last = lists:foldl(fun({Id, Candidate, Path, Name}, Parent) ->
        #{<<"state">> := <<"pending_learning">>, <<"integration">> := Landed} = Run(["hint", Id]),
        ?assertEqual(<<Parent/binary," ",Candidate/binary>>,
                     erm_work_git:git(Repo, ["show","-s","--format=%P",Landed])),
        ?assertEqual({ok, <<Name/binary,"\n">>}, file:read_file(filename:join(Repo,Path))),
        #{<<"events">> := Events} = Run(["history", Id]),
        ?assertEqual([{ok, Candidate}, {ok, Landed}],
            [file:read_file(maps:get(<<"log">>, json:decode(D))) ||
                #{<<"action">> := <<"verification">>, <<"detail">> := D} <- Events]),
        Landed
    end, Before, Items),
    ?assertEqual(Last, Head()),
    ?assertMatch(#{<<"state">> := <<"verified">>}, Run(["hint", Unapproved])),
    ?assertMatch({ok, #{<<"items">> := []}}, erm_work:batch_plan(Repo)).

%% Check both a disjoint change and a clean three-way text proposal.
%% One click must test the combined commit without changing either branch.
clean_previews(WB, Repo, Widgets) ->
    Git = fun(Args) -> erm_work_git:git(Repo, Args) end,
    Run = fun(Args) -> {ok, Result} = erm_work:request(["--repo", Repo | Args]), Result end,
    W = widget_lookup(WB, Widgets),
    Read = reader(W),
    Script = <<"apps/erm/clean.escript">>,
    Original = <<"% base\nmain(_) ->\n    old.\n">>,
    ok = file:write_file(filename:join(Repo, Script), Original),
    Git(["add", "--", Script]),
    Git(["commit", "-qm", "clean preview fixture"]),
    lists:foreach(fun({Query, Path, MainText, Prefix}) ->
        #{<<"id">> := Id, <<"base">> := Base, <<"path">> := Worktree} =
            Run(["session", Query, "--scope", "apps/erm"]),
        Patch = filename:join(os:getenv("HOME"), "preview.patch"),
        ok = file:write_file(Patch, ["diff --git a/", Script, " b/", Script,
            "\n--- a/", Script, "\n+++ b/", Script,
            "\n@@ -1,3 +1,3 @@\n % base\n main(_) ->\n-    old.\n+    ", Query, ".\n"]),
        Run(["import", Patch, "--to", Id]),
        #{<<"state">> := <<"review">>, <<"candidate">> := Candidate} = Run(["prepare", Id]),
        ok = file:write_file(filename:join(Repo, Path), MainText),
        Git(["add", "--", Path]),
        Git(["commit", "-qm", "advance main"]),
        Main = Git(["rev-parse", "HEAD"]),
        ok = gtkgs:config(W(wb_query), {text, Query}),
        press(WB, W, wb_find),
        wait(fun() -> case sys:get_state(WB) of
            #{job := idle, selected := Id, item := #{<<"main_head">> := Main}} -> true;
            _ -> false
        end end),
        ?assertNot(Read(wb_conflicts, show)),
        ?assert(Read(wb_verify, show) andalso Read(wb_verify, enable)),
        %% A verifier failure on a clean plan has no human draft to discard.
        %% Rechecking the item must work without an automatic retry loop.
        case Path =:= Script of
            true -> ok;
            false ->
                true = register(wb_slow_verifier, self()),
                try
                    press(WB, W, wb_verify),
                    receive {verifying, _, reuse} -> ok after 5000 -> error(clean_verifier_not_started) end,
                    {Verifier, _, _} = maps:get(job, sys:get_state(WB)),
                    Verifier ! wb_verifier_fail,
                    wait(fun() -> case sys:get_state(WB) of
                        #{job := idle, conflict := none, item := #{<<"state">> := <<"review">>,
                          <<"resolution">> := null}} -> true;
                        _ -> false
                    end end)
                after unregister(wb_slow_verifier) end
        end,
        press(WB, W, wb_verify),
        wait(fun() -> case sys:get_state(WB) of
            #{job := idle, selected := Id, item := #{<<"state">> := <<"verified">>}} -> true;
            _ -> false
        end end),
        ?assertNot(Read(wb_conflict_panel, show)),
        ?assertNot(Read(wb_confirm, show)),
        ?assertNot(Read(wb_conflicts, show)),
        ?assertEqual(Path =:= Script, Read(wb_accept, show)),
        ?assertEqual(case Path =:= Script of true -> 1; false -> 2 end,
                     length([ok || #{<<"action">> := <<"verification">>} <-
                                       maps:get(<<"events">>, Run(["history", Id]))])),
        #{<<"profile">> := <<"eunit">>, <<"eunit_scope">> := <<"apps/erm">>,
          <<"preview">> := Preview, <<"preview_log">> := Log} = Run(["hint", Id]),
        ?assertEqual({ok, Preview}, file:read_file(Log)),
        ?assertEqual(<<Main/binary," ",Candidate/binary>>, Git(["show","-s","--format=%P",Preview])),
        ?assertEqual(<<Prefix/binary,"\nmain(_) ->\n    ",Query/binary,".">>,
                     Git(["show", <<Preview/binary,":",Script/binary>>])),
        ?assertEqual(Main, Git(["rev-parse", "HEAD"])),
        ?assertEqual(Base, erm_work_git:oid(Worktree, <<"HEAD">>)),
        case Path =:= Script of
            false -> ok;
            true ->
                %% Automatic receipts skip only the two view clicks. Approval,
                %% queueing and confirmation remain separate user actions.
                Advance = fun(Button, State) ->
                    ?assert(Read(Button, show) andalso Read(Button, enable)),
                    press(WB, W, Button),
                    wait(fun() -> case sys:get_state(WB) of
                        #{job := idle, selected := Id, item := #{<<"state">> := State}} -> true;
                        _ -> false
                    end end)
                end,
                Advance(wb_accept, <<"accepted">>),
                Advance(wb_queue, <<"queued">>),
                ?assert(Read(wb_merge, show) andalso Read(wb_merge, enable)),
                press(WB, W, wb_merge),
                wait(fun() -> Read(wb_confirm, show) end),
                ?assertEqual(Main, Git(["rev-parse", "HEAD"])),
                Advance(wb_confirm, <<"pending_learning">>),
                ?assertEqual(Preview, Git(["rev-parse", "HEAD"]))
        end
    end, [{<<"disjointcheck">>, <<"apps/erm/unrelated.md">>, <<"new\n">>, <<"% base">>},
          {<<"textcheck">>, Script, binary:replace(Original, <<"base">>, <<"main">>), <<"% main">>}]).

%% New blockers stay with the worker. Replaying an obsolete card click
%% must not open an editor, send a report or run a new verification.
blocked_card(WB, Read, Id) ->
    #{target := Repo, item := Item} = sys:get_state(WB),
    ?assert(erm_work_recheck:blocked(Item)),
    lists:foreach(fun(Name) ->
        ?assertNot(Read(Name, show)),
        WB ! {gtkgs, make_ref(), click, {work_item, Id, Name}, []},
        ?assertMatch(#{job := idle, confirm := none, conflict := none, item := Item},
                     sys:get_state(WB))
    end, [wb_conflicts, wb_report, wb_repair, wb_retry, wb_verify]),
    ?assertNot(Read(wb_conflict_panel, show)),
    %% An older client can retain actions even after its button has gone.
    Stale = Item#{<<"actions">> => [<<"conflicts">>, <<"report">>]},
    ?assertMatch({error, <<"Action blocked", _/binary>>}, erm_work:perform(Repo, <<"conflicts">>, Stale)),
    ?assertMatch({error, <<"Action blocked", _/binary>>}, erm_work:perform(Repo, <<"report">>, Stale)).

%% Simulate a saved manual plan with a missing input stamp. The editor must
%% show the original conflicts and require fresh decisions for every file.
legacy_manual(Repo, Id) ->
    erm_work_store:with(Repo, true, fun(S) ->
        Item = erm_work_store:resolve(S, Id),
        #{<<"pin">> := Pin, <<"automatic">> := Clean, <<"conflicts">> := Rows} =
            erm_work_resolution:plan(S, Item),
        Edits = lists:foldl(fun
            (#{<<"path">> := P, <<"kind">> := <<"modify_delete">>, <<"main">> := M}, E) -> E#{P => M};
            (#{<<"path">> := P, <<"candidate">> := C}, E) -> E#{P => C}
        end, Clean, Rows),
        erm_work_resolution:submit(S, Item, Pin, Edits, fun(_, Receipt) ->
            ?assertNot(maps:get(<<"automatic">>, Receipt, false)),
            erm_work_store:change(S, Item, <<"legacy_manual">>,
                #{<<"resolution">> => maps:remove(<<"input">>, Receipt),
                  <<"merge_check">> => null, <<"auto_error">> => null}),
            ok
        end)
    end).

%% Resolve real overlapping edits in a Codex work item. All conflicts must
%% be reviewed, including an executable which the semantic merger rejects.
resolve_conflicts(WB, Repo, Widgets) ->
    Git = fun(Args) -> erm_work_git:git(Repo, Args) end,
    Run = fun(Args) -> {ok, Result} = erm_work:request(["--repo", Repo | Args]), Result end,
    Doc = <<"apps/erm/doc/erm_codex.md">>,
    Script = <<"apps/erm/test/codex_isolated/fake-codex.escript">>,
    More = <<"apps/erm/test/other.escript">>,
    Original = <<"main(_) ->\n    A = 1,\n    B = 2,\n    C = 3,\n    D = 4,\n    E = 5,\n    F = 6,\n    A+B+C+D+E+F.\n">>,
    OnMain = fun(B) -> binary:replace(binary:replace(B,<<"1,">>,<<"10,">>),<<"5,">>,<<"50,">>) end,
    Proposed = fun(B) -> binary:replace(binary:replace(B,<<"2,">>,<<"20,">>),<<"6,">>,<<"60,">>) end,
    Combined = Proposed(OnMain(Original)),
    Write = fun(Root, Name, Bytes) ->
        File = filename:join(Root, Name),
        ok = filelib:ensure_dir(File),
        ok = file:write_file(File, Bytes)
    end,
    Write(Repo, Doc, <<"original\n">>),
    Write(Repo, Script, <<"main(_) -> original.\n">>),
    Write(Repo, More, Original),
    Clean = <<"apps/erm/test/clean.escript">>,
    Write(Repo, Clean, <<"% base\nmain(_) ->\n    old.\n">>),
    ok = file:change_mode(filename:join(Repo, Script), 8#755),
    Git(["add", "--", Doc, Script, More, Clean]),
    Git(["commit", "-qm", "conflict fixture"]),
    Query = <<"overlaptest">>,
    #{<<"id">> := Id, <<"token">> := Token, <<"base">> := Base, <<"path">> := Worktree} =
        Run(["session", Query, "--scope", "apps/erm"]),
    #{<<"status">> := <<"unchanged">>, <<"thread_id">> := Thread} =
        Run(["codex", Id, "--message", "fixture-nochange", "--json"]),
    ?assert(is_binary(Thread)),
    History = fun() -> Run(["codex", Id, "--history"]) end,
    Before = #{<<"thread_id">> := Thread, <<"history">> := [_ | _]} = History(),
    Requests = codex_requests(),
    Context = #{dir := Workspace} = erm_work_codex:open(Repo, Id),
    Write(Workspace, Doc, <<"proposed\n">>),
    Write(Workspace, Script, <<"main(_) -> proposed.\n">>),
    Write(Workspace, More, Proposed(Original)),
    Write(Workspace, Clean, <<"% base\nmain(_) ->\n    new.\n">>),
    #{<<"status">> := <<"verification_queued">>} = erm_work_codex:submit(Context),
    Write(Repo, Doc, <<"current\n">>),
    Write(Repo, Script, <<"main(_) -> current.\n">>),
    Write(Repo, More, OnMain(Original)),
    Write(Repo, Clean, <<"% main\nmain(_) ->\n    old.\n">>),
    Git(["commit", "-qam", "concurrent edits"]),
    Main = Git(["rev-parse", "HEAD"]),
    _ = erm_work_pool:configure(Repo, 1, 4, undefined, <<"merge_first">>),
    #{<<"results">> := [#{<<"id">> := Id, <<"state">> := <<"review">>,
                         <<"candidate">> := Candidate, <<"preview">> := null,
                         <<"auto_error">> := <<"Cannot merge ",_/binary>>}]} =
        erm_work_auto:once(Repo, <<"eunit">>),
    %% Exercise the blocked item before loading the older saved decision.
    Blocked = #{<<"actions">> := BlockedActions} = Run(["hint", Id]),
    ?assertNot(lists:member(<<"conflicts">>, BlockedActions)),
    ?assertNot(lists:member(<<"report">>, BlockedActions)),
    %% A current non-UI caller can obtain the pinned plan without opening
    %% the editor, starting another verification or changing the ledger.
    ?assertMatch({ok, #{<<"pin">> := _, <<"conflicts">> := [_ | _]}},
                 erm_work:perform(Repo, <<"conflicts">>, Blocked)),
    ?assertEqual(Blocked, Run(["hint", Id])),
    ok = legacy_manual(Repo, Id),
    W = widget_lookup(WB, Widgets),
    Read = reader(W),
    Click = fun(K) ->
        ?assertEqual({K,true,true}, {K,Read(K,show),Read(K,enable)}),
        press(WB, W, K)
    end,
    Await = fun(Status) -> wait(fun() ->
        case sys:get_state(WB) of
            #{job := idle, selected := Id, item := #{<<"id">> := Id, <<"state">> := Status,
              <<"candidate">> := Candidate, <<"token">> := Token}} -> true;
            _ -> false
        end
    end) end,
    ok = gtkgs:config(W(wb_query), {text, Query}),
    Click(wb_find),
    Await(<<"review">>),
    %% Closing a marker-free draft still needs consent if it was edited.
    %% GTK keeps the parent's sensitivity across hide/show, even when the
    %% individual buttons report enabled. Reopen in the same window.
    OpenEditor = fun() ->
        Click(wb_conflicts),
        wait(fun() -> Read(wb_conflict_panel, show) end),
        ?assert(Read(wb_conflict_panel, enable)),
        ?assert(Read(wb_conflict_discard, enable)),
        ?assertNot(Read(wb_conflict_verify, enable))
    end,
    BackAtItem = fun() ->
        wait(fun() -> Read(wb_browser, show) andalso not Read(wb_conflict_panel, show) end),
        Await(<<"review">>),
        ?assertMatch(#{conflict := none, confirm := none}, sys:get_state(WB))
    end,
    OpenEditor(),
    Click(wb_edit_resolution),
    wait(fun() -> Read(wb_resolution, editable) end),
    ok = gtkgs:config(W(wb_resolution), {text, <<"local draft\n">>}),
    Click(wb_edit_resolution),
    wait(fun() -> binary:match(Read(wb_chunk_info, label), <<"No unresolved chunks">>) =/= nomatch end),
    Click(wb_conflict_discard),
    wait(fun() -> Read(wb_confirm, show) end),
    ?assertNot(Read(wb_conflict_panel, enable)),
    Click(wb_confirm),
    BackAtItem(),
    OpenEditor(),
    Click(wb_conflict_discard),
    BackAtItem(),
    ?assertEqual(Before, History()),
    Click(wb_conflicts),
    wait(fun() -> Read(wb_conflict_panel, show) andalso Read(wb_summary_panel, show) end),
    ?assertNot(Read(wb_conflict_panes, show)),
    ?assertMatch(#{class := <<"wb_confirmation">>},Read(wb_confirmation,options)),
    ?assertMatch(#{class := <<"wb_group">>},Read(wb_summary_panel,options)),
    ?assertNot(Read(wb_diff_panel, show)),
    ?assertNot(Read(wb_auto_chunk, enable)),
    ?assertNot(Read(wb_auto_file, enable)),
    ?assertMatch(<<"No safe automatic edits",_/binary>>, Read(wb_chunk_choices,label)),
    ?assertNot(Read(wb_use_candidate, show)),
    OldDoc = Read(wb_resolution, text),
    ?assertEqual(<<"Review choices">>,Read(wb_approve_next,label)),
    ?assertMatch(<<"Main ",_/binary>>,Read(wb_brief_a,label)),
    Click(wb_approve_next),
    wait(fun() -> Read(wb_diff_panel, show) andalso Read(wb_use_candidate, show) end),
    ?assertMatch(<<"  Old   New   Change\n",_/binary>>, Read(wb_numbered_diff, text)),
    ?assertMatch(#{selectable := true, markup := <<"<span ",_/binary>>},Read(wb_numbered_diff, options)),
    ?assertNotEqual(nomatch,binary:match(Read(wb_numbered_diff,text),<<"    1       - current\n">>)),
    #{markup := Colored} = Read(wb_numbered_diff,options),
    ?assertNotEqual(nomatch,binary:match(Colored,<<"#ABF5CD">>)),
    ?assertNotEqual(nomatch,binary:match(Colored,<<"#FFC0BD">>)),
    Click(wb_diff_scope),
    wait(fun() -> not Read(wb_use_candidate,show) andalso
                  binary:match(Read(wb_numbered_diff,text),<<"<<<<<<< main">>) =/= nomatch end),
    Click(wb_diff_scope),
    wait(fun() -> Read(wb_use_candidate,show) end),
    Click(wb_use_candidate),
    wait(fun() -> Read(wb_resolution,text) =:= <<"proposed\n">> andalso Read(wb_undo,enable) end),
    ?assertNot(Read(wb_conflict_verify,enable)),
    Click(wb_undo),
    wait(fun() -> Read(wb_resolution,text) =:= OldDoc andalso not Read(wb_undo,enable) end),
    Click(wb_conflict_mark),
    wait(fun() -> binary:match(Read(wb_note, label), <<"Remove conflict markers">>) =/= nomatch end),
    ok = gtkgs:config(W(wb_review_note),{text,<<"Check documentation">>}),
    Click(wb_flag_review),
    wait(fun() -> Read(wb_unflag,show) end),
    Click(wb_edit_resolution),
    wait(fun() -> Read(wb_conflict_panes,show) andalso Read(wb_resolution, editable) end),
    ?assertNot(Read(wb_diff_panel, show)),
    ?assertNotEqual(nomatch, binary:match(Read(wb_conflict_path, label), Doc)),
    ?assertNot(Read(wb_conflict_source, editable)),
    ?assertEqual(<<"current\n">>, Read(wb_conflict_source, text)),
    Click(wb_conflict_base),
    wait(fun() -> Read(wb_conflict_source, text) =:= <<"original\n">> end),
    Click(wb_conflict_candidate),
    wait(fun() -> Read(wb_conflict_source, text) =:= <<"proposed\n">> end),
    ?assertNotEqual(nomatch, binary:match(Read(wb_resolution, text), <<"<<<<<<<">>)),
    Click(wb_conflict_find),
    wait(fun() -> Read(wb_note, label) =:= <<"First remaining marker on line 1.">> end),
    Click(wb_conflict_mark),
    wait(fun() -> binary:match(Read(wb_note, label), <<"Review flagged chunks">>) =/= nomatch end),
    ?assertNot(Read(wb_conflict_verify, enable)),
    DraftDoc = <<"  current + proposed\n">>,
    FinalDoc = <<"  current + proposed ",16#03BB/utf8,"\n">>,
    FinalScript = <<"main(_) -> {current, proposed}.\n">>,
    Mark = fun(Bytes) ->
        ok = gtkgs:config(W(wb_resolution), {text, Bytes}),
        Click(wb_conflict_mark),
        wait(fun() -> not Read(wb_resolution, editable) end)
    end,
    ok = gtkgs:config(W(wb_resolution), {text, DraftDoc}),
    Click(wb_conflict_mark),
    wait(fun() -> Read(wb_note_hold,show) end),
    ?assertNotEqual(nomatch,binary:match(Read(wb_held_note,label),<<"Check documentation">>)),
    ?assertEqual(<<"0 of 3 reviewed">>,Read(wb_conflict_progress,label)),
    Click(wb_ack_note),
    wait(fun() -> not Read(wb_note_hold,show) end),
    Click(wb_conflict_mark),
    wait(fun() -> Read(wb_conflict_progress,label) =:= <<"1 of 3 reviewed">> end),
    ?assertNot(Read(wb_conflict_verify, enable)),
    Click(wb_conflict_discard),
    wait(fun() -> Read(wb_confirm, show) andalso Read(wb_confirm, label) =:= <<"Close editor">> end),
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm, show) end),
    ?assertEqual(DraftDoc, Read(wb_resolution, text)),
    Click(wb_conflict_next),
    wait(fun() -> binary:match(Read(wb_conflict_path, label), Script) =/= nomatch end),
    ?assert(Read(wb_summary_panel,show)),
    Click(wb_edit_resolution),
    wait(fun() -> Read(wb_resolution,editable) end),
    Mark(FinalScript),
    Click(wb_conflict_next),
    wait(fun() -> binary:match(Read(wb_conflict_path, label), More) =/= nomatch end),
    ?assertMatch(<<"Chunk 1 of 2",_/binary>>,Read(wb_chunk_info,label)),
    Initial = Read(wb_resolution,text),
    ?assertMatch(<<"Main ",_/binary>>,Read(wb_brief_b,label)),
    LocalNote = <<"Keep both assignments <private> ",16#03BB/utf8>>,
    ok = gtkgs:config(W(wb_review_note),{text,LocalNote}),
    Click(wb_flag_review),
    wait(fun() -> Read(wb_unflag,show) end),
    ?assertMatch(<<"Flagged ",_/binary>>,Read(wb_review_result,label)),
    ?assertNot(Read(wb_auto_chunk,enable)),
    ?assert(Read(wb_auto_file,enable)),
    ?assertEqual(Initial,Read(wb_resolution,text)),
    Click(wb_jump_b),
    wait(fun() -> Read(wb_review_note,text) =:= <<>> andalso Read(wb_auto_chunk,enable) end),
    Click(wb_next_flag),
    wait(fun() -> Read(wb_review_note,text) =:= LocalNote end),
    Click(wb_conflict_previous),
    wait(fun() -> Read(wb_resolution,text) =:= FinalScript end),
    Click(wb_next_open),
    wait(fun() -> Read(wb_review_note,text) =:= LocalNote end),
    Click(wb_auto_file),
    wait(fun() -> not Read(wb_auto_file,enable) andalso Read(wb_undo,enable) end),
    ?assertMatch(<<"main(_) ->\n<<<<<<< main\n",_/binary>>,Read(wb_resolution,text)),
    ?assertMatch(<<"0 approved",_/binary>>,Read(wb_decisions,label)),
    Click(wb_undo),
    wait(fun() -> Read(wb_resolution,text) =:= Initial end),
    Click(wb_show_diff),
    wait(fun() -> Read(wb_suggestion,show) end),
    Click(wb_suggestion),
    wait(fun() -> not Read(wb_use_candidate,show) end),
    ?assertNotEqual(nomatch,binary:match(Read(wb_diff_title,label),<<"suggestion">>)),
    StaleApprove = Read(wb_approve_next,data),
    Click(wb_approve_next),
    wait(fun() -> binary:match(Read(wb_decisions,label),<<"1 approved">>) =/= nomatch end),
    Approved = Read(wb_resolution,text),
    ?assertNotEqual(Initial,Approved),
    WB ! {gtkgs,wb_approve_next,click,StaleApprove,[]},
    ?assertMatch(#{conflict := #{chunk := 1}},sys:get_state(WB)),
    ?assertEqual(Approved,Read(wb_resolution,text)),
    Click(wb_undo),
    wait(fun() -> Read(wb_review_note,text) =:= LocalNote andalso Read(wb_unflag,show) end),
    Click(wb_unflag),
    wait(fun() -> Read(wb_auto_chunk,enable) end),
    ?assertEqual(Before,History()),
    ?assertEqual(Requests,codex_requests()),
    Click(wb_show_diff),
    wait(fun() -> not Read(wb_diff_panel,show) end),
    Click(wb_show_diff),
    wait(fun() -> Read(wb_use_candidate,show) end),
    OldChoice = Read(wb_use_candidate,data),
    Click(wb_use_candidate),
    wait(fun() -> binary:match(Read(wb_chunk_info,label),<<"Chunk 1 of 1">>) =/= nomatch end),
    Partial = Read(wb_resolution,text),
    ?assertNotEqual(Initial, Partial),
    ?assertNotEqual(OldChoice, Read(wb_use_candidate,data)),
    WB ! {gtkgs,wb_use_candidate,click,OldChoice,[]},
    ?assertMatch(#{conflict := #{chunk := 1}}, sys:get_state(WB)),
    ?assertEqual(Partial, Read(wb_resolution,text)),
    Click(wb_undo),
    wait(fun() -> Read(wb_resolution,text) =:= Initial end),
    Click(wb_show_diff),
    wait(fun() -> not Read(wb_diff_panel,show) end),
    Click(wb_chunk_next),
    wait(fun() -> binary:match(Read(wb_chunk_info,label),<<"Chunk 2 of 2">>) =/= nomatch end),
    OldAuto = Read(wb_auto_chunk,data),
    Click(wb_auto_chunk),
    wait(fun() -> binary:match(Read(wb_chunk_info,label),<<"Chunk 1 of 1">>) =/= nomatch end),
    Single = Read(wb_resolution,text),
    WB ! {gtkgs,wb_auto_chunk,click,OldAuto,[]},
    ?assertMatch(#{conflict := #{chunk := 1}}, sys:get_state(WB)),
    ?assertEqual(Single, Read(wb_resolution,text)),
    ?assertMatch(<<"main(_) ->\n<<<<<<< main\n",_/binary>>,Single),
    ?assertNotEqual(nomatch,binary:match(Single,<<"E = 50,\n    F = 60,">>)),
    Click(wb_undo),
    wait(fun() -> Read(wb_resolution,text) =:= Initial andalso Read(wb_auto_file,enable) end),
    Click(wb_auto_file),
    wait(fun() -> Read(wb_resolution,text) =:= Combined andalso not Read(wb_chunk_nav,show) end),
    ?assertEqual(<<"Updates the main function.">>, Read(wb_change_summary,label)),
    ?assertNot(Read(wb_conflict_verify,enable)),
    Click(wb_show_diff),
    wait(fun() -> binary:match(Read(wb_numbered_diff,text),<<"    3       -     B = 2,">>) =/= nomatch end),
    ?assertNotEqual(nomatch,binary:match(Read(wb_numbered_diff,text),<<"          3 +     B = 20,">>)),
    Click(wb_show_diff),
    wait(fun() -> not Read(wb_diff_panel,show) end),
    Click(wb_conflict_mark),
    wait(fun() -> Read(wb_conflict_verify,enable) end),
    ?assertNot(Read(wb_undo,enable)),
    Click(wb_conflict_previous),
    wait(fun() -> Read(wb_resolution,text) =:= FinalScript end),
    Click(wb_conflict_previous),
    wait(fun() -> Read(wb_resolution, text) =:= DraftDoc end),
    Click(wb_conflict_verify),
    wait(fun() -> Read(wb_confirm, show) end),
    OldVerification = Read(wb_confirm, data),
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm, show) end),
    ?assertEqual(DraftDoc, Read(wb_resolution, text)),
    ?assertMatch(#{<<"state">> := <<"review">>, <<"preview">> := null}, Run(["hint", Id])),
    %% Fail the exact reviewed preview once. No new session or reconstruction
    %% of the previous edits should be needed to correct the draft.
    true = register(wb_slow_verifier, self()),
    Failed = try
        Click(wb_conflict_verify),
        wait(fun() -> Read(wb_confirm, show) end),
        ?assertNotEqual(OldVerification, Read(wb_confirm, data)),
        WB ! {gtkgs, wb_confirm, click, OldVerification, []},
        ?assertMatch(#{job := idle, confirm := resolution}, sys:get_state(WB)),
        Click(wb_confirm),
        Commit = receive {verifying, Sha, reuse} -> Sha after 5000 -> error(verifier_not_started) end,
        ?assertNotEqual(Candidate, Commit),
        ?assertEqual(ok, gen_server:call(WB, show, 1000)),
        {Verifier, _, _} = maps:get(job, sys:get_state(WB)),
        Verifier ! wb_verifier_fail,
        Await(<<"review">>),
        ?assertMatch(#{<<"preview">> := Commit, <<"profile">> := null,
                       <<"resolution">> := #{<<"verified">> := false}}, Run(["hint", Id])),
        Commit
    after unregister(wb_slow_verifier) end,
    ?assertEqual(Main, Git(["rev-parse", "HEAD"])),
    ?assertEqual(Base, erm_work_git:oid(Worktree, <<"HEAD">>)),
    ?assertEqual(Before, History()),
    ?assert(Read(wb_conflict_panel, show)),
    ?assert(Read(wb_conflict_panel, enable)),
    ?assertEqual(DraftDoc, Read(wb_resolution, text)),
    %% A failed mixed preview keeps its clean fourth file out of review.
    #{item := RetryItem} = sys:get_state(WB),
    {ok, #{<<"conflicts">> := RetryRows, <<"automatic">> := #{Clean := AutoText}}} =
        erm_work:perform(Repo, <<"conflicts">>, RetryItem),
    ?assertEqual(3, length(RetryRows)),
    ?assertEqual(<<"% main\nmain(_) ->\n    new.\n">>, AutoText),
    Click(wb_conflict_mark),
    wait(fun() -> not Read(wb_conflict_verify, enable) end),
    Click(wb_edit_resolution),
    wait(fun() -> Read(wb_resolution, editable) end),
    ?assertNot(Read(wb_conflict_verify, enable)),
    Mark(FinalDoc),
    Click(wb_conflict_verify),
    wait(fun() -> Read(wb_confirm, show) end),
    Click(wb_confirm),
    Await(<<"verified">>),
    ?assertNot(Read(wb_conflict_panel, show)),
    ?assertEqual(Main, Git(["rev-parse", "HEAD"])),
    ?assertEqual(Base, erm_work_git:oid(Worktree, <<"HEAD">>)),
    ?assertEqual(Before, History()),
    #{<<"preview">> := Preview, <<"preview_main">> := Main, <<"profile">> := <<"eunit">>,
      <<"eunit_scope">> := <<"apps/erm">>} = Run(["hint", Id]),
    ?assertNotEqual(Failed, Preview),
    inspect(WB, Widgets, wb_review, <<"+proposed">>),
    ?assertNot(Read(wb_accept, show)),
    inspect(WB, Widgets, wb_preview, <<"+  current + proposed">>),
    Click(wb_accept),
    Await(<<"accepted">>),
    ?assertEqual(Candidate, erm_work_git:oid(Worktree, <<"HEAD">>)),
    Click(wb_queue),
    Await(<<"queued">>),
    Click(wb_merge),
    wait(fun() -> Read(wb_confirm, show) end),
    Click(wb_confirm),
    Await(<<"pending_learning">>),
    ?assertNot(Read(wb_conflicts, show)),
    Merged = Git(["rev-parse", "HEAD"]),
    ?assertEqual(Preview, Merged),
    ?assertEqual(<<Main/binary," ",Candidate/binary>>, Git(["show","-s","--format=%P",Merged])),
    ?assertEqual({ok, FinalDoc}, file:read_file(filename:join(Repo, Doc))),
    ?assertEqual({ok, FinalScript}, file:read_file(filename:join(Repo, Script))),
    ?assertEqual({ok, Combined}, file:read_file(filename:join(Repo, More))),
    ?assertEqual({ok, AutoText}, file:read_file(filename:join(Repo, Clean))),
    ?assertMatch(<<"100755 blob ",_/binary>>, Git(["ls-tree","HEAD","--",Script])),
    #{<<"events">> := Events} = Run(["history", Id]),
    ?assertEqual([{ok, Failed}, {ok, Preview}, {ok, Merged}],
        [file:read_file(maps:get(<<"log">>, json:decode(D))) ||
            #{<<"action">> := <<"verification">>, <<"detail">> := D} <- Events]),
    %% The archived thread stays readable without launching a new turn.
    ?assertNot(Read(wb_codex, show)),
    inspect(WB, Widgets, wb_chat_history, <<"Fixture nochange">>),
    wait(fun() -> Read(wb_diff, text) =:= <<>> end),
    ?assertEqual(Before, History()),
    ?assertEqual(Requests, codex_requests()),
    keep_main_file(WB, Repo, Widgets, W, Read, Click, false),
    keep_main_file(WB, Repo, Widgets, W, Read, Click, true).

%% Main changed the launcher, while the proposal deleted it and added a menu.
%% Confirming the file decision must verify the combined preview exactly once.
keep_main_file(WB, Repo, Widgets, W, Read, Click, Mixed) ->
    Git = fun(Args) -> erm_work_git:git(Repo, Args) end,
    Run = fun(Args) -> {ok, Result} = erm_work:request(["--repo", Repo | Args]), Result end,
    Launcher = <<"apps/erm/src/erm_launcher.erl">>,
    Menu = <<"apps/erm/src/erm_panel_apps.erl">>,
    Panel = <<"apps/erm/src/erm_panel.erl">>,
    PanelCode = fun(Body) ->
        <<"-module(erm_panel).\n-export([click/2]).\nclick(menu, S) -> ",Body/binary,
          ";\nclick(_, S) -> S.\n">>
    end,
    WritePanel = fun(Root,Body) ->
        case Mixed of
            true -> ok = file:write_file(filename:join(Root, Panel),PanelCode(Body));
            false -> ok
        end
    end,
    File = filename:join(Repo, Launcher),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, <<"-module(erm_launcher).\n">>),
    WritePanel(Repo,<<"{old, S}">>),
    Git(["add", "--", "apps/erm/src"]),
    Git(["commit", "-qm", "launcher baseline"]),
    Query = case Mixed of true -> <<"mixeddeletetest">>; false -> <<"keepmaintest">> end,
    #{<<"id">> := Id, <<"token">> := Token, <<"base">> := Base, <<"path">> := Worktree} =
        Run(["session", Query, "--scope", "apps/erm"]),
    #{<<"status">> := <<"unchanged">>, <<"thread_id">> := Thread} =
        Run(["codex", Id, "--message", "fixture-nochange", "--json"]),
    History = fun() -> Run(["codex", Id, "--history"]) end,
    Before = #{<<"thread_id">> := Thread, <<"history">> := [_ | _]} = History(),
    Requests = codex_requests(),
    Context = #{dir := Workspace} = erm_work_codex:open(Repo, Id),
    ok = file:delete(filename:join(Workspace, Launcher)),
    ok = file:write_file(filename:join(Workspace, Menu), <<"-module(erm_panel_apps).\n">>),
    WritePanel(Workspace,<<"{menu, S}">>),
    #{<<"status">> := <<"verification_queued">>} = erm_work_codex:submit(Context),
    Current = <<"-module(erm_launcher).\n-export([show/0]).\nshow() -> desktop.\n">>,
    ok = file:write_file(File, Current),
    WritePanel(Repo,<<"{focus, S}">>),
    Git(["commit", "-qam", "update launcher"]),
    Main = Git(["rev-parse", "HEAD"]),
    #{<<"results">> := [#{<<"id">> := Id, <<"state">> := <<"review">>,
                         <<"candidate">> := Candidate, <<"preview">> := null,
                         <<"auto_error">> := <<"Cannot merge ",_/binary>>}]} =
        erm_work_auto:once(Repo, <<"eunit">>),
    Await = fun(Status) -> wait(fun() ->
        case sys:get_state(WB) of
            #{job := idle, selected := Id, item := #{<<"id">> := Id, <<"state">> := Status,
              <<"candidate">> := Candidate, <<"token">> := Token}} -> true;
            _ -> false
        end
    end) end,
    ok = gtkgs:config(W(wb_query), {text, Query}),
    Click(wb_find),
    Await(<<"review">>),
    blocked_card(WB, Read, Id),
    ok = legacy_manual(Repo, Id),
    Click(wb_find),
    wait(fun() -> Read(wb_conflicts, show) andalso maps:get(job, sys:get_state(WB)) =:= idle end),
    Click(wb_conflicts),
    wait(fun() -> Read(wb_conflict_panel, show) andalso Read(wb_keep_main_file, show) end),
    ?assertNot(Read(wb_conflict_mark, show) andalso Read(wb_conflict_mark, enable)),
    ?assertNot(Read(wb_conflict_verify, enable)),
    ?assertNot(Read(wb_resolution, editable)),
    Click(wb_show_diff),
    wait(fun() -> Read(wb_conflict_panes,show) end),
    ?assertNotEqual(nomatch,binary:match(Read(wb_conflict_source,text),<<"+ show() -> desktop.">>)),
    ?assertEqual(Current,Read(wb_resolution,text)),
    ?assertNot(Read(wb_resolution,editable)),
    Click(wb_show_diff),
    wait(fun() -> not Read(wb_conflict_panes,show) end),
    Click(wb_keep_main_file),
    wait(fun() -> Read(wb_confirm, show) end),
    ?assertNotEqual(nomatch, binary:match(Read(wb_question, label), Launcher)),
    FirstPrompt = Read(wb_confirm,data),
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm, show) end),
    ?assertMatch(#{<<"state">> := <<"review">>, <<"preview">> := null,
                   <<"candidate">> := Candidate, <<"token">> := Token}, Run(["hint", Id])),
    ?assertNot(Read(wb_conflict_verify, enable)),
    Click(wb_keep_main_file),
    wait(fun() -> Read(wb_confirm, show) end),
    ?assertNotEqual(FirstPrompt, Read(wb_confirm,data)),
    WB ! {gtkgs,wb_confirm,click,FirstPrompt,[]},
    ?assertMatch(#{confirm := {keep_main_file,_},job := idle},sys:get_state(WB)),
    Click(wb_confirm),
    Combined = PanelCode(<<"{menu, focus, S}">>),
    case Mixed of
        false -> ok;
        true ->
            %% The launcher decision cannot approve click/2 or start EUnit early.
            wait(fun() -> binary:match(Read(wb_conflict_path,label),Panel) =/= nomatch
                          andalso not Read(wb_keep_main_file,show) end),
            ?assertNot(Read(wb_conflict_verify,enable)),
            ?assertNot(Read(wb_auto_chunk,enable)),
            ?assertNot(Read(wb_auto_file,enable)),
            ?assertMatch(#{<<"state">> := <<"review">>,<<"preview">> := null},Run(["hint", Id])),
            ?assertEqual(Before,History()),
            Click(wb_conflict_previous),
            wait(fun() -> Read(wb_keep_main_file,label) =:= <<"Undo keep main">> end),
            Click(wb_keep_main_file),
            wait(fun() -> Read(wb_keep_main_file,label) =:= <<"Keep main file">> end),
            ?assertNot(Read(wb_conflict_verify,enable)),
            Click(wb_keep_main_file),
            wait(fun() -> Read(wb_confirm,show) end),
            Click(wb_confirm),
            wait(fun() -> not Read(wb_keep_main_file,show) andalso Read(wb_edit_resolution,show) end),
            Click(wb_edit_resolution),
            wait(fun() -> Read(wb_resolution,editable) end),
            ok = gtkgs:config(W(wb_resolution),{text,Combined}),
            Click(wb_conflict_mark),
            wait(fun() -> Read(wb_confirm,show) end),
            Click(wb_confirm)
    end,
    Await(<<"verified">>),
    ?assertNot(Read(wb_conflict_panel, show)),
    #{<<"preview">> := Preview, <<"preview_main">> := Main, <<"profile">> := <<"eunit">>,
      <<"resolution">> := #{<<"verified">> := true}, <<"eunit_scope">> := <<"apps/erm">>} =
        Run(["hint", Id]),
    ?assertEqual(<<Main/binary," ",Candidate/binary>>, Git(["show","-s","--format=%P",Preview])),
    ?assertEqual(<<>>, Git(["ls-tree", Candidate, "--", Launcher])),
    ?assertEqual(Git(["ls-tree", Main, "--", Launcher]), Git(["ls-tree", Preview, "--", Launcher])),
    Changed = Git(["diff", "--name-only", Main, Preview, "--"]),
    case Mixed of
        false -> ?assertEqual(Menu, Changed);
        true ->
            ?assertEqual(<<Panel/binary,"\n",Menu/binary>>, Changed),
            ?assertEqual(Combined,erm_work_git:raw(Repo,["cat-file","blob",<<Preview/binary,":",Panel/binary>>]))
    end,
    ?assertEqual(Git(["ls-tree", Candidate, "--", Menu]), Git(["ls-tree", Preview, "--", Menu])),
    ?assertEqual(Main, Git(["rev-parse", "HEAD"])),
    ?assertEqual(Base, erm_work_git:oid(Worktree, <<"HEAD">>)),
    #{<<"events">> := Events} = Run(["history", Id]),
    ?assertEqual([{ok, Preview}],
        [file:read_file(maps:get(<<"log">>, json:decode(D))) ||
            #{<<"action">> := <<"verification">>, <<"detail">> := D} <- Events]),
    ?assertNot(Read(wb_accept,show)),
    case Mixed of
        false -> ok;
        true ->
            %% Only explicit review and merge can publish the tested result.
            inspect(WB, Widgets, wb_review, <<"erm_launcher.erl">>),
            ?assertNot(Read(wb_accept,show)),
            inspect(WB, Widgets, wb_preview, <<"{menu, focus, S}">>),
            Click(wb_accept),
            Await(<<"accepted">>),
            Click(wb_queue),
            Await(<<"queued">>),
            ?assertEqual(Main,Git(["rev-parse","HEAD"])),
            Click(wb_merge),
            wait(fun() -> Read(wb_confirm,show) end),
            Click(wb_confirm),
            Await(<<"pending_learning">>),
            ?assertEqual(Preview,Git(["rev-parse","HEAD"])),
            ?assertEqual({ok,Current},file:read_file(File)),
            ?assertEqual({ok,Combined},file:read_file(filename:join(Repo,Panel))),
            inspect(WB, Widgets, wb_chat_history, <<"Fixture nochange">>)
    end,
    ?assertEqual(Before, History()),
    ?assertEqual(Requests, codex_requests()).

%% The chat can replace a streaming bubble while the test walks its children.
%% Retry the whole snapshot on a stale reference, never assert on partial text.
labels(Pid) -> labels(Pid,3).
labels(Pid,Left) ->
    try label_tree(maps:get(window,sys:get_state(Pid)))
    catch throw:stale_bubble when Left > 0 -> labels(Pid,Left-1) end.

label_tree(Ref) ->
    case {gtkgs:read(Ref,text),gtkgs:read(Ref,children)} of
        {{error,{object_not_found,_}},_} -> throw(stale_bubble);
        {_,{error,{object_not_found,_}}} -> throw(stale_bubble);
        {Text,Children} -> [Text|lists:append([label_tree(C) || C <- Children])]
    end.

%% Unnamed card widgets are replaced on redraw. Fetch the current reference
%% each time rather than holding an obsolete button across state transitions.
widget_lookup(Pid, Widgets) ->
    fun(Name) ->
        case maps:find(Name, Widgets) of
            {ok, Ref} -> Ref;
            error ->
                #{selected := Id, cards := Cards} = sys:get_state(Pid),
                maps:get(Name, maps:get(Id, Cards, #{}), undefined)
        end
    end.

reader(W) ->
    fun(Name, Property) ->
        case W(Name) of
            undefined when Property =:= show -> false;
            Ref -> gtkgs:read(Ref, Property)
        end
    end.

press(Pid, W, Name) ->
    ready(Pid, Name),
    ok = gtkgs:inject(W(Name), clicked, #{}).

%% Distinguish intentional repeated operations from the duplicate events
%% injected directly by the tests. Avoid a blanket delay on unrelated clicks.
ready(Pid, Name) ->
    wait(fun() ->
        Now = erlang:monotonic_time(millisecond),
        #{clicks := Clicks} = sys:get_state(Pid),
        not lists:any(fun({Key, Until}) ->
            (Key =:= Name orelse (is_tuple(Key) andalso element(1, Key) =:= Name))
                andalso Until > Now
        end, maps:to_list(Clicks))
    end).

collect(Ref, Acc) ->
    Next = case gtkgs:read(Ref, name) of undefined -> Acc; K -> Acc#{K => Ref} end,
    lists:foldl(fun collect/2, Next, gtkgs:read(Ref, children)).

wait(F) -> wait(F, 500).
wait(F, 0) -> ?assert(F());
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(15), wait(F, N - 1) end.
-endif.
