-module(erm_workbench_ui_tests).
-include_lib("eunit/include/eunit.hrl").

-ifdef(ERM_WORKBENCH_UI_ISOLATED).
workbench_test_() -> {timeout, 65, fun workbench/0}.
workbench() ->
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
        W = fun(K) -> maps:get(K, Widgets) end,
        Read = fun(K, Prop) -> gtkgs:read(W(K), Prop) end,
        Set = fun(K, T) -> ok = gtkgs:config(W(K), {text, T}) end,
        Click = fun(K, Prefix) ->
            %% Wait for the specific action, not the pre-click idle state.
            ok = gtkgs:inject(W(K), clicked, #{}),
            wait(fun() ->
                binary:match(Read(wb_note, label), Prefix) =:= {0, byte_size(Prefix)}
                    andalso maps:get(job, sys:get_state(Pid)) =:= idle
            end)
        end,
        wait(fun() -> maps:get(job, sys:get_state(Pid)) =:= idle end),
        ?assertEqual(<<>>, Read(wb_repo, text)),
        ?assertEqual(false, Read(wb_copy, enable)),
        Set(wb_repo, <<"relative">>),
        Click(wb_refresh, <<"Enter the absolute">>),
        Set(wb_repo, Repo),
        Click(wb_refresh, <<"Inspect this checkout">>),
        ?assertEqual([], Read(wb_recent, items)),
        Click(wb_trust, <<"0 work items">>),
        ?assertEqual([Repo], Read(wb_recent, items)),
        ?assertMatch(<<"Describe a task", _/binary>>, Read(wb_hint, label)),
        ?assertMatch(<<"ECAI snapshot unavailable", _/binary>>, Read(wb_ecai, label)),
        Click(wb_new, <<"Describe">>),
        Set(wb_query, <<"Repair wallet $(touch injected)">>),
        Click(wb_find, <<"0 work items">>),
        ?assertEqual([], Read(wb_rows, items)),
        ?assertNot(filelib:is_dir(filename:join(Repo, <<".git/worktrees">>))),
        Click(wb_new, <<"Worktree created">>),
        ?assertMatch([_], Read(wb_rows, items)),
        ?assertEqual(true, Read(wb_export, show)),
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
        ?assertMatch([_], Read(wb_rows, items)),
        Set(wb_query, <<"unrelated">>),
        Click(wb_find, <<"0 work items">>),
        ?assertEqual([], Read(wb_rows, items)),
        ?assertEqual(false, Read(wb_copy, enable)),
        ?assertEqual(false, Read(wb_copy_command, enable)),
        ?assertEqual(<<>>, Read(wb_command, label)),
        Other = unicode:characters_to_binary(os:getenv("WB_OTHER_DIR")),
        Set(wb_repo, Other),
        Click(wb_trust, <<"0 work items">>),
        wait(fun() -> Read(wb_recent, items) =:= [Other, Repo] andalso
                      maps:get(job, sys:get_state(Pid)) =:= idle end),
        ok = gtkgs:inject(W(wb_recent), selection_changed, #{index => 1}),
        wait(fun() -> Read(wb_repo, text) =:= Repo andalso
                      Read(wb_rows, items) =/= [] andalso
                      maps:get(job, sys:get_state(Pid)) =:= idle end),
        ok = gtkgs:inject(Window, hidden, #{}),
        wait(fun() -> whereis(erm_workbench) =:= undefined end),
        ?assertEqual([], gtkgs:stylesheets()),
        {ok, Pid2} = erm_workbench:show(),
        wait(fun() -> maps:get(job, sys:get_state(Pid2)) =:= idle end),
        Second = collect(maps:get(window, sys:get_state(Pid2)), #{}),
        ?assertEqual(Repo, gtkgs:read(maps:get(wb_repo, Second), text)),
        ?assertMatch([_], gtkgs:read(maps:get(wb_rows, Second), items)),
        ?assertMatch(<<"Preserve uncommitted", _/binary>>, gtkgs:read(maps:get(wb_hint, Second), label)),
        {ok, WorkSup} = erm_work_sup:start_link(),
        unlink(WorkSup),
        {Id, Base} = try session(Pid2, Repo, Downloads, Second)
                     after gen_server:stop(WorkSup) end,
        with_verifier(fun() -> merge(Pid2, Repo, Id, Base, Second) end),
        codex(Pid2, Repo, Second),
        ok = gtkgs:inject(maps:get(wb_forget, Second), clicked, #{}),
        wait(fun() -> gtkgs:read(maps:get(wb_repo, Second), text) =:= <<>> end),
        ?assertEqual([Other], gtkgs:read(maps:get(wb_recent, Second), items)),
        ?assertEqual([], gtkgs:read(maps:get(wb_rows, Second), items)),
        ?assertEqual({ok, <<"changes">>}, file:read_file(Draft))
    after
        erm_workbench:close(), gen_server:stop(Sup)
    end.

session(Pid, Repo, Downloads, Widgets) ->
    State = fun() -> sys:get_state(Pid) end,
    W = fun(K) -> maps:get(K, Widgets) end,
    Read = fun(K, Prop) -> gtkgs:read(W(K), Prop) end,
    Click = fun(K) -> ok = gtkgs:inject(W(K), clicked, #{}) end,
    ?assertEqual(true, maps:get(watching, State())),
    Click(wb_watch),
    wait(fun() -> maps:get(watching, State()) =:= false andalso maps:get(poll, State()) =:= idle end),
    PausedCursor = maps:get(cursor, State()),
    ?assertEqual(<<"Resume updates">>, Read(wb_watch, label)),
    ok = gtkgs:config(W(wb_query), {text, <<"Parallel wallet tab">>}),
    Click(wb_session),
    wait(fun() -> binary:match(Read(wb_note, label), <<"Snapshot ready">>) =/= nomatch end),
    [#{<<"token">> := Token, <<"base">> := Base, <<"archive">> := Archive, <<"id">> := Id}] =
        maps:get(rows, State()),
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
    Click(wb_watch),
    wait(fun() -> not maps:get(watching, State()) andalso maps:get(poll, State()) =:= idle end),
    [Label] = Read(wb_rows, items),
    ?assertNotEqual(nomatch, binary:match(Label, <<"Verification failed">>)),
    ?assertEqual(false, Read(wb_merge, show)),
    ?assertEqual(false, Read(wb_accept, show)),
    ?assertEqual(true, Read(wb_verify, show)),
    [#{<<"candidate">> := SHA}] = maps:get(rows, State()),
    inspect(Pid, Widgets, wb_log, <<"Candidate ", SHA/binary>>),
    inspect(Pid, Widgets, wb_history, <<"auto_failed">>),
    inspect(Pid, Widgets, wb_review, <<"+example">>),
    ?assertEqual(false, Read(wb_accept, show)),
    {Id, Base}.

inspect(Pid, Widgets, Button, Expected) ->
    W = fun(K) -> maps:get(K, Widgets) end,
    ?assertEqual(true, gtkgs:read(W(Button), show)),
    ok = gtkgs:inject(W(Button), clicked, #{}),
    wait(fun() -> gtkgs:read(W(wb_viewer), show) andalso maps:get(job, sys:get_state(Pid)) =:= idle end),
    ?assertEqual(false, gtkgs:read(W(wb_diff), editable)),
    ?assertNotEqual(nomatch, binary:match(gtkgs:read(W(wb_diff), text), Expected)),
    ok = gtkgs:inject(W(wb_close_view), clicked, #{}),
    wait(fun() -> not gtkgs:read(W(wb_viewer), show) end).

%% The isolated test VM has no offline dependency cache. Double only the
%% sandbox build and record the exact Git object each EUnit run received.
with_verifier(Fun) ->
    {erm_work_verify, Original, Path} = code:get_object_code(erm_work_verify),
    File = filename:join(os:getenv("HOME"), "erm_work_verify.erl"),
    ok = file:write_file(File, <<
        "-module(erm_work_verify).\n-export([run/4]).\n"
        "run(Repo, Commit, <<\"eunit\">>, Log) ->\n"
        "    Repo = unicode:characters_to_binary(os:getenv(\"WB_TEST_DIR\")),\n"
        "    Commit = erm_work_git:oid(Repo, Commit),\n"
        "    ok = file:write_file(Log, Commit, [exclusive]), true.\n">>, [exclusive]),
    {ok, erm_work_verify, Beam} = compile:noenv_file(File, [binary, warnings_as_errors]),
    {module, erm_work_verify} = code:load_binary(erm_work_verify, File, Beam),
    try Fun()
    after
        true = code:soft_purge(erm_work_verify),
        {module, erm_work_verify} = code:load_binary(erm_work_verify, Path, Original),
        true = code:soft_purge(erm_work_verify),
        ok = file:delete(File)
    end.

merge(Pid, Repo, Id, Base, Widgets) ->
    W = fun(K) -> maps:get(K, Widgets) end,
    Read = fun(K, Prop) -> gtkgs:read(W(K), Prop) end,
    Click = fun(K) ->
        ?assertEqual(true, Read(K, show)),
        ok = gtkgs:inject(W(K), clicked, #{})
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
    Click(wb_cancel),
    wait(fun() -> not Read(wb_confirm, show) end),
    ?assertEqual(Base, Head()),
    %% An external change between the two clicks must invalidate approval.
    Confirm(),
    ok = file:write_file(filename:join(Repo, <<"unrelated">>), <<"preserved\n">>),
    erm_work_git:git(Repo, ["add", "unrelated"]),
    erm_work_git:git(Repo, ["commit", "-qm", "advance main"]),
    NewMain = Head(),
    Click(wb_confirm),
    wait(fun() -> not Read(wb_confirm, show) andalso maps:get(job, State()) =:= idle end),
    Await(<<"queued">>),
    ?assertEqual(NewMain, Head()),
    Confirm(),
    Click(wb_confirm),
    Await(<<"pending_learning">>),
    Landed = Head(),
    ?assertEqual(<<NewMain/binary, " ", Candidate/binary>>,
                 erm_work_git:git(Repo, ["show", "-s", "--format=%P", Landed])),
    ?assertEqual({ok, <<"preserved\n">>}, file:read_file(filename:join(Repo, <<"unrelated">>))),
    ?assertEqual({ok, <<"example\n">>}, file:read_file(filename:join(Repo, <<"apps/erm/example.erl">>))),
    [Label] = Read(wb_rows, items),
    ?assertNotEqual(nomatch, binary:match(Label, <<"Merged">>)),
    ?assertEqual(false, Read(wb_merge, show)),
    ?assertEqual(false, Read(wb_confirm, show)),
    ?assertNotEqual(nomatch, binary:match(Read(wb_hint, label), binary:part(Landed, 0, 12))),
    ok = gtkgs:inject(W(wb_merge), clicked, #{}),
    ok = gtkgs:inject(W(wb_confirm), clicked, #{}),
    Await(<<"pending_learning">>),
    ?assertEqual(Landed, Head()),
    ?assertEqual(false, Read(wb_confirm, show)),
    ?assertEqual(<<"My next feature">>, Read(wb_query, text)),
    {ok, #{<<"events">> := Events}} = erm_work:request(["--repo", Repo, "history", Id]),
    Logs = [maps:get(<<"log">>, json:decode(D)) ||
            #{<<"action">> := <<"verification">>, <<"detail">> := D} <- Events],
    ?assertEqual([{ok, Candidate}, {ok, Landed}], [file:read_file(L) || L <- Logs]).

%% The GTKGS controller drives the real session, staging and verification
%% modules. The only Codex binary in this fixture is a local protocol double.
codex(WB, Repo, Widgets) ->
    W = fun(N) -> maps:get(N, Widgets) end,
    Click = fun(N) -> ok = gtkgs:inject(W(N), clicked, #{}) end,
    State = fun() -> sys:get_state(WB) end,
    ?assertEqual(false, gtkgs:read(W(wb_codex), show)),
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
    K1 = Session(<<"fixture-nochange">>),
    {A,WA} = Open(K1),
    K2 = {Repo,Id,_} = Session(<<"fixture-wait">>),
    {B,WB2} = Open(K2),
    ?assertNotEqual(A,B),
    ?assertEqual(<<"fixture-nochange">>,gtkgs:read(maps:get(cd_composer,WA),text)),
    ?assertEqual(<<"fixture-wait">>,gtkgs:read(maps:get(cd_composer,WB2),text)),
    ?assertEqual([], filelib:wildcard(filename:join(os:getenv("CODEX_HOME"),"requests-*.jsonl"))),
    ok = gtkgs:inject(maps:get(cd_send,WA), clicked, #{}),
    ok = gtkgs:inject(maps:get(cd_send,WB2), clicked, #{}),
    wait(fun() -> lists:member(<<"Fixture wait">>,labels(B)) end),
    wait(fun() -> lists:member(<<"Fixture nochange">>,labels(A)) andalso
                  not maps:get(busy,erm_chat:status(A)) end),
    ?assertNot(lists:member(<<"Fixture wait">>,labels(A))),
    ?assertNot(lists:member(<<"Fixture nochange">>,labels(B))),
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
    %% A failed offline check enables only the explicit revision buttons.
    erm_work_auto:once(Repo,<<"eunit">>),
    wait(fun() -> gtkgs:read(maps:get(cd_diagnostics,WB2),show) end),
    ?assertMatch({error,_},erm_chat:send(B,<<"do not replace">>)),
    ok = gtkgs:config(maps:get(cd_composer,WB2),{text,<<"fixture-beta">>}),
    ok = gtkgs:inject(maps:get(cd_diagnostics,WB2), clicked, #{}),
    wait(fun() -> maps:get(state,erm_chat:status(B)) =:= <<"verification_queued">> end),
    {ok, #{<<"diff">>:=Diff}} = erm_work:request(["--repo",Repo,"review",Id]),
    ?assertNotEqual(nomatch,binary:match(Diff,<<"+beta">>)),
    ?assertEqual(nomatch,binary:match(Diff,<<"preview-only">>)),
    ok = erm_chat:stop(B),
    ok = erm_chat:stop(A),
    ?assert(is_process_alive(WB)),
    ?assertEqual(1,length(gtkgs:stylesheets())),
    %% Reopening a saved chat restores local history without another turn.
    Files = filelib:wildcard(filename:join(os:getenv("CODEX_HOME"),"requests-*.jsonl")),
    {_,FirstId,_} = K1,
    {ok, Reopened} = erm_chat:open_codex(Repo,FirstId),
    wait(fun() -> lists:member(<<"Fixture nochange">>,labels(Reopened)) end),
    ?assertEqual(Files,filelib:wildcard(filename:join(os:getenv("CODEX_HOME"),"requests-*.jsonl"))),
    ok = erm_chat:stop(Reopened).

labels(Pid) when is_pid(Pid) -> labels(maps:get(window,sys:get_state(Pid)));
labels(Ref) ->
    [gtkgs:read(Ref,text)|lists:append([labels(C) || C <- gtkgs:read(Ref,children)])].

collect(Ref, Acc) ->
    Next = case gtkgs:read(Ref, name) of undefined -> Acc; K -> Acc#{K => Ref} end,
    lists:foldl(fun collect/2, Next, gtkgs:read(Ref, children)).

wait(F) -> wait(F, 500).
wait(F, 0) -> ?assert(F());
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(15), wait(F, N - 1) end.
-endif.
