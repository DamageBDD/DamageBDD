%% Two submissions under a real repository lock. Neither requires a model.
-module(erm_work_pilot_ui_tests).
-include_lib("eunit/include/eunit.hrl").
-ifdef(ERM_WORKBENCH_UI_ISOLATED).

pilot_test_() -> {timeout, 45, fun exercise/0}.

exercise() ->
    Repo = unicode:characters_to_binary(os:getenv("WB_TEST_DIR")),
    {ok,_} = erm_work:request(["trust",Repo]),
    {ok,_} = erm_work:request(["--repo",Repo,"session","Existing request","--scope","apps/erm"]),
    Home = erm_work_worker:home(Repo),
    Ledger = filename:join(Home,<<"ledger.etf">>),
    {ok,Before} = file:read_file(Ledger),
    {ok,Sup} = gtknode4_sup:start_link(#{mode => fake,backend => erm_chat_test_backend,
                                         gs => #{test_mode => true}}),
    unlink(Sup),
    try
        {ok,Pid} = erm_workbench:show(),
        State = fun() -> sys:get_state(Pid) end,
        wait(fun() -> maps:get(target,State()) =:= Repo andalso maps:get(job,State()) =:= idle end),
        Widgets = widgets(maps:get(window,State()),#{}),
        Click = fun(K) -> ok = gtkgs:inject(maps:get(K,Widgets),clicked,#{}) end,
        Read = fun(K,F) -> gtkgs:read(maps:get(K,Widgets),F) end,
        Draft = fun(T) -> ok = gtkgs:config(maps:get(wb_pilot_prompt,Widgets),{text,T}) end,
        ?assertNot(Read(wb_pilot_panel,show)),
        Click(wb_pilot_toggle),
        wait(fun() -> maps:is_key(pilot_stamp,State()) end),
        ?assertMatch(<<"observer",_/binary>>,Read(wb_pilot_summary,label)),
        %% Stay in the default workflow during submission. The ledger lock
        %% simulates a caller holding an exclusive operation on local main.
        erm_work_os:lock(filename:join(Home,<<"native.lock">>),fun() ->
            First = maps:get(pilot_stamp,State()),
            Draft(<<"Add keyboard navigation\nPreserve shortcuts">>),
            Click(wb_pilot_queue),
            wait(fun() -> Read(wb_pilot_prompt,text) =:= <<>> andalso
                          binary:match(Read(wb_pilot_summary,label),<<"1 saved">>) =/= nomatch end),
            Draft(<<"Allow filtering">>),
            Pid ! {gtkgs,wb_pilot_queue,click,First,[]},
            ?assertNot(maps:is_key(pilot_job,State())),
            ?assertEqual(<<"Allow filtering">>,Read(wb_pilot_prompt,text)),
            Click(wb_pilot_queue),
            wait(fun() -> binary:match(Read(wb_pilot_summary,label),<<"2 saved">>) =/= nomatch end),
            ?assertNotEqual(nomatch,binary:match(Read(wb_pilot_plan,text),<<"Allow filtering">>)),
            Draft(<<"Local draft">>),
            Click(wb_pilot_toggle),
            wait(fun() -> not Read(wb_pilot_panel,show) end),
            Click(wb_pilot_toggle),
            wait(fun() -> Read(wb_pilot_panel,show) andalso maps:is_key(pilot_stamp,State()) end),
            ?assertEqual(<<"Local draft">>,Read(wb_pilot_prompt,text)),
            %% A policy change between reading and saving cannot promote
            %% an observer draft silently. The text remains editable.
            #{<<"confirm">> := #{<<"assisted">> := Pin}} = erm_work_pilot:status(Repo),
            erm_work_pilot:command(Repo,<<"pilot-mode">>,<<"assisted">>,#{<<"--confirm">>=>Pin}),
            Click(wb_pilot_queue),
            wait(fun() -> maps:get(pilot_mode,State(),undefined) =:= <<"assisted">> end),
            ?assertEqual(<<"Local draft">>,Read(wb_pilot_prompt,text)),
            ?assertMatch(#{<<"jobs">> := [_,_]},erm_work_pilot:status(Repo)),
            erm_work_pilot:command(Repo,<<"pilot-mode">>,<<"observer">>,#{}),
            Pid ! {timeout,maps:get(pilot_timer,State()),pilot_tick},
            wait(fun() -> maps:get(pilot_mode,State(),undefined) =:= <<"observer">> end),
            ?assertEqual({ok,Before},file:read_file(Ledger))
        end),
        wait(fun() -> maps:get(poll,State()) =:= idle end)
    after
        erm_workbench:close(),
        gen_server:stop(Sup)
    end,
    ?assertMatch(#{<<"mode">> := <<"observer">>,<<"jobs">> := [_,_]},erm_work_pilot:status(Repo)),
    ?assertEqual({ok,Before},file:read_file(Ledger)).

widgets(Ref, Acc) ->
    Next = case gtkgs:read(Ref,name) of undefined -> Acc; K -> Acc#{K=>Ref} end,
    lists:foldl(fun widgets/2,Next,gtkgs:read(Ref,children)).

wait(F) -> wait(F,300).
wait(F,0) -> ?assert(F());
wait(F,N) -> case F() of true -> ok; false -> timer:sleep(15), wait(F,N-1) end.
-endif.
