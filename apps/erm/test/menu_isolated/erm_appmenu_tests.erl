-module(erm_appmenu_tests).
-include_lib("eunit/include/eunit.hrl").

bundled_apps_test() ->
    with_dirs(bundled, fun(User, _, _) ->
        ?assertNot(lists:member(<<"ERM Lens">>, labels())),
        ok = file:make_dir(User),
        ok = file:make_symlink("/bin/true", filename:join(User, "erm")),
        {ok, Rows} = erm_appmenu:items(),
        Model = erm_menu_model:new(Rows, 8, true),
        lists:foreach(fun({Name, _}) -> check_app(Name, Model, Rows) end,
                      erm_cli_apps:list()),
        [?assertEqual("erm-robotics.desktop", selected(Model, Q)) ||
            Q <- [<<"Apitor">>, <<"Junior">>, <<"ECAI Robotics">>]],
        ?assertEqual("erm-lens.desktop", selected(Model, <<"shorts">>)),
        ?assertEqual("erm-dj.desktop", selected(Model, <<"ECDJ">>)),
        ?assertEqual("erm-player.desktop", selected(Model, <<"MPV">>)),
        write(User, "erm-lens", "[Desktop Entry]\nHidden=true\n"),
        app(User, "erm-chat", "My Chat", ""),
        Updated = labels(),
        ?assertNot(lists:member(<<"ERM Lens">>, Updated)),
        ?assertNot(lists:member(<<"ECAI Chat">>, Updated)),
        ?assert(lists:member(<<"My Chat">>, Updated))
    end).

check_app(Name, Model, Rows) ->
    Id = "erm-" ++ Name ++ ".desktop",
    Paths = [P || #{value := {desktop, P, _}} <- Rows, filename:basename(P) =:= Id],
    ?assertMatch([_], Paths),
    Query = list_to_binary("erm " ++ Name),
    ?assertEqual(Id, selected(Model, Query)),
    {ok, Data} = file:read_file(hd(Paths)),
    Lines = binary:split(Data, <<"\n">>, [global]),
    ?assert(lists:member(<<"Exec=", Query/binary>>, Lines)),
    ?assert(lists:member(<<"TryExec=erm">>, Lines)).

selected(Model, Text) ->
    {ok, {desktop, Path, _}} = erm_menu_model:selection(erm_menu_model:query(Model, Text)),
    filename:basename(Path).

robotics_upgrade_test() ->
    with_dirs(fun(User, First, _) ->
        app(User, "ecai-junior-robotics", "Old shortcut", ""),
        ?assertEqual([<<"Old shortcut">>], labels()),
        app(First, "erm-robotics", "ECAI Robotics Lab", ""),
        ?assertEqual([<<"ECAI Robotics Lab">>], labels()),
        write(User, "erm-robotics", "[Desktop Entry]\nHidden=true\n"),
        ?assertEqual([<<"Old shortcut">>], labels())
    end).

precedence_test() ->
    with_dirs(fun(User, First, Last) ->
        app(Last, "common", "System", ""),
        app(First, "common", "First", ""),
        app(First, "vendor/tool", "Nested", ""),
        app(User, "vendor-tool", "User", ""),
        app(First, "deleted", "Deleted", ""),
        write(User, "deleted", "[Desktop Entry]\nHidden=true\n"),
        ok = file:make_symlink(User, filename:join([User, "applications", "loop"])),
        ?assertEqual([<<"First">>, <<"User">>], labels())
    end).

visibility_test() ->
    with_dirs(fun(User, _, _) ->
        app(User, "hidden", "Hidden", "NoDisplay=true\n"),
        app(User, "other", "Other", "OnlyShowIn=GNOME;XFCE;\n"),
        app(User, "denied", "Denied", "NotShowIn=KDE;\n"),
        app(User, "missing", "Missing", "TryExec=/nonexistent/erm/no-such-app\n"),
        app(User, "shown", "Shown", "TryExec=/bin/sh\nOnlyShowIn=KDE;\n"),
        app(User, "first", "First", "OnlyShowIn=ERM;\nNotShowIn=KDE;\n"),
        write(User, "link", "[Desktop Entry]\nType=Link\nName=Link\nURL=https://example.org/\n"),
        write(User, "broken", "[Desktop Entry]\nType=Application\nName=Broken\n"),
        write(User, "dbus", "[Desktop Entry]\nType=Application\nName=DBus\nDBusActivatable=true\n"),
        app(User, "invalid", <<255>>, ""),
        ?assertEqual([<<"DBus">>, <<"First">>, <<"Shown">>], labels())
    end).

localization_test() ->
    with_dirs(fun(User, _, _) ->
        app(User, "music", "Base",
            <<"Name[de]=Default\nName[de_AT] = Musik\\sSpieler\r\n"
              "GenericName=Player\nGenericName[de]=Gerät\\nA"/utf8,
              "\nIcon=audio-player\nKeywords=Music;\nKeywords[de]=Jukebox;Klang;\n"
              "[Desktop Action Next]\nName=Next\nExec=other\nIcon=next\n">>),
        {ok, [Row]} = erm_appmenu:items(),
        ?assertMatch(#{label := <<"Musik Spieler">>, icon := <<"audio-player">>}, Row),
        ?assertEqual(<<"Gerät A"/utf8>>, maps:get(detail, Row)),
        ?assertNotEqual(nomatch, binary:match(maps:get(keywords, Row), <<"Jukebox Klang">>))
    end).

launch_test() ->
    with_dirs(fun(User, _, _) ->
        Path = app(User, "A; 'quoted' app", "Same", ""),
        app(User, "B", "Same", ""),
        Gio = filename:join(User, "gio"),
        Log = filename:join(User, "args"),
        ok = file:write_file(Gio, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$XDG_DATA_HOME/args\"\n"),
        ok = file:change_mode(Gio, 8#700),
        {ok, [#{value := A}, #{value := B}]} = erm_appmenu:items(),
        ?assertNotEqual(A, B),
        ?assertNot(filelib:is_file(Log)),
        ?assertEqual(ok, erm_appmenu:activate(A)),
        ?assertEqual({ok, iolist_to_binary(["launch\n", Path, "\n"])}, file:read_file(Log)),
        ok = file:delete(Log),
        ok = file:write_file(Path, "changed"),
        ?assertMatch({error, _}, erm_appmenu:activate(A)),
        ?assertMatch({error, _}, erm_appmenu:activate(<<"Same">>)),
        ?assertNot(filelib:is_file(Log)),
        ok = file:delete(Gio),
        ?assertMatch({error, _}, erm_appmenu:activate(B))
    end).

labels() ->
    {ok, Rows} = erm_appmenu:items(),
    [Name || #{label := Name} <- Rows].

app(Dir, Id, Name, Extra) ->
    write(Dir, Id, ["[Desktop Entry]\nType=Application\nName=", Name, "\nExec=/bin/true %U\n", Extra]).

write(Dir, Id, Data) ->
    Path = filename:join([Dir, "applications", Id ++ ".desktop"]),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, Data),
    Path.

with_dirs(Fun) -> with_dirs(empty, Fun).

with_dirs(Bundle, Fun) ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"), "erm-appmenu-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok = file:make_dir(Root),
    [User, First, Last] = [filename:join(Root, Name) || Name <- ["user", "first", "last"]],
    Env = [{"PATH", User}, {"XDG_DATA_HOME", User}, {"XDG_DATA_DIRS", First ++ ":relative:" ++ Last},
           {"XDG_CURRENT_DESKTOP", "ERM:KDE"}, {"LC_ALL", "de_AT.UTF-8@euro"}],
    Old = [{Key, os:getenv(Key)} || {Key, _} <- Env],
    try
        lists:foreach(fun({K, V}) -> true = os:putenv(K, V) end, Env),
        %% Rebar exposes the real priv/applications even with a private PATH.
        %% Absolute TryExec entries can then depend on software on the host.
        App = filename:join(Root, "erm-0.1.0"),
        Ebin = filename:join(App, "ebin"),
        ok = filelib:ensure_path(Ebin),
        case Bundle of
            empty -> ok;
            bundled ->
                Priv = filename:absname(filename:join([filename:dirname(?FILE), "..", "..", "priv"])),
                ok = file:make_symlink(Priv, filename:join(App, "priv"))
        end,
        true = code:add_patha(Ebin),
        try Fun(User, First, Last)
        after true = code:del_path(Ebin) end
    after
        lists:foreach(fun({K, false}) -> os:unsetenv(K); ({K, V}) -> os:putenv(K, V) end, Old),
        file:del_dir_r(Root)
    end.
