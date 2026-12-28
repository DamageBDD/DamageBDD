%% Optional, one-launch adapter. Profiles and discovered executables are never
%% rewritten. No new executable, shell or mode field is accepted from games.json.
-module(erm_games_ecai).
-include_lib("kernel/include/file.hrl").
-export([probe/1, describe/2, wrap/3, bundled/1]).

%% Probe at most once per library rebuild. Recheck the files for every launch.
%% Never execute a helper or load a driver while scanning the library.
probe(Opts) ->
    Home = maps:get(home, Opts, home()),
    Default = case {maps:is_key(home,Opts),os:getenv("XDG_DATA_HOME")} of
        {false,[$/|_]=Base} -> filename:join([Base,"erm","games"]);
        _ -> filename:join([Home,".local","share","erm","games"])
    end,
    Data = maps:get(data_dir, Opts, Default),
    Legacy = legacy_probe(Opts,Home,Data),
    try
        Root = filename:join(Data, "ecai-vk"),
        File = filename:join(Root, "erm-ecai-launch"),
        Ready = filename:pathtype(File) =:= absolute andalso executable(File) andalso
                lists:all(fun(Name) -> nonempty(filename:join(Root,Name)) end,
                          ["ecai_icd.json","libvk_ecai.so"]),
        Legacy#{vk_path => File, vk_ready => Ready}
    catch _:_ -> Legacy#{vk_ready => false} end.

nonempty(File) ->
    case file:read_file_info(File) of
        {ok,#file_info{type=regular,size=N}} when N > 0 -> true;
        _ -> false
    end.

legacy_probe(Opts,Home,Data) ->
    try
        Default = filename:join([Data, "ecai", "erm-ecai-launch"]),
        File = erm_games_runner:expand(maps:get(ecai_launcher, Opts, Default), Home),
        Root = filename:dirname(File),
        Direct = executable(filename:join(Root,"build/ecai-host")) andalso
            lists:all(fun(Name) -> filelib:is_regular(filename:join(Root,Name)) end,
                      ["run.py","local.py","host/lower.py","build/guest/libcuda.so.1"]),
        #{path => File, root => Root, ready => executable(File), compute => Direct,
          software => executable(filename:join(Root, "doom-eternal.sh"))}
    catch _:_ -> #{ready => false} end.

home() -> case os:getenv("HOME") of false -> "/tmp"; H -> H end.
executable(File) ->
    case file:read_file_info(File) of
        {ok,#file_info{type=regular,mode=Mode}} -> (Mode band 8#111) =/= 0;
        _ -> false
    end.

%% The self-contained demo is an install candidate only after a real build.
bundled(#{root := Root}) ->
    Exe = filename:join(Root, "build/rift-guest"),
    case executable(Exe) andalso filelib:is_regular(filename:join(Root,"lighting.ptx")) of
        true -> [#{backend => native, executable => Exe, cwd => Root, args => []}];
        false -> []
    end;
bundled(_) -> [].

%% All paths in this module are local configuration. The only shell spelling
%% is text for Steam's per-game Launch Options field. ERM never evaluates it.
describe(undefined, _) -> unavailable(not_configured, <<"Choose a launch method first.">>);
describe(#{backend := steam, flatpak_id := _}, _) ->
    unavailable(ecai_flatpak_unsupported, <<"ECAI needs native Steam. Flatpak Play still works as configured.">>);
%% Match the Steam ID even on custom entries. The catalogue card cannot
%% silently switch to the generic software path via a saved override.
describe(#{backend := steam, app_id := Id}, P) when Id =:= "782330"; Id =:= <<"782330">> ->
    case P of
        #{vk_ready := true, vk_path := Path} ->
            steam(Path,"782330",ecai_vk,
                  <<"Use the ecai-vk Steam option below. Replace any older hook. Play keeps the normal driver.">>);
        _ ->
            unavailable(ecai_icd_missing, <<"Install the ECAI Vulkan driver and launcher in ecai-vk, then scan again.">>)
    end;
describe(_, #{id := <<"steam-782330">>}) ->
    unavailable(ecai_native_steam_required, <<"Configure native Steam with app ID 782330 for ECAI Vulkan.">>);
describe(#{backend := B}, _) when B =:= heroic; B =:= legendary; B =:= lutris ->
    unavailable(ecai_unsupported_store, <<"This client controls its own launch. Use Play or configure a direct executable.">>);
describe(_, #{ready := false}) ->
    unavailable(ecai_launcher_missing, <<"Install the ERM Games ECAI launcher, then scan again.">>);
describe(#{backend := native}, #{compute := true}) ->
    available(compute, <<"Private ECAI compute and Mesa software OpenGL for compatible Linux games.">>);
describe(#{backend := native}, _) ->
    unavailable(ecai_runtime_missing, <<"Build or repair the ECAI runtime, then scan again.">>);
describe(#{backend := B}, #{software := true}) when B =:= wine; B =:= umu ->
    available(software, <<"CPU Vulkan via Mesa. Wine or UMU keeps its arguments and prefix.">>);
describe(#{backend := steam, app_id := Id0}, #{software := true, path := Path}) ->
    Id = unicode:characters_to_list(Id0),
    case length(Id) >= 1 andalso length(Id) =< 20 andalso
            lists:all(fun(C) -> C >= $0 andalso C =< $9 end, Id) andalso list_to_integer(Id) =/= 782330 of
        true -> steam(Path,Id,mesa,<<"CPU Vulkan via Mesa. Set the per-game Steam option once. Play stays normal.">>);
        false -> unavailable(invalid_app_id, <<"Use the exact numeric Steam app ID without leading zeros.">>)
    end;
describe(#{backend := steam, app_id := _}, _) ->
    unavailable(ecai_runtime_missing, <<"Install the ECAI software launcher and scan again.">>);
describe(#{backend := steam}, _) ->
    unavailable(invalid_app_id, <<"Steam needs an app ID and the ECAI software launcher.">>);
describe(_, _) ->
    unavailable(ecai_runtime_missing, <<"Install the ECAI software launcher and scan again.">>).

steam(Path, Id, Driver, Hint) ->
    case lists:any(fun(C) -> C < 32 orelse C =:= 127 orelse C =:= 37 end,Path) of
        true -> unavailable(ecai_unsafe_steam_path, <<"Install under a path without percent signs or control characters.">>);
        false ->
            Quoted = ["'",string:replace(Path,"'",[$', $\\, $', $'],all),"'"],
            Option = unicode:characters_to_binary([Quoted," --steam-hook ",Id," %command%"]),
            (available(steam,Hint))#{steam_option => Option, driver => Driver}
    end.

available(Mode,Hint) -> #{available=>true,mode=>Mode,reason=>ready,hint=>Hint}.
unavailable(Reason,Hint) -> #{available=>false,mode=>unavailable,reason=>Reason,hint=>Hint}.

%% Start with the validated plan. Prefix, cwd, environment and tracking pass
%% through unchanged. In particular Steam receives its normal -applaunch argv.
wrap(Launch, Plan, Opts) ->
    Probe = (probe(Opts))#{id => maps:get(id,Opts,undefined)},
    case describe(Launch,Probe) of
        #{available := false, reason := Reason} -> {error,Reason};
        #{mode := Mode} = Route ->
            Prefix = case Mode of
                compute -> ["--native","--"];
                software -> ["--software","--"];
                steam -> ["--steam",maps:get(app_id,Launch),"--"]
            end,
            {File,Backend} = case Route of
                #{driver := ecai_vk} -> {maps:get(vk_path,Probe),ecai_vk};
                _ -> {maps:get(path,Probe),Mode}
            end,
            Original = [maps:get(executable,Plan)|maps:get(args,Plan)],
            {ok, Plan#{executable := File, args := Prefix ++ Original,
                       mode => ecai, ecai_backend => Backend}}
    end.
