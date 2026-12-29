-module(erm_games_ui_tests).
-include_lib("eunit/include/eunit.hrl").

search_and_order_test() ->
    Native = #{id => <<"beamng">>, title => <<"BeamNG.drive">>, genre => <<"Driving">>,
        installed => true, favorite => true, last_played => 8, launch => #{backend => native}},
    Steam = #{id => <<"sandstorm">>, title => <<"Insurgency: Sandstorm">>, genre => <<"Shooter">>,
        installed => false, favorite => false, last_played => 10, launch => #{backend => steam}},
    ?assertEqual([Native], erm_games_ui:visible_games([Steam,Native], <<"DRIVING native">>, all, title)),
    ?assertEqual([Native], erm_games_ui:visible_games([Steam,Native], <<>>, installed, title)),
    ?assertEqual([Native], erm_games_ui:visible_games([Steam,Native], <<>>, favorites, recent)),
    ?assertEqual([Steam,Native], erm_games_ui:visible_games([Native,Steam], <<>>, all, recent)),
    ?assertEqual([], erm_games_ui:visible_games([Native,Steam], <<"missing title">>, all, title)).

arguments_are_data_test() ->
    ?assertEqual({ok,["two words","", "$(touch nope); $HOME"]},
        erm_games_ui:parse_arguments(<<"[\"two words\",\"\",\"$(touch nope); $HOME\"]">>)),
    ?assertMatch({error,_}, erm_games_ui:parse_arguments(<<"[42]">>)),
    ?assertMatch({error,_}, erm_games_ui:parse_arguments(<<"[\"\\u0000\"]">>)),
    ?assertMatch({error,_}, erm_games_ui:parse_arguments(<<"{\"args\":[]}">>)),
    ?assertEqual({ok,[{"MANGOHUD","1"}]},
        erm_games_ui:parse_environment(<<"{\"MANGOHUD\":\"1\"}">>)),
    ?assertMatch({error,_}, erm_games_ui:parse_environment(<<"{\"BAD=KEY\":\"value\"}">>)),
    ?assertMatch({error,_}, erm_games_ui:parse_environment(<<"{\"KEY\":null}">>)).

ui_lifecycle_test_() -> {timeout, 30, fun ui_lifecycle/0}.
ui_lifecycle() ->
    Root = filename:join("/tmp", "erm-games-ui-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Root),
    ok = file:change_mode(Root, 8#700),
    OldXdg = os:getenv("XDG_DATA_HOME"),
    %% Never run the user's actual monitor during tests. Exercise literal paths.
    Data = filename:join(Root, "graphics & tests"),
    OldGames = application:get_env(erm, games),
    OldDisplay = application:get_env(erm, display_manager),
    OldLog = application:get_env(erm, log_to_file),
    application:set_env(erm, display_manager, #{mode => disabled}),
    application:set_env(erm, games, #{home => Root, config_path => filename:join(Root,"games.json"),
        data_dir => filename:join(Root,"data"), steam_roots => [], game_dirs => [],
        heroic_roots => [], legendary_roots => []}),
    application:set_env(erm, log_to_file, false),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake,
                                       gs => #{test_mode => true}}), unlink(Sup),
    try
        true = os:putenv("XDG_DATA_HOME", Data),
        ok = gtknode4:await_ready(2000),
        {ok,_} = erm_games:ensure_started(),
        {ok, _} = erm_games:save_game(#{id => <<"ui-flatpak">>, title => <<"UI Flatpak Game">>,
            launch => #{backend => steam, app_id => "999", runner => "/bin/echo",
                        flatpak_id => "com.valvesoftware.Steam", args => ["two words"]}}),
        {ok, _} = erm_games:save_game(#{id => <<"ui-running">>, title => <<"UI Running Game">>,
            launch => #{backend => native, executable => os:find_executable("sleep"), args => ["2"]}}),
        {ok, _} = erm_games_ui:show(),
        ok = until(fun() -> maps:get(selected, erm_games_ui:status()) =:= <<"beamng">> end),
        flow_contract(),
        known_steam_id(),
        Search = maps:get(search, maps:get(widgets, erm_games_ui:status())),
        ok = gtkgs:config(Search, {text, "UI Flatpak"}),
        ok = gtkgs:inject(Search, changed, #{text => <<"UI Flatpak">>}),
        ok = until(fun() -> maps:get(visible_ids, erm_games_ui:status()) =:= [<<"ui-flatpak">>] end),
        [Card] = maps:get(cards, erm_games_ui:status()),
        click(maps:get(select, Card)),
        ok = until(fun() -> maps:get(selected, erm_games_ui:status()) =:= <<"ui-flatpak">> end),
        click(maps:get(configure, maps:get(widgets, erm_games_ui:status()))),
        ok = until(fun() -> is_map(maps:get(editor, erm_games_ui:status())) end),
        E = maps:get(editor, erm_games_ui:status()), Fields = maps:get(fields, E),
        ?assertEqual(<<"com.valvesoftware.Steam">>, field_value(flatpak_id, Fields)),
        ?assertEqual(<<"/bin/echo">>, field_value(runner, Fields)),
        TitleRef = maps:get(entry, maps:get(title, Fields)),
        ok = gtkgs:config(TitleRef, {text, "My unsaved draft"}),
        ok = erm_games:favorite(<<"ui-flatpak">>, true),
        whereis(erm_games_ui) ! poll,
        ok = until(fun() -> maps:get(busy, erm_games_ui:status()) =:= false end),
        %% Snapshot delivery must preserve draft edits, selection and filter.
        timer:sleep(100),
        ?assertEqual(<<"My unsaved draft">>, gtkgs:read(TitleRef, text)),
        ?assertEqual(<<"UI Flatpak">>, maps:get(query, erm_games_ui:status())),
        [RetainedCard] = maps:get(cards, erm_games_ui:status()),
        ?assertEqual(maps:get(root,Card),maps:get(root,RetainedCard)),
        click(maps:get(save, E)),
        ok = until(fun() -> maps:get(editor, erm_games_ui:status()) =:= undefined end),
        Saved = game(<<"ui-flatpak">>),
        ?assertEqual("com.valvesoftware.Steam", maps:get(flatpak_id, maps:get(launch, Saved))),
        ?assertEqual("/bin/echo", maps:get(runner, maps:get(launch, Saved))),
        ?assertEqual(["two words"], maps:get(args, maps:get(launch, Saved))),
        ?assertEqual(<<"My unsaved draft">>, maps:get(title, Saved)),
        click(maps:get(configure, maps:get(widgets, erm_games_ui:status()))),
        ok = until(fun() -> is_map(maps:get(editor, erm_games_ui:status())) end),
        E2 = maps:get(editor, erm_games_ui:status()),
        click(maps:get(heroic, maps:get(methods,E2))),
        ok = until(fun() -> maps:get(backend, maps:get(editor, erm_games_ui:status())) =:= heroic end),
        Fields2 = maps:get(fields, maps:get(editor, erm_games_ui:status())),
        ?assertEqual(<<>>, field_value(runner, Fields2)),
        ?assertEqual(<<>>, field_value(flatpak_id, Fields2)),
        ?assertEqual(<<>>, field_value(app_id, Fields2)),
        click(maps:get(cancel, E2)),
        ok = until(fun() -> maps:get(editor, erm_games_ui:status()) =:= undefined end),
        {ok, launching} = erm_games:launch(<<"ui-running">>),
        ok = until(fun() -> maps:get(status, game(<<"ui-running">>)) =:= running end),
        ok = erm_games_ui:close(),
        ?assert(is_pid(whereis(erm_games))),
        ?assertEqual(running, maps:get(status, game(<<"ui-running">>))),
        ok = until(fun() -> maps:get(status, game(<<"ui-running">>)) =:= ready end),
        ?assertEqual(#{open => false}, erm_games_ui:status()),
        ?assertEqual([], gtkgs:stylesheets()),
        ok = erm_games:stop(),
        ecai_controls(Data)
    after
        try erm_games_ui:close() catch _:_ -> ok end,
        try erm_games:stop() catch _:_ -> ok end,
        exit(Sup, shutdown),
        case OldXdg of false -> os:unsetenv("XDG_DATA_HOME"); _ -> os:putenv("XDG_DATA_HOME", OldXdg) end,
        restore(games, OldGames), restore(display_manager, OldDisplay), restore(log_to_file, OldLog),
        file:del_dir_r(Root)
    end.

known_steam_id() ->
    click(maps:get(configure, maps:get(widgets, erm_games_ui:status()))),
    ok = until(fun() -> is_map(maps:get(editor, erm_games_ui:status())) end),
    E = maps:get(editor, erm_games_ui:status()),
    ?assertEqual(steam, maps:get(backend, E)),
    ?assertEqual(<<"284160">>, field_value(app_id, maps:get(fields, E))),
    click(maps:get(native, maps:get(methods, E))),
    ok = until(fun() -> maps:get(backend, maps:get(editor, erm_games_ui:status())) =:= native end),
    click(maps:get(steam, maps:get(methods, E))),
    ok = until(fun() -> maps:get(backend, maps:get(editor, erm_games_ui:status())) =:= steam end),
    ?assertEqual(<<"284160">>, field_value(app_id, maps:get(fields, E))),
    click(maps:get(cancel, E)),
    ok = until(fun() -> maps:get(editor, erm_games_ui:status()) =:= undefined end).

flow_contract() ->
    Window = gtkgs:create(window, gtkgs:server(), []),
    Flow = gtkgs:create(flow, Window, [{min_children,1},{max_children,4},{spacing,12}]),
    ?assertEqual(flow, gtkgs:read(Flow, type)),
    ?assertMatch({ok, #{native := #{type := flow_box}}}, gtkgs:inspect(Flow)),
    ?assertEqual(4, gtkgs:read(Flow, max_children)),
    ?assertMatch({error,_}, gtkgs:config(Flow, {max_children, 0})),
    Child = gtkgs:create(frame, Flow, []),
    _ = gtkgs:create(button, Child, [{label,"A tile"}]),
    ?assertEqual([Child], gtkgs:read(Flow, children)),
    ok = gtkgs:destroy(Child),
    ?assertEqual([], gtkgs:read(Flow, children)),
    ok = gtkgs:destroy(Window).
field_value(K, Fields) -> gtkgs:read(maps:get(entry, maps:get(K,Fields)), text).
game(Id) -> [G] = [X || X <- maps:get(games,erm_games:snapshot()), maps:get(id,X) =:= Id], G.
click(Ref) -> ok = gtkgs:inject(Ref, click, #{}).
until(F) -> until(F, 200).
until(F, 0) -> ?assert(F());
until(F, N) -> case F() of true -> ok; _ -> timer:sleep(15), until(F,N-1) end.
restore(K, undefined) -> application:unset_env(erm,K);
restore(K, {ok,V}) -> application:set_env(erm,K,V).

ecai_controls(Data) ->
    Id = <<"native">>,
    Option = <<"'/opt/erm/ecai' --steam-hook 999 %command%">>,
    Config = #{mode => compute, available => true, hint => <<"Supported CUDA kernels only.">>},
    Native = #{id => Id, title => <<"Alpha">>, launch => #{backend => native},
               status => ready, ecai => Config},
    Steam = Native#{id := <<"steam">>, title := <<"Bravo">>, launch := #{backend => steam},
                   ecai := #{mode => steam, available => true, hint => <<"One-time setup.">>,
                             steam_option => Option}},
    Pid = spawn(erm_games_ui_fake, games, [self(), [Native, Steam]]),
    true = register(erm_games, Pid),
    try
        {ok, _} = erm_games_ui:show(ecai),
        ok = until(fun() -> maps:get(selected, erm_games_ui:status()) =:= Id end),
        #{widgets := W, cards := [First, Second]} = erm_games_ui:status(),
        Play = maps:get(play, W), Ecai = maps:get(ecai, W),
        Hint = maps:get(ecai_hint, W), Setup = maps:get(steam_setup, W),
        Entry = maps:get(steam_option, W),
        ?assertEqual(true, gtkgs:read(Ecai, focus)),
        ?assertEqual(<<"Launch with ECAI">>, gtkgs:read(Ecai, label)),
        ?assertEqual(true, gtkgs:read(Ecai, enable)),
        ?assertEqual(false, gtkgs:read(Setup, map)),
        click(Ecai),
        From = expect_launch(Id, ecai),
        ?assertEqual(true, maps:get(busy, erm_games_ui:status())),
        ?assertEqual(false, gtkgs:read(Play, enable)),
        ?assertEqual(false, gtkgs:read(maps:get(ecai, First), enable)),
        %% A second event already in the queue must not launch twice.
        whereis(erm_games_ui) ! {gtkgs, games_play, click, undefined, []},
        ?assertEqual(true, maps:get(busy, erm_games_ui:status())),
        Running = Native#{status := running, session => #{mode => ecai}},
        ok = gen_server:call(Pid, {set_games, [Running, Steam]}),
        gen_server:reply(From, {ok, launching}),
        ok = until(fun() -> not maps:get(busy, erm_games_ui:status()) end),
        ok = until(fun() -> binary:match(gtkgs:read(maps:get(status, First), label),
                                         <<"ECAI requested">>) =/= nomatch end),
        ?assertEqual(false, gtkgs:read(Ecai, enable)),
        ?assertEqual(false, gtkgs:read(Play, enable)),
        Missing = Native#{ecai := #{available => false, mode => unavailable,
                                    reason => ecai_runtime_missing, hint => <<"Install the runtime.">>}},
        refresh_games(Pid, [Missing, Steam]),
        ok = until(fun() -> gtkgs:read(Play, enable) =:= true end),
        ?assertEqual(false, gtkgs:read(Ecai, enable)),
        ?assertNotEqual(nomatch, binary:match(gtkgs:read(Hint, label), <<"Install the runtime.">>)),
        click(Play),
        PlayFrom = expect_launch(Id, normal),
        ?assertEqual(true, maps:get(busy, erm_games_ui:status())),
        gen_server:reply(PlayFrom, {ok, launching}),
        ok = until(fun() -> not maps:get(busy, erm_games_ui:status()) end),
        ?assertEqual(true, gtkgs:read(maps:get(ecai, Second), enable)),
        click(maps:get(ecai, Second)),
        ok = until(fun() -> maps:get(selected, erm_games_ui:status()) =:= <<"steam">> end),
        ?assertEqual(false, maps:get(busy, erm_games_ui:status())),
        ?assertEqual(true, gtkgs:read(Setup, map)),
        ?assertEqual(false, gtkgs:read(Entry, editable)),
        ?assertEqual(Option, gtkgs:read(Entry, text)),
        ?assertNotEqual(nomatch, binary:match(gtkgs:read(maps:get(steam_help,W), label),
                                               <<"Steam may launch normally">>)),
        ?assertEqual(true, gtkgs:read(maps:get(copy_option,W), focus)),
        click(maps:get(copy_option,W)),
        ok = until(fun() -> gtkgs:read(maps:get(window,W), clipboard_text) =:= Option end),
        receive {launch_request, _, _, _} -> error(unexpected_steam_launch) after 0 -> ok end,
        click(Ecai),
        CardFrom = expect_launch(<<"steam">>, ecai),
        ?assertEqual(true, maps:get(busy, erm_games_ui:status())),
        gen_server:reply(CardFrom, {error, ecai_launcher_missing}),
        ok = until(fun() -> gtkgs:read(maps:get(log, W), enable) =:= true end),
        click(maps:get(log, W)),
        receive {log_request, <<"steam">>} -> ok after 2000 -> error(missing_log) end,
        ok = until(fun() -> not maps:get(busy, erm_games_ui:status()) end),
        VkOption = <<"'/opt/erm/ecai-vk/erm-ecai-launch' --steam-hook 782330 %command%">>,
        Vulkan = Steam#{ecai := #{mode => steam, driver => ecai_vk, available => true,
                                 steam_option => VkOption, hint => <<"Use ecai-vk.">>}},
        refresh_games(Pid, [Missing, Vulkan]),
        ok = until(fun() -> gtkgs:read(Entry,text) =:= VkOption end),
        ?assertNotEqual(nomatch, binary:match(gtkgs:read(Hint,label), <<"Native Vulkan ICD">>)),
        ?assertEqual(true, gtkgs:read(Ecai,enable)),
        Absent = Steam#{ecai := #{mode => unavailable, available => false,
                                 reason => ecai_icd_missing, hint => <<"Install ecai-vk.">>}},
        refresh_games(Pid, [Missing, Absent]),
        ok = until(fun() -> gtkgs:read(Ecai,enable) =:= false end),
        ?assertEqual(<<>>, gtkgs:read(Entry,text)),
        ?assertEqual(true, gtkgs:read(Play,enable)),
        ?assertNotEqual(nomatch, binary:match(gtkgs:read(Hint,label), <<"Install ecai-vk.">>)),
        NoHook = Steam#{ecai := maps:remove(steam_option, maps:get(ecai, Steam))},
        refresh_games(Pid, [Missing, NoHook]),
        ok = until(fun() -> binary:match(gtkgs:read(Hint,label), <<"Steam app ID">>) =/= nomatch end),
        ok = until(fun() -> gtkgs:read(Ecai, enable) =:= false end),
        ?assertEqual(false, gtkgs:read(Setup, map)),
        ?assertEqual(true, gtkgs:read(Play, enable)),
        ?assertNotEqual(nomatch, binary:match(gtkgs:read(Hint, label), <<"Steam app ID">>)),
        Software = Native#{ecai := Config#{mode := software, hint := <<"Vulkan via CPU.">>}},
        refresh_games(Pid, [Software, Steam]),
        click(maps:get(select, First)),
        ok = until(fun() -> binary:match(gtkgs:read(Hint, label), <<"Vulkan via CPU.">>) =/= nomatch end),
        ?assertEqual(Id, maps:get(selected, erm_games_ui:status())),
        ?assertEqual(nomatch, binary:match(gtkgs:read(Hint, label), <<"CUDA">>)),
        ?assertEqual(false, gtkgs:read(Setup, map)),
        ?assertEqual(<<>>, gtkgs:read(Entry, text)),
        ?assertEqual(true, gtkgs:read(Ecai, enable)),
        ?assertEqual(true, gtkgs:read(Play, enable)),
        click(maps:get(ecai, First)),
        SoftwareFrom = expect_launch(Id, ecai),
        gen_server:reply(SoftwareFrom, {ok, launching}),
        ok = until(fun() -> not maps:get(busy, erm_games_ui:status()) end),
        %% Normal opens keep the default selection. The dedicated action
        %% prefers an eligible game only when opening a fresh library.
        ok = erm_games_ui:close(),
        Blocked = Missing#{id := <<"beamng">>, title := <<"Blocked">>},
        ok = gen_server:call(Pid, {set_games, [Blocked, Native]}),
        {ok, _} = erm_games_ui:show(),
        ok = until(fun() -> maps:get(selected, erm_games_ui:status()) =:= <<"beamng">> end),
        ok = erm_games_ui:show(ecai),
        ?assertEqual(<<"beamng">>, maps:get(selected, erm_games_ui:status())),
        ok = erm_games_ui:close(),
        {ok, _} = erm_games_ui:show(ecai),
        ok = until(fun() -> maps:get(selected, erm_games_ui:status()) =:= Id end),
        graphics_controls(Data),
        doom_controls(Data, Pid, Vulkan, Native),
        receive {launch_request, _, _, _} -> error(duplicate_launch) after 0 -> ok end
    after
        try erm_games_ui:close() catch _:_ -> ok end,
        unregister(erm_games), exit(Pid, kill)
    end.

graphics_controls(Data) ->
    #{widgets := #{renderer := Renderer, bench_small := Small, bench_hd := HD,
                   benchmark := Result, report := Report}, cards := [Card|_]} = erm_games_ui:status(),
    Has = fun(Ref, Needle) -> binary:match(gtkgs:read(Ref, label), Needle) =/= nomatch end,
    ok = until(fun() -> Has(Result, <<"Install">>) end),
    ?assertEqual(false, gtkgs:read(Small, enable)),
    Dir = filename:join([Data,"erm","games","ecai-vk"]),
    File = fun(Name) -> filename:join(Dir, Name) end,
    Helper = File("erm-graphics"),
    ok = filelib:ensure_dir(Helper),
    Write = fun(Name, Device, Summary, Busy, Path) ->
        ok = file:write_file(File(Name), jsx:encode(#{renderer => Device, benchmark => Summary,
                                                     running => Busy, report => Path}))
    end,
    Native = <<"Native ECAI">>, Fallback = <<"Fallback to RTX 3090">>,
    Write("state", Native, <<"Ready">>, false, <<>>),
    Write("running", Fallback, <<"Pass 1 of 4">>, true, <<>>),
    ok = file:write_file(Helper,
        <<"#!/bin/sh\nset -eu\ncd \"$(dirname \"$0\")\"\n"
          "if [ \"$1\" = start ]; then\n"
          "  echo \"$*\" >> calls\n"
          "  cp running state\n"
          "  sleep 0.25\n"
          "fi\ncat state\n">>),
    ok = file:change_mode(Helper, 8#700),
    ok = until(fun() -> Has(Renderer, Native) andalso gtkgs:read(Small, enable) end),
    ?assert(Has(Renderer, <<"DOOM Eternal">>)),
    click(Small),
    ok = until(fun() -> Has(Result, <<"Starting">>) end),
    %% Ignore a queued second click while the helper is still starting.
    whereis(erm_games_ui) ! {gtkgs, games_bench_hd, click, undefined, []},
    ?assertEqual(false, maps:get(busy, erm_games_ui:status())),
    ?assertEqual(false, gtkgs:read(HD, enable)),
    ok = until(fun() -> Has(Result, <<"Pass 1">>) andalso Has(Renderer, Fallback) end),
    ?assertEqual(false, gtkgs:read(Small, enable)),
    Path = <<"/tmp/a result/comparison.json">>,
    Write("state", <<"No recent presents">>, <<"Paired 256x128">>, false, Path),
    ok = until(fun() -> Has(Result, <<"Paired">>) andalso gtkgs:read(HD, enable)
                      andalso gtkgs:read(Report, map) end),
    ?assertEqual(Path, gtkgs:read(Report, text)),
    ?assertEqual(false, gtkgs:read(Report, editable)),
    ?assertNot(Has(Renderer, Fallback)),
    ?assertEqual(Card, hd(maps:get(cards, erm_games_ui:status()))),
    click(HD),
    ok = until(fun() -> Has(Result, <<"Pass 1">>) andalso Has(Renderer, Fallback) end),
    ?assertEqual(false, gtkgs:read(Report, map)),
    ?assertEqual({ok, <<"start 256x128\nstart 1280x720\n">>}, file:read_file(File("calls"))),
    ok = file:write_file(File("state"), <<"bad JSON">>),
    ok = until(fun() -> Has(Renderer, <<"Unknown">>) andalso Has(Result, <<"Invalid">>) end),
    ?assertNot(Has(Renderer, Fallback)),
    ?assertEqual(false, gtkgs:read(HD, enable)).

refresh_games(Pid, Games) ->
    ok = gen_server:call(Pid, {set_games, Games}),
    whereis(erm_games_ui) ! poll.

expect_launch(Id, Mode) ->
    receive
        {launch_request, From, Actual, Kind} ->
            ?assertEqual({Id, Mode}, {Actual, Kind}), From
    after 2000 -> error({missing_launch, Id, Mode})
    end.

presentation_deltas_test() ->
    K = binary:copy(<<"a">>,64),
    A = [K,1000000000,[100,3,4,5,6,7]],
    ?assertEqual(<<"60.0 FPS">>,erm_games_benchmark:fps(A,[K,2000000000,[160,4,5,6,7,8]])),
    ?assertEqual(<<"120.0 FPS">>,erm_games_benchmark:fps([K,1,[1]],[K,500000001,[61]])),
    lists:foreach(fun(B) -> ?assertEqual(<<>>,erm_games_benchmark:fps(A,B)) end,
        [null,A,[K,2000000000,[90,4,5,6,7,8]],[K,2000000000,[160,3,5,6,7,8]],
         [K,8000000000,[160,4,5,6,7,8]],[<<"different">>,2000000000,[160,4,5,6,7,8]]]).

doom_controls(Data, Pid, Vulkan, Other) ->
    Id = <<"steam-782330">>,
    G = Vulkan#{id := Id, title := <<"DOOM Eternal">>,
                launch := #{backend => steam, app_id => "782330"}},
    Fixture = filename:join(Data,"test controller.py"),
    %% A real Python port with literal argv, a prompt, cancellation and
    %% terminal result. No test starts a game or touches the user's runtime.
    ok = file:write_file(Fixture,
        <<"import sys,json\n"
          "if '--snapshot' in sys.argv:\n"
          " print(json.dumps(dict(renderer='Idle',running=False,report='',benchmark='Ready')))\n"
          " sys.exit(0)\n"
          "assert sys.argv[1:3]==['--ui','--option'] and '--steam-hook 782330' in sys.argv[3]\n"
          "def view(phase,**kw):\n"
          " d=dict(phase=phase,prompt=0,status='Check',renderer='Checking',action='',fps='',verified=False,report='',comparison='')\n"
          " d.update(kw)\n"
          " print(json.dumps(d),flush=True)\n"
          "view('setup',action='Launch ECAI',prompt=1)\n"
          "reply=input()\n"
          "if reply=='cancel':\n"
          " view('cancelled',status='Stopped')\n"
          " sys.exit(2)\n"
          "assert reply=='ready 1'\n"
          "view('ready',prompt=2,action='Start capture',verified=True,renderer='Verified ECAI',fps='41.3 FPS')\n"
          "assert input()=='ready 2'\n"
          "view('done',comparison='ECAI 41.30 | RTX 3090 100.00',report='/tmp/example/report.json')\n">>),
    Old = application:get_env(erm,games_benchmark_fixture),
    application:set_env(erm,games_benchmark_fixture,Fixture),
    try
        refresh_games(Pid,[G,Other]),
        ok = until(fun() -> lists:member(Id,maps:get(visible_ids,erm_games_ui:status())) end),
        #{widgets := #{window := Window, doom := D, renderer := R, bench_hd := HD}, cards := Cards} = erm_games_ui:status(),
        [Card] = [C || C <- Cards, maps:get(id,C)=:=Id],
        [undefined] = [maps:get(compare,C) || C <- Cards, maps:get(id,C)=/=Id],
        Compare = maps:get(compare,Card), Next = maps:get(next,D), Stop = maps:get(stop,D),
        ?assertEqual(<<"Benchmark against RTX 3090">>,gtkgs:read(Compare,label)),
        ok = until(fun() -> gtkgs:read(Compare,enable) end),
        refresh_games(Pid,[G#{launch := #{backend => steam, app_id => "1"}},Other]),
        ok = until(fun() -> not gtkgs:read(Compare,enable) end),
        whereis(erm_games_ui) ! {gtkgs,Compare,click,{doom_compare,Id},[]},
        ?assertNot(maps:get(comparing,erm_games_ui:status())),
        refresh_games(Pid,[G,Other]),
        ok = until(fun() -> gtkgs:read(Compare,enable) end),
        click(Compare),
        ok = until(fun() -> gtkgs:read(Next,enable) end),
        ?assertEqual(Id,maps:get(selected,erm_games_ui:status())),
        ?assert(gtkgs:read(maps:get(panel,D),map)),
        ?assertNot(gtkgs:read(HD,enable)),
        click(maps:get(copy,D)),
        Expected = maps:get(steam_option,maps:get(ecai,G)),
        ok = until(fun() -> gtkgs:read(Window,clipboard_text) =:= Expected end),
        ?assertNot(gtkgs:read(Compare,enable)),
        ?assertNot(gtkgs:read(maps:get(play,Card),enable)),
        whereis(erm_games_ui) ! {gtkgs,Compare,click,{doom_compare,Id},[]},
        whereis(erm_games_ui) ! {gtkgs,games_play,click,undefined,[]},
        click(Stop),
        ok = until(fun() -> gtkgs:read(Compare,enable) end),
        ?assertEqual(<<"Stopped">>,gtkgs:read(maps:get(status,D),label)),
        click(Compare),
        ok = until(fun() -> gtkgs:read(Next,enable) end),
        click(Next),
        ok = until(fun() -> gtkgs:read(Next,label) =:= <<"Start capture">> end),
        ?assertNotEqual(nomatch,binary:match(gtkgs:read(R,label),<<"41.3 FPS">>)),
        ?assertNotEqual(nomatch,binary:match(gtkgs:read(maps:get(live,D),label),<<"Verified ECAI">>)),
        refresh_games(Pid,[Other]),
        ok = until(fun() -> not lists:member(Id,maps:get(visible_ids,erm_games_ui:status())) end),
        ?assert(gtkgs:read(maps:get(panel,D),map)),
        refresh_games(Pid,[G,Other]),
        ok = until(fun() -> lists:member(Id,maps:get(visible_ids,erm_games_ui:status())) end),
        click(Next),
        ok = until(fun() -> not maps:get(comparing,erm_games_ui:status()) end),
        ?assertEqual(<<"ECAI 41.30 | RTX 3090 100.00">>,gtkgs:read(maps:get(comparison,D),label)),
        ?assertEqual(<<"/tmp/example/report.json">>,gtkgs:read(maps:get(report,D),text)),
        ?assertNot(gtkgs:read(maps:get(report,D),editable)),
        ok = until(fun() -> gtkgs:read(HD,enable) end)
    after
        restore(games_benchmark_fixture,Old)
    end.
