%% Launcher and XDG coverage for Games. Keep independent of the general
%% catalogue and menu suites, whose fixtures and test lists evolve separately.
-module(erm_games_actions_tests).
-include_lib("eunit/include/eunit.hrl").

native_actions_test() ->
    isolated(fun(Home) ->
        alias(Home, "erm-games", "Games alias"),
        alias(Home, "erm-games-ecai", "Action alias"),
        %% A broken fixture must not allow the alias checks to pass vacuously.
        {ok, Installed} = erm_appmenu:items(),
        Names = [L || #{label := L} <- Installed],
        ?assert(lists:member(<<"Games alias">>, Names)),
        ?assert(lists:member(<<"Action alias">>, Names)),
        lists:foreach(fun(Mode) ->
            Rows = erm_launcher_catalog:items(Mode, []),
            [Game] = [R || #{id := <<"games">>} = R <- Rows],
            [Action] = [R || #{id := <<"games-ecai">>} = R <- Rows],
            ?assertEqual({native, "games"}, maps:get(target, Game)),
            ?assertEqual({native, "games-ecai"}, maps:get(target, Action)),
            Labels = [L || #{label := L} <- Rows],
            ?assertNot(lists:member(<<"Games alias">>, Labels)),
            ?assertNot(lists:member(<<"Action alias">>, Labels)),
            Match = fun(Query, Row) ->
                Keys = string:casefold(maps:get(keywords, Row)),
                erm_launcher:matches(simple, Query, Keys, Row)
            end,
            ?assert(Match(<<>>, Game)),
            ?assertNot(Match(<<>>, Action)),
            ?assert(Match(<<"launch with ecai">>, Action)),
            ?assert(Match(<<"games ecai">>, Action)),
            ?assertNot(Match(<<"games ecai">>, Game))
        end, [desktop, launcher])
    end).

bundled_action_test() ->
    isolated(fun(Home) ->
        %% Expose the real candidate's priv/applications with only a stub
        %% TryExec on PATH. Neither the desktop nor Steam is started.
        App = filename:join(Home, "erm-0.1.0"),
        Ebin = filename:join(App, "ebin"),
        ok = filelib:ensure_path(Ebin),
        Priv = filename:absname(filename:join([filename:dirname(?FILE), "..", "priv"])),
        ok = file:make_symlink(Priv, filename:join(App, "priv")),
        ok = file:make_symlink("/bin/true", filename:join(Home, "erm")),
        true = code:add_patha(Ebin),
        try
            {ok, Rows} = erm_appmenu:items(),
            [#{label := <<"ERM Games">>, value := {desktop, Games, _}}] =
                [R || #{desktop_id := <<"erm-games">>} = R <- Rows],
            {ok, Descriptor} = file:read_file(Games),
            ?assertEqual(file:read_file(filename:join([Priv, "applications", "erm-games.desktop"])),
                         {ok, Descriptor}),
            ?assertNotEqual(nomatch, binary:match(Descriptor, <<"Actions=LaunchECAI;">>)),
            ?assertNotEqual(nomatch, binary:match(Descriptor,
                <<"[Desktop Action LaunchECAI]\nName=Launch with ECAI\nExec=erm games-ecai\n">>)),
            Model = erm_menu_model:new(Rows, 8, true),
            {ok, {desktop, Selected, _}} =
                erm_menu_model:selection(erm_menu_model:query(Model, <<"games ecai">>)),
            ?assertEqual("erm-games.desktop", filename:basename(Selected)),
            ?assertEqual(Games, Selected)
        after
            true = code:del_path(Ebin)
        end
    end).

alias(Home, Id, Name) ->
    File = filename:join([Home, "applications", Id ++ ".desktop"]),
    ok = file:write_file(File, ["[Desktop Entry]\nType=Application\nName=", Name,
                                "\nIcon=applications-games\nExec=/bin/true\n"]).

isolated(Fun) ->
    Suffix = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(10))),
    Home = filename:absname(filename:join(os:getenv("TMPDIR", "/tmp"), "erm-game-actions-" ++ Suffix)),
    ok = file:make_dir(Home),
    Vars = [{"XDG_DATA_HOME", Home}, {"XDG_DATA_DIRS", filename:join(Home, "empty")},
            {"XDG_CURRENT_DESKTOP", "ERM:KDE"}, {"PATH", Home}, {"LC_ALL", "C"},
            {"ERM_LAYOUT_PROFILE", "desktop"}],
    Old = [{K, os:getenv(K)} || {K, _} <- Vars],
    try
        ok = file:make_dir(filename:join(Home, "applications")),
        [true = os:putenv(K, V) || {K, V} <- Vars],
        Fun(Home)
    after
        lists:foreach(fun
            ({K, false}) -> os:unsetenv(K);
            ({K, V}) -> os:putenv(K, V)
        end, Old),
        ok = file:del_dir_r(Home)
    end.
