%% Real Git + private ECAI snapshot + GTKGS protocol. No account or model.
-module(erm_work_support_ui_tests).
-include_lib("eunit/include/eunit.hrl").
-ifdef(ERM_WORKBENCH_UI_ISOLATED).

support_test_() -> {timeout, 35, fun exercise/0}.

exercise() ->
    Repo = unicode:characters_to_binary(os:getenv("WB_TEST_DIR")),
    Path = filename:join(os:getenv("HOME"), "ecai.json"),
    true = os:putenv("ERM_WORK_ECAI", Path),
    application:set_env(erm, chat, #{token => <<>>, api_module => erm_chat_test_api}),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_chat_test_backend,
                                         gs => #{test_mode => true}}),
    unlink(Sup),
    try
        {ok, W} = erm_workbench:show(),
        State = fun() -> sys:get_state(W) end,
        wait(fun() -> maps:get(job, State()) =:= idle end),
        Buttons = widgets(maps:get(window, State()), #{}),
        Click = fun(K) -> ok = gtkgs:inject(maps:get(K, Buttons), clicked, #{}) end,
        ?assertEqual(true, gtkgs:read(maps:get(wb_support, Buttons), show)),
        Click(wb_support), Click(wb_support),
        wait(fun() -> is_map(maps:get(support_context, State(), undefined)) end),
        #{support := {Chat, _}, support_context := Context} = State(),
        ?assertEqual(<<"No checkout open">>, maps:get(stage, Context)),
        ?assertMatch(#{requests := 0, login_modal := false}, erm_chat:status(Chat)),
        ?assertEqual(undefined, whereis(erm_chat)),
        %% Newer layouts open in Workflow. Leave it before using setup.
        case maps:is_key(workflow, State()) of
            true ->
                Click(wb_workflow),
                wait(fun() -> not maps:is_key(workflow, State()) end);
            false -> ok
        end,
        ok = gtkgs:config(maps:get(wb_repo, Buttons), {text, Repo}),
        Click(wb_trust),
        wait(fun() -> maps:get(job, State()) =:= idle andalso maps:get(target, State()) =:= Repo end),
        ok = gtkgs:config(maps:get(wb_query, Buttons), {text, <<"Private customer task">>}),
        Click(wb_new),
        wait(fun() -> is_map(maps:get(item, State())) andalso maps:get(job, State()) =:= idle end),
        Head = erm_work_git:oid(Repo, <<"refs/heads/main">>),
        Snapshot = #{producer => erm_work_ecai, schema => 1, branch => main, head => Head,
            created_at => erlang:system_time(second), unavailable => [],
            repairs => [], modules => [], vulnerabilities => [], integration => [],
            learner => #{source_commit => Head, phase => learning, ready => false,
                         total => 7, completed => 4, queued => 2, inflight_count => 1, failed_count => 0}},
        ok = file:write_file(Path, json:encode(Snapshot)),
        ok = file:change_mode(Path, 8#600),
        Click(wb_refresh),
        wait(fun() ->
            #{support_context := #{learning := Learning}} = State(),
            binary:match(Learning, <<"4 of 7">>) =/= nomatch
        end),
        #{support_context := Updated, selected := Id} = State(),
        Text = erm_work_support:summary(Updated),
        ?assertEqual(nomatch, binary:match(Text, [Repo, Head, Id, <<"Private customer task">>])),
        %% Reopening must preserve both the chat and the Workbench state,
        %% even in the middle of a verification or a pending confirmation.
        Job = {self(), make_ref(), verify},
        Prompt = {merge, Id},
        sys:replace_state(W, fun(S) -> S#{job := Job, confirm := Prompt} end),
        Click(wb_support),
        wait(fun() -> maps:get(stage, maps:get(support_context, State())) =:= <<"Operation in progress">> end),
        ?assertMatch(#{support := {Chat, _}, job := Job, confirm := Prompt, selected := Id}, State()),
        ?assertMatch(#{requests := 0, pending := 0}, erm_chat:status(Chat)),
        Mon = monitor(process, Chat),
        ok = erm_workbench:close(),
        receive {'DOWN', Mon, process, Chat, normal} -> ok after 3000 -> error(orphan_window) end
    after
        erm_workbench:close(), gen_server:stop(Sup), os:unsetenv("ERM_WORK_ECAI"),
        application:unset_env(erm, chat), file:delete(Path)
    end.

widgets(Ref, Acc) ->
    Next = case gtkgs:read(Ref, name) of undefined -> Acc; K -> Acc#{K => Ref} end,
    lists:foldl(fun widgets/2, Next, gtkgs:read(Ref, children)).

wait(F) -> wait(F, 400).
wait(F, 0) -> ?assert(F());
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(20), wait(F, N - 1) end.
-endif.
