-module(erm_games_discovery_tests).
-include_lib("eunit/include/eunit.hrl").

catalog_integrity_test() ->
    Profiles = erm_games_catalog:all(),
    ?assert(length(Profiles) >= 20),
    Ids = [maps:get(id, P) || P <- Profiles],
    ?assertEqual(length(Ids), length(lists:usort(Ids))),
    ?assertMatch({ok, #{id := <<"beamng">>, steam_appid := "284160"}},
        erm_games_catalog:by_steam_id(<<"284160">>)),
    ?assertMatch({ok, #{id := <<"sandstorm">>}}, erm_games_catalog:by_title("INSURGENCY SANDSTORM")),
    ?assertMatch({ok, #{id := <<"baldurs-gate-3">>}}, erm_games_catalog:by_title("Baldur's Gate 3")),
    ?assertEqual({error, not_found}, erm_games_catalog:by_steam_id(<<>>)),
    ?assertEqual({error, not_found}, erm_games_catalog:by_title(<<255>>)).

vdf_nested_and_escaping_test() ->
    Bytes = <<"// comment before the root\n\"LibraryFolders\" {\n"
        "  \"0\" { \"path\" \"/home/test/Steam\" \"apps\" { \"284160\" \"42\" } }\n"
        "  \"1\" { \"path\" \"/media/SSD \\\"Blue\\\"\\\\Games\" }\n"
        "  // ignored entry\n \"TimeNextStatsReport\" \"123\"\n} // trailing comment">>,
    ?assertMatch({ok, #{<<"LibraryFolders">> := _}}, erm_games_discovery:parse_vdf(Bytes)),
    ?assertEqual({ok, ["/home/test/Steam", "/media/SSD \"Blue\"\\Games"]},
        erm_games_discovery:steam_library_paths(Bytes)),
    ?assertEqual({ok, ["/mnt/Library One", "/mnt/Library Two"]},
        erm_games_discovery:steam_library_paths(
            <<"\"libraryfolders\" { \"0\" \"/mnt/Library One\" \"1\" \"/mnt/Library Two\" }">>)).

vdf_limits_and_malformed_test() ->
    ?assertMatch({error, _}, erm_games_discovery:parse_vdf(<<"\"a\" { \"b\" \"c\"">>)),
    ?assertMatch({error, _}, erm_games_discovery:parse_vdf(<<"\"a\" \"unterminated">>)),
    ?assertMatch({error, _}, erm_games_discovery:parse_vdf(<<"\"a\" \"b\" }">>)),
    ?assertMatch({error, _}, erm_games_discovery:parse_vdf(<<"\"a\"", 0, "\"b\"">>)),
    Deep = iolist_to_binary([lists:duplicate(18, <<"\"x\" {">>), lists:duplicate(18, <<"}">>)]),
    ?assertEqual({error, vdf_nesting_too_deep}, erm_games_discovery:parse_vdf(Deep)),
    ?assertMatch({error, _}, erm_games_discovery:parse_vdf(binary:copy(<<32>>, 4194305))),
    ?assertEqual({ok, []}, erm_games_discovery:steam_library_paths(
        <<"\"libraryfolders\" { \"0\" { \"path\" \"relative/path\" } }">>)).

steam_manifest_validation_test() ->
    ?assertMatch({ok, #{app_id := "581320", installed := true, install_dir := "Sandstorm"}},
        erm_games_discovery:parse_steam_manifest(manifest("581320", "Insurgency: Sandstorm", "Sandstorm", "4"))),
    ?assertMatch({ok, #{installed := false}}, erm_games_discovery:parse_steam_manifest(
        manifest("581320", "Insurgency: Sandstorm", "Sandstorm", "1026"))),
    [?assertEqual({error, invalid_steam_manifest}, erm_games_discovery:parse_steam_manifest(
        manifest("581320", "Sandstorm", Dir, "4"))) || Dir <- ["..", ".", "../outside", "/absolute", "a\\b"]],
    ?assertEqual({error, invalid_steam_manifest}, erm_games_discovery:parse_steam_manifest(
        manifest("--bad", "Sandstorm", "Sandstorm", "4"))).

secondary_steam_library_and_native_preference_test() ->
    with_fixture(fun(Home, O) ->
        Primary = path(Home, "Steam"),
        Secondary = path(Home, "SSD with spaces/Steam Library"),
        write(path(Primary, "steamapps/libraryfolders.vdf"),
            iolist_to_binary(["\"libraryfolders\" { \"1\" { \"path\" ", q(Secondary), " } }"])),
        steam_install(Secondary, "284160", "BeamNG.drive", "BeamNG.drive", "4"),
        BeamRoot = path(Secondary, "steamapps/common/BeamNG.drive"),
        Exe = path(BeamRoot, "BinLinux/BeamNG.drive.x64"),
        executable(Exe),
        steam_install(Secondary, "427520", "Factorio", "Factorio", "4"),
        executable(path(Secondary, "steamapps/common/Factorio/bin/x64/factorio")),
        steam_install(Secondary, "999123", "An Installed Indie", "Installed Indie", "4"),
        steam_install(Secondary, "730", "Counter-Strike 2", "Counter-Strike 2", "1026"),
        Client = path(Home, "clients/steam"), executable(Client),
        Result = erm_games_discovery:scan(O#{steam_roots => [Primary], runner_paths => #{steam => Client}}),
        Installs = maps:get(installs, Result),
        ?assertMatch([#{backend := native, executable := Exe, cwd := BeamRoot, args := ["-nosteam"]},
                      #{backend := steam, app_id := "284160", runner := Client}], maps:get(<<"beamng">>, Installs)),
        %% The Steam Factorio build is left with its client; only standalone
        %% directory discovery offers automatic direct native launch.
        ?assertMatch([#{backend := steam}], maps:get(<<"factorio">>, Installs)),
        ?assertNot(maps:is_key(<<"cs2">>, Installs)),
        ?assertMatch([#{id := <<"steam-999123">>, title := <<"An Installed Indie">>}], maps:get(extras, Result)),
        ?assertEqual([], maps:get(warnings, Result))
    end).

partial_scan_and_missing_installs_test() ->
    with_fixture(fun(Home, O) ->
        Steam = path(Home, "Steam"),
        steam_install(Steam, "581320", "Insurgency: Sandstorm", "Sandstorm", "4"),
        write(path(Steam, "steamapps/appmanifest_284160.acf"),
            manifest("284160", "BeamNG.drive", "Missing", "4")),
        write(path(Steam, "steamapps/appmanifest_730.acf"), <<"invalid broken {">>),
        write(path(Steam, "steamapps/appmanifest_440.acf"),
            manifest("570", "Dota 2", "Sandstorm", "4")),
        Result = erm_games_discovery:scan(O#{steam_roots => [Steam]}),
        ?assertEqual([<<"sandstorm">>], lists:sort(maps:keys(maps:get(installs, Result)))),
        ?assertEqual(2, length(maps:get(warnings, Result)))
    end).

standalone_native_and_permission_test() ->
    with_fixture(fun(Home, O) ->
        Games = path(Home, "Games"),
        Factorio = path(Games, "factorio"),
        executable(path(Factorio, "bin/x64/factorio")),
        write(path(Games, "BeamNG.drive/BinLinux/BeamNG.drive.x64"), <<"not executable">>),
        Result = erm_games_discovery:scan(O#{game_dirs => [Games]}),
        ?assertMatch([#{backend := native, cwd := Factorio}], maps:get(<<"factorio">>, maps:get(installs, Result))),
        ?assertNot(maps:is_key(<<"beamng">>, maps:get(installs, Result))),
        Direct = erm_games_discovery:scan(O#{game_dirs => [Factorio]}),
        ?assert(maps:is_key(<<"factorio">>, maps:get(installs, Direct))),
        ?assertEqual(#{}, maps:get(installs, erm_games_discovery:scan(O)))
    end).

store_metadata_validation_test() ->
    Bytes = jsx:encode(#{<<"OpaqueEpicId">> => #{<<"app_name">> => <<"OpaqueEpicId">>,
        <<"title">> => <<"Insurgency: Sandstorm">>, <<"install_path">> => <<"/tmp/Games/Sandstorm">>},
        <<"BadId">> => #{<<"app_name">> => <<"WrongId">>, <<"install_path">> => <<"/tmp/a">>},
        <<"Dlc">> => #{<<"is_dlc">> => true, <<"install_path">> => <<"/tmp/a">>}}),
    ?assertEqual({ok, [#{app_id => "OpaqueEpicId", title => <<"Insurgency: Sandstorm">>,
        install_path => "/tmp/Games/Sandstorm"}]}, erm_games_discovery:parse_installed(legendary, Bytes)),
    ?assertEqual({ok, []}, erm_games_discovery:parse_installed(gog,
        <<"{\"installed\":[{\"appName\":\"--option\",\"install_path\":\"/tmp/game\"}]}">>)),
    ?assertMatch({error, _}, erm_games_discovery:parse_installed(legendary, <<"not json">>)),
    Deep = iolist_to_binary([lists:duplicate(65, "["), "0", lists:duplicate(65, "]")]),
    ?assertMatch({error, _}, erm_games_discovery:parse_installed(legendary, Deep)).

heroic_epic_and_gog_title_join_test() ->
    with_fixture(fun(Home, O) ->
        Heroic = path(Home, ".config/heroic"),
        EpicInstall = path(Home, "Games/Sandstorm"),
        GogInstall = path(Home, "Games/Cyberpunk 2077"),
        mkdir(EpicInstall), mkdir(GogInstall),
        write_json(path(Heroic, "legendaryConfig/legendary/installed.json"),
            #{<<"OpaqueEpicApp">> => #{<<"app_name">> => <<"OpaqueEpicApp">>,
                <<"title">> => <<"Insurgency: Sandstorm">>, <<"install_path">> => bin(EpicInstall)}}),
        write_json(path(Heroic, "gog_store/installed.json"), #{<<"installed">> => [
            #{<<"appName">> => <<"1207658924">>, <<"install_path">> => bin(GogInstall)}]}),
        write_json(path(Heroic, "store_cache/gog_library.json"), #{<<"games">> => [
            #{<<"app_name">> => <<"1207658924">>, <<"title">> => <<"Cyberpunk 2077">>}]}),
        Result = erm_games_discovery:scan(O#{heroic_roots => [Heroic]}),
        I = maps:get(installs, Result),
        ?assertMatch([#{backend := heroic, store := legendary, app_id := "OpaqueEpicApp"}], maps:get(<<"sandstorm">>, I)),
        ?assertMatch([#{backend := heroic, store := gog, app_id := "1207658924"}], maps:get(<<"cyberpunk2077">>, I)),
        ?assertEqual([], maps:get(extras, Result)),
        ?assertEqual([], maps:get(warnings, Result))
    end).

legendary_and_unknown_game_test() ->
    with_fixture(fun(Home, O) ->
        Legendary = path(Home, "custom config/legendary"),
        Install = path(Home, "Games/Indie"), mkdir(Install),
        write_json(path(Legendary, "installed.json"),
            #{<<"RealOpaqueId">> => #{<<"title">> => <<"A Different Game">>, <<"install_path">> => bin(Install)},
              <<"RemovedGame">> => #{<<"title">> => <<"Removed Game">>, <<"install_path">> => bin(path(Home, "removed"))}}),
        Result = erm_games_discovery:scan(O#{legendary_roots => [Legendary]}),
        [Extra] = maps:get(extras, Result),
        ?assertEqual(<<"A Different Game">>, maps:get(title, Extra)),
        ?assertMatch(<<"epic-", _/binary>>, maps:get(id, Extra)),
        ?assertMatch([#{backend := legendary, app_id := "RealOpaqueId",
                       env := [{"LEGENDARY_CONFIG_PATH", Legendary}]}],
            maps:get(maps:get(id, Extra), maps:get(installs, Result)))
    end).

flatpak_source_provenance_test() ->
    with_fixture(fun(Home, O) ->
        Steam = path(Home, ".var/app/com.valvesoftware.Steam/.local/share/Steam"),
        steam_install(Steam, "730", "Counter-Strike 2", "Counter-Strike 2", "4"),
        NativeSteam = path(Home, "clients/steam"), executable(NativeSteam),
        Heroic = path(Home, ".var/app/com.heroicgameslauncher.hgl/config/heroic"),
        Install = path(Home, "Games/Sandstorm"), mkdir(Install),
        write_json(path(Heroic, "legendaryConfig/legendary/installed.json"),
            #{<<"OpaqueEpicId">> => #{<<"title">> => <<"Insurgency: Sandstorm">>, <<"install_path">> => bin(Install)}}),
        Result = erm_games_discovery:scan(O#{steam_roots => [Steam], heroic_roots => [Heroic],
            runner_paths => #{steam => NativeSteam}}),
        I = maps:get(installs, Result),
        ?assertMatch([#{flatpak_id := "com.valvesoftware.Steam"}], maps:get(<<"cs2">>, I)),
        ?assertMatch([#{flatpak_id := "com.heroicgameslauncher.hgl"}], maps:get(<<"sandstorm">>, I)),
        [SteamLaunch] = maps:get(<<"cs2">>, I),
        ?assertNotEqual(NativeSteam, maps:get(runner, SteamLaunch, undefined))
    end).

with_fixture(Fun) ->
    Home = filename:join("/tmp", "erm-games-discovery-" ++ integer_to_list(erlang:unique_integer([positive, monotonic]))),
    mkdir(Home),
    O = #{home => Home, game_dirs => [], steam_roots => [], legendary_roots => [], heroic_roots => [],
        runner_paths => #{steam => false, heroic => false, legendary => false, lutris => false, umu => false, wine => false}},
    try Fun(Home, O) after file:del_dir_r(Home) end.

path(A, B) -> filename:join(A, B).
bin(Text) -> unicode:characters_to_binary(Text).
mkdir(Dir) -> ok = filelib:ensure_dir(filename:join(Dir, ".fixture")), ok.
write(Path, Bytes) -> ok = filelib:ensure_dir(Path), ok = file:write_file(Path, Bytes).
write_json(Path, Data) -> write(Path, jsx:encode(Data)).
executable(Path) -> write(Path, <<"#!/bin/sh\nexit 0\n">>), ok = file:change_mode(Path, 8#755).
steam_install(Root, App, Title, Dir, Flags) ->
    mkdir(path(Root, "steamapps/common/" ++ Dir)),
    write(path(Root, "steamapps/appmanifest_" ++ App ++ ".acf"), manifest(App, Title, Dir, Flags)).
manifest(App, Title, Dir, Flags) ->
    iolist_to_binary(["\"AppState\" { \"appid\" ", q(App), " \"name\" ", q(Title),
        " \"installdir\" ", q(Dir), " \"StateFlags\" ", q(Flags), " }"]).
q(Text) ->
    ["\"", [case C of $\\ -> "\\\\"; $" -> "\\\""; _ -> [C] end || C <- Text], "\""].
