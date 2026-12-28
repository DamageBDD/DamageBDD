%% Curated launch profiles, not a compatibility certification. Store clients
%% remain responsible for licences, updates, authentication and anti-cheat.
-module(erm_games_catalog).

-export([all/0, get/1, by_steam_id/1, by_title/1]).

-spec all() -> [map()].
all() ->
    [
        (profile(<<"beamng">>, <<"BeamNG.drive">>, <<"Driving / simulation">>,
            "#f8b768", "284160",
            <<"Open-world driving with soft-body vehicle physics.">>,
            <<"A detected native Linux binary can launch directly with -nosteam. Install and update the game through your licensed source.">>))#{
            install_dirs => ["BeamNG.drive", "BeamNG", "beamng"],
            native_candidates => ["BinLinux/BeamNG.drive.x64"],
            native_args => ["-nosteam"],
            native_from_steam => true,
            aliases => [<<"BeamNG Drive">>]},
        %% Keep the previous auto-discovered ID so favourites and overrides survive.
        profile(<<"steam-782330">>, <<"DOOM Eternal">>, <<"Action / shooter">>,
            "#e9826e", "782330", <<"Fast-paced first-person combat.">>,
            <<"Launch with ECAI requests the experimental ECAI Vulkan driver through native Steam and Proton. Replace the previous hook with the ecai-vk option.">>),
        (profile(<<"sandstorm">>, <<"Insurgency: Sandstorm">>, <<"Tactical shooter">>,
            "#d9bd88", "581320",
            <<"Close-quarters tactical combat and cooperative operations.">>,
            <<"Steam or an installed Epic copy can be launched through its client. Epic/Heroic protected multiplayer compatibility is unverified; an Epic licence is separate from a Steam licence.">>))#{
            aliases => [<<"Insurgency Sandstorm">>]},
        profile(<<"cs2">>, <<"Counter-Strike 2">>, <<"Competitive shooter">>,
            "#edb566", "730", <<"Precision, economy and teamwork in round-based matches.">>,
            <<"Uses Steam authentication and its native Linux runtime. A launcher profile does not remove VAC or account requirements.">>),
        profile(<<"dota2">>, <<"Dota 2">>, <<"Strategy / MOBA">>,
            "#e48179", "570", <<"Five-player teams, deep strategy and a changing battlefield.">>,
            <<"Launch through Steam for account services and the native Linux build.">>),
        profile(<<"tf2">>, <<"Team Fortress 2">>, <<"Team shooter">>,
            "#dfa076", "440", <<"Class-based multiplayer with a distinctive cast of mercenaries.">>,
            <<"Launch through Steam. Multiplayer authentication and VAC remain managed by the game.">>),
        profile(<<"cyberpunk2077">>, <<"Cyberpunk 2077">>, <<"Open-world RPG">>,
            "#d3e86c", "1091500", <<"Build your own path through Night City.">>,
            <<"Use Steam's compatibility tool or an installed Heroic/GOG/Epic copy. A standalone Windows copy can use a configured UMU or Wine prefix.">>),
        (profile(<<"baldurs-gate-3">>, <<"Baldur's Gate 3">>, <<"Role-playing">>,
            "#cca2ea", "1086940", <<"A party-based adventure shaped by choices, dice and discovery.">>,
            <<"Use Steam or an installed GOG/Heroic copy. Configure a separate Windows compatibility prefix for a direct executable.">>))#{
            aliases => [<<"Baldurs Gate 3">>]},
        profile(<<"elden-ring">>, <<"ELDEN RING">>, <<"Action RPG">>,
            "#d5c58e", "1245620", <<"Explore the Lands Between and build your own combat style.">>,
            <<"Use the store client's configured compatibility tool. Online play depends on the current game and Easy Anti-Cheat configuration.">>),
        (profile(<<"no-mans-sky">>, <<"No Man's Sky">>, <<"Space exploration">>,
            "#86d8d9", "275850", <<"Travel, build and survive across a procedural galaxy.">>,
            <<"Use Steam or an installed GOG/Heroic copy. Store entitlement and multiplayer services remain separate from ERM.">>))#{
            aliases => [<<"No Mans Sky">>]},
        profile(<<"stardew-valley">>, <<"Stardew Valley">>, <<"Farming / life sim">>,
            "#a9d886", "413150", <<"Restore a farm, meet your neighbours and explore the valley.">>,
            <<"Steam and installed Heroic/GOG copies are discoverable. You can also add the Linux executable from a standalone licensed copy.">>),
        profile(<<"terraria">>, <<"Terraria">>, <<"Sandbox / adventure">>,
            "#8ed1a2", "105600", <<"Dig, craft, build and fight in a living two-dimensional world.">>,
            <<"Use the installed Steam or GOG/Heroic copy, or configure your standalone Linux launcher.">>),
        (profile(<<"factorio">>, <<"Factorio">>, <<"Factory / strategy">>,
            "#e5ae6b", "427520", <<"Design ever larger factories and automate the journey off-world.">>,
            <<"The standalone Linux distribution can run bin/x64/factorio directly. A Steam installation can also be launched through Steam.">>))#{
            install_dirs => ["factorio", "Factorio"],
            native_candidates => ["bin/x64/factorio"]},
        profile(<<"hades">>, <<"Hades">>, <<"Action / roguelike">>,
            "#eb828d", "1145360", <<"Fight your way out of the Underworld, one run at a time.">>,
            <<"Use Steam or an installed Epic/Heroic copy. Windows standalone executables need a configured compatibility runner.">>),
        profile(<<"valheim">>, <<"Valheim">>, <<"Survival / co-op">>,
            "#94bfe8", "892970", <<"Build a settlement and explore a world of Norse-inspired survival.">>,
            <<"Use Steam so the native build and multiplayer authentication use the expected runtime.">>),
        (profile(<<"witcher3">>, <<"The Witcher 3: Wild Hunt">>, <<"Open-world RPG">>,
            "#aabbd4", "292030", <<"Track monsters and follow a story across the Northern Kingdoms.">>,
            <<"Use Steam or an installed GOG/Heroic copy. Direct Windows launches use the configured Wine or UMU prefix.">>))#{
            aliases => [<<"The Witcher 3: Wild Hunt - Complete Edition">>,
                        <<"The Witcher 3: Wild Hunt - Game of the Year Edition">>]},
        profile(<<"rocket-league">>, <<"Rocket League">>, <<"Sports / driving">>,
            "#8bc6ee", "252950", <<"Car football, aerial control and fast team play.">>,
            <<"An installed Epic copy can launch through Heroic or Legendary. Legacy Steam owners can use Steam. Compatibility is determined by the current Windows build and online services.">>),
        #{id => <<"minecraft">>, title => <<"Minecraft: Java Edition">>,
            genre => <<"Sandbox / building">>, accent => "#a5d294",
            description => <<"Build, explore and play with your own worlds and mod collections.">>,
            notes => <<"Add the official launcher or Prism Launcher as a custom native command, or configure a specific Prism instance. ERM does not manage Microsoft login, Java downloads or game instances.">>,
            aliases => [<<"Minecraft">>, <<"Minecraft Java Edition">>],
            install_dirs => [], native_candidates => [],
            store_url => "https://www.minecraft.net/"},
        profile(<<"hollow-knight">>, <<"Hollow Knight">>, <<"Exploration / platformer">>,
            "#b2c4ed", "367520", <<"Descend into Hallownest and uncover a quiet, intricate world.">>,
            <<"Use Steam or an installed GOG/Heroic copy. A standalone Linux executable can be configured in game settings.">>),
        profile(<<"rimworld">>, <<"RimWorld">>, <<"Colony / strategy">>,
            "#c2b59e", "294100", <<"Guide a colony through stories of survival on a distant planet.">>,
            <<"Use Steam or add the Linux executable from your standalone licensed installation.">>),
        #{id => <<"ecai-rift-foundry">>, title => <<"ECAI / Rift Foundry">>,
            genre => <<"First-person shooter">>, accent => "#55e6d4",
            description => <<"Fight through the foundry in a CPU-rendered arena.">>,
            notes => <<"Play keeps the original install when found, otherwise it uses the guest with the system CUDA driver. Automatic ECAI launches use the bundled guest with CPU lighting. Manual launch settings take priority.">>,
            aliases => [<<"Rift Foundry">>],
            install_dirs => ["RiftFoundry"], native_candidates => ["rift-foundry"]},
        profile(<<"helldivers2">>, <<"HELLDIVERS 2">>, <<"Co-op shooter">>,
            "#e5dc82", "553850", <<"Cooperate through chaotic planetary missions.">>,
            <<"Launch through Steam's configured compatibility tool. Game updates, online services and anti-cheat can affect compatibility; ERM does not certify multiplayer support.">>)
    ].

profile(Id, Title, Genre, Accent, SteamId, Description, Notes) ->
    #{id => Id, title => Title, genre => Genre, accent => Accent,
      steam_appid => SteamId, description => Description, notes => Notes,
      install_dirs => [], native_candidates => [],
      store_url => "https://store.steampowered.com/app/" ++ SteamId ++ "/"}.

-spec get(binary() | string()) -> {ok, map()} | {error, not_found}.
get(Id) ->
    lookup(fun(P) -> maps:get(id, P) =:= to_binary(Id) end).

-spec by_steam_id(binary() | string()) -> {ok, map()} | {error, not_found}.
by_steam_id(Id) ->
    Value = to_binary(Id),
    case Value of
        <<>> -> {error, not_found};
        _ -> lookup(fun(P) -> to_binary(maps:get(steam_appid, P, "")) =:= Value end)
    end.

-spec by_title(binary() | string()) -> {ok, map()} | {error, not_found}.
by_title(Title) ->
    Normal = normal_title(Title),
    case Normal of
        <<>> -> {error, not_found};
        _ -> lookup(fun(P) -> lists:any(fun(T) -> normal_title(T) =:= Normal end,
            [maps:get(title, P) | maps:get(aliases, P, [])]) end)
    end.

lookup(Pred) ->
    case lists:filter(Pred, all()) of
        [P | _] -> {ok, P};
        [] -> {error, not_found}
    end.

normal_title(Value) ->
    try
        Text = unicode:characters_to_list(string:casefold(to_binary(Value))),
        unicode:characters_to_binary([C || C <- Text,
            (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9)])
    catch _:_ -> <<>> end.

to_binary(V) when is_binary(V) -> V;
to_binary(V) when is_list(V) ->
    try unicode:characters_to_binary(V) of B when is_binary(B) -> B; _ -> <<>>
    catch _:_ -> <<>> end;
to_binary(_) -> <<>>.
