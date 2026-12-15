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
    Root = filename:join("/tmp", "erm-games-ui-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Root, "placeholder")),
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
        ?assertEqual([], gtkgs:stylesheets())
    after
        catch erm_games_ui:close(), catch erm_games:stop(),
        exit(Sup, shutdown),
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
