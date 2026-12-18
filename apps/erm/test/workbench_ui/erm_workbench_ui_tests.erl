-module(erm_workbench_ui_tests).
-include_lib("eunit/include/eunit.hrl").

-ifdef(ERM_WORKBENCH_UI_ISOLATED).
workbench_test_() -> {timeout, 30, fun workbench/0}.
workbench() ->
    Repo = unicode:characters_to_binary(os:getenv("WB_TEST_DIR")),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake,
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
        ok = gtkgs:inject(maps:get(wb_forget, Second), clicked, #{}),
        wait(fun() -> gtkgs:read(maps:get(wb_repo, Second), text) =:= <<>> end),
        ?assertEqual([Other], gtkgs:read(maps:get(wb_recent, Second), items)),
        ?assertEqual([], gtkgs:read(maps:get(wb_rows, Second), items)),
        ?assertEqual({ok, <<"changes">>}, file:read_file(Draft))
    after
        erm_workbench:close(), gen_server:stop(Sup)
    end.


collect(Ref, Acc) ->
    Next = case gtkgs:read(Ref, name) of undefined -> Acc; K -> Acc#{K => Ref} end,
    lists:foldl(fun collect/2, Next, gtkgs:read(Ref, children)).

wait(F) -> wait(F, 500).
wait(F, 0) -> ?assert(F());
wait(F, N) -> case F() of true -> ok; false -> timer:sleep(15), wait(F, N - 1) end.
-endif.
