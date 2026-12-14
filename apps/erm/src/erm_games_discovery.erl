%% Read-only install discovery. No client is started, no network is consulted,
%% and no commands from manifests are evaluated. Directory and metadata limits
%% keep discovery suitable for a background worker in the native launcher.
-module(erm_games_discovery).
-include_lib("kernel/include/file.hrl").

-export([scan/1, parse_vdf/1, steam_library_paths/1, parse_steam_manifest/1,
         parse_installed/2, runners/1]).

-define(MAX_METADATA, 4194304).
-define(MAX_MANIFEST, 524288).
-define(MAX_ENTRIES, 4096).
-define(MAX_ROOTS, 32).
-define(MAX_WARNINGS, 100).

-spec scan(map()) -> map().
scan(Opts) when is_map(Opts) ->
    Home = home(Opts),
    ConfigHome = config_home(Opts, Home),
    Runners = runners(Opts),
    Initial = #{installs => #{}, extras => #{}, runners => Runners, warnings => []},
    SteamRoots = paths(steam_roots, Opts, [
        filename:join(Home, ".local/share/Steam"), filename:join(Home, ".steam/steam"),
        filename:join(Home, ".steam/root"),
        filename:join(Home, ".var/app/com.valvesoftware.Steam/.local/share/Steam")], Home),
    {Libraries, S0} = steam_libraries(SteamRoots, Initial),
    S1 = scan_steam(Libraries, S0),
    GameDirs = paths(game_dirs, Opts, [filename:join(Home, "Games")], Home),
    S2 = lists:foldl(fun(Root, S) -> scan_native_root(Root, S) end, S1, GameDirs),
    Legendary = paths(legendary_roots, Opts,
        [filename:join(ConfigHome, "legendary")], Home),
    S3 = lists:foldl(fun(Root, S) -> scan_legendary(Root, legendary, S) end, S2, Legendary),
    Heroic = paths(heroic_roots, Opts, [filename:join(ConfigHome, "heroic"),
        filename:join(Home, ".var/app/com.heroicgameslauncher.hgl/config/heroic")], Home),
    S4 = lists:foldl(fun scan_heroic/2, S3, Heroic),
    S4#{extras := lists:sort(fun(A, B) -> maps:get(id, A) < maps:get(id, B) end,
                              maps:values(maps:get(extras, S4))),
        warnings := lists:reverse(maps:get(warnings, S4))};
scan(_) ->
    #{installs => #{}, extras => [], runners => #{},
      warnings => [<<"Game discovery settings must be a map.">>]}.

%% A runner entry describes availability only. It is not a gameplay or
%% anti-cheat compatibility claim. Explicit paths aid portable installations.
-spec runners(map()) -> map().
runners(Opts) ->
    Home = home(Opts),
    Overrides = case maps:get(runner_paths, Opts, #{}) of M when is_map(M) -> M; _ -> #{} end,
    Specifications = [{steam, "steam", "com.valvesoftware.Steam"},
        {heroic, "heroic", "com.heroicgameslauncher.hgl"},
        {legendary, "legendary", undefined}, {lutris, "lutris", "net.lutris.Lutris"},
        {umu, "umu-run", undefined}, {wine, "wine", undefined}],
    maps:from_list([{native, #{available => true}} | [
        {Backend, find_runner(Backend, Command, FlatpakId, Home, Overrides)}
        || {Backend, Command, FlatpakId} <- Specifications]]).

find_runner(Backend, Command, FlatpakId, Home, Overrides) ->
    case maps:find(Backend, Overrides) of
        {ok, false} -> #{available => false};
        {ok, Path0} ->
            case absolute_path(Path0, Home) of
                {ok, Path} -> case executable(Path) of
                    true -> #{available => true, executable => Path};
                    false -> #{available => false}
                end;
                _ -> #{available => false}
            end;
        error ->
            case os:find_executable(Command) of
                false -> flatpak_runner(FlatpakId, Home);
                Path -> #{available => true, executable => Path}
            end
    end.

flatpak_runner(undefined, _) -> #{available => false};
flatpak_runner(App, Home) ->
    Bases = [filename:join(Home, ".local/share/flatpak/app"), "/var/lib/flatpak/app"],
    Present = lists:any(fun(Base) ->
        filelib:is_dir(filename:join([Base, App, "current", "active"]))
    end, Bases),
    case {Present, os:find_executable("flatpak")} of
        {true, Path} when is_list(Path) ->
            #{available => true, executable => Path, flatpak_id => App};
        _ -> #{available => false}
    end.

steam_libraries(Roots, S) ->
    {All, NewS} = lists:foldl(fun(Root, {Acc, State}) ->
        Apps = steamapps(Root),
        Flavor = source_flavor(Root, "com.valvesoftware.Steam"),
        case read_bounded(filename:join(Apps, "libraryfolders.vdf"), ?MAX_METADATA) of
            {ok, Bytes} ->
                case steam_library_paths(Bytes) of
                    {ok, Paths} -> {[{Apps, Flavor} | [{steamapps(P), Flavor} || P <- Paths]] ++ Acc, State};
                    {error, Reason} -> {[{Apps, Flavor} | Acc], warn("Steam library metadata", Reason, State)}
                end;
            {error, enoent} -> {[{Apps, Flavor} | Acc], State};
            {error, enotdir} -> {[{Apps, Flavor} | Acc], State};
            {error, Reason} -> {[{Apps, Flavor} | Acc], warn("Steam library metadata", Reason, State)}
        end
    end, {[], S}, Roots),
    {lists:sublist(lists:usort(All), ?MAX_ROOTS), NewS}.

steamapps(Root) ->
    case filename:basename(Root) of "steamapps" -> Root; _ -> filename:join(Root, "steamapps") end.

scan_steam(Libraries, S) ->
    {Files, S1} = lists:foldl(fun({Dir, Flavor}, {Acc, State}) ->
        case file:list_dir(Dir) of
            {ok, Names} ->
                Matches = [{filename:join(Dir, Name), AppId, Flavor} || Name <- Names,
                    {ok, AppId} <- [manifest_name(Name)]],
                {lists:sublist(Matches, ?MAX_ENTRIES) ++ Acc,
                    limit_warning(length(Matches), "Steam manifests", State)};
            {error, enoent} -> {Acc, State};
            {error, enotdir} -> {Acc, State};
            {error, Reason} -> {Acc, warn("Steam library directory", Reason, State)}
        end
    end, {[], S}, Libraries),
    Limited = lists:sublist(lists:usort(Files), ?MAX_ENTRIES),
    lists:foldl(fun scan_manifest/2, limit_warning(length(Files), "Steam manifests", S1), Limited).

manifest_name(Name) ->
    case re:run(Name, "^appmanifest_([0-9]{1,12})\\.acf$", [{capture, [1], list}]) of
        {match, [AppId]} -> {ok, AppId};
        _ -> error
    end.

scan_manifest({Path, ExpectedId, Flavor}, S) ->
    case read_bounded(Path, ?MAX_MANIFEST) of
        {ok, Bytes} ->
            case parse_steam_manifest(Bytes) of
                {ok, #{app_id := ExpectedId, installed := true} = M} ->
                    Dir = filename:join([filename:dirname(Path), "common", maps:get(install_dir, M)]),
                    case filelib:is_dir(Dir) of
                        true ->
                            Profile = steam_profile(ExpectedId, maps:get(title, M)),
                            Launch = with_runner(#{backend => steam, app_id => ExpectedId, args => []}, Flavor, S),
                            WithSteam = add(Profile, Launch, S),
                            case maps:get(native_from_steam, Profile, false) of
                                true -> scan_native(Profile, Dir, WithSteam);
                                false -> WithSteam
                            end;
                        false -> S
                    end;
                {ok, #{app_id := ExpectedId, installed := false}} -> S;
                {ok, _} -> warn("Steam manifest", app_id_does_not_match_filename, S);
                {error, Reason} -> warn("Steam manifest", Reason, S)
            end;
        {error, enoent} -> S;
        {error, Reason} -> warn("Steam manifest", Reason, S)
    end.

steam_profile(AppId, Title) ->
    case erm_games_catalog:by_steam_id(AppId) of
        {ok, Profile} -> Profile;
        _ -> (extra_profile(<<"steam-", (list_to_binary(AppId))/binary>>, Title,
               <<"Discovered from a local Steam installation.">>))#{steam_appid => AppId}
    end.

scan_native_root(Root, S) ->
    lists:foldl(fun(Profile, State) ->
        Names = maps:get(install_dirs, Profile, []),
        Candidates = [filename:join(Root, Name) || Name <- Names],
        %% A configured game_dirs entry may be the installation itself.
        Roots = case lists:member(filename:basename(Root), Names) of
            true -> [Root | Candidates];
            false -> Candidates
        end,
        lists:foldl(fun(Dir, Acc) -> scan_native(Profile, Dir, Acc) end, State, Roots)
    end, S, erm_games_catalog:all()).

scan_native(Profile, Dir, S) ->
    case [filename:join(Dir, Rel) || Rel <- maps:get(native_candidates, Profile, []),
               executable(filename:join(Dir, Rel))] of
        [Exe | _] ->
            Launch = #{backend => native, executable => Exe, cwd => Dir,
                       args => maps:get(native_args, Profile, [])},
            %% Known standalone-compatible native binaries take preference over
            %% the store-client handoff. Other Steam games never enter this path.
            add_first(Profile, Launch, S);
        [] -> S
    end.

scan_heroic(Root, S) ->
    S1 = scan_legendary(filename:join(Root, "legendaryConfig/legendary"), heroic, S),
    CachePaths = [filename:join(Root, "store_cache/gog_library.json"),
                  filename:join(Root, "gog_store/library.json")],
    Titles = cache_titles(CachePaths),
    Flavor = source_flavor(Root, "com.heroicgameslauncher.hgl"),
    scan_store_file(filename:join(Root, "gog_store/installed.json"), gog, heroic, Flavor, Titles, S1).

scan_legendary(Root, Backend, S) ->
    Flavor = case Backend of
        heroic -> source_flavor(Root, "com.heroicgameslauncher.hgl");
        legendary -> native
    end,
    scan_store_file(filename:join(Root, "installed.json"), legendary, Backend, Flavor, #{}, S).

scan_store_file(Path, Store, Backend, Flavor, Titles, S) ->
    case read_bounded(Path, ?MAX_METADATA) of
        {ok, Bytes} ->
            case parse_installed(Store, Bytes) of
                {ok, Records} ->
                    Env = case Backend of
                        legendary -> [{"LEGENDARY_CONFIG_PATH", filename:dirname(Path)}];
                        _ -> []
                    end,
                    lists:foldl(fun(R, Acc) ->
                        scan_store_record(R#{launch_env => Env}, Store, Backend, Flavor, Titles, Acc)
                    end, S, Records);
                {error, Reason} -> warn("Game client install metadata", Reason, S)
            end;
        {error, enoent} -> S;
        {error, enotdir} -> S;
        {error, Reason} -> warn("Game client install metadata", Reason, S)
    end.

scan_store_record(#{app_id := AppId, install_path := InstallPath} = R,
                  Store, Backend, Flavor, Titles, S) ->
    case existing_install(InstallPath) of
        false -> S;
        true ->
            Title = case maps:get(title, R, <<>>) of
                <<>> -> maps:get(list_to_binary(AppId), Titles, list_to_binary(AppId));
                T -> T
            end,
            Profile = case erm_games_catalog:by_title(Title) of
                {ok, P} -> P;
                _ -> extra_profile(provider_id(Store, AppId), Title,
                         <<"Discovered from local game-client metadata. Launching uses that client's saved settings and account.">>)
            end,
            Launch = with_runner(#{backend => Backend, app_id => AppId, store => Store,
                args => [], env => maps:get(launch_env, R, [])}, Flavor, S),
            add(Profile, Launch, S)
    end.

existing_install(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = directory}} -> true;
        %% Heroic can import a standalone executable as the installation path.
        {ok, #file_info{type = regular}} -> true;
        _ -> false
    end.

provider_id(Store, AppId) ->
    Prefix = case Store of legendary -> <<"epic-">>; gog -> <<"gog-">> end,
    %% App names are not coerced into atoms or used as filenames. The stable
    %% hexadecimal ID also fits the launcher's safe identifier grammar.
    Hash = crypto:hash(sha256, list_to_binary(AppId)),
    <<First:12/binary, _/binary>> = Hash,
    Hex = iolist_to_binary([io_lib:format("~2.16.0b", [X]) || <<X>> <= First]),
    <<Prefix/binary, Hex/binary>>.

extra_profile(Id, Title, Notes) ->
    #{id => Id, title => Title, genre => <<"Installed game">>, accent => "#8ed8c8",
      description => <<"Launch a game already installed on this computer.">>, notes => Notes,
      install_dirs => [], native_candidates => []}.

cache_titles(Paths) ->
    lists:foldl(fun(Path, Acc) ->
        case read_bounded(Path, ?MAX_METADATA) of
            {ok, Bytes} -> case decode_json(Bytes) of
                {ok, #{<<"games">> := Games}} when is_list(Games), length(Games) =< ?MAX_ENTRIES ->
                    lists:foldl(fun
                        (#{<<"app_name">> := Id, <<"title">> := Title}, A) ->
                            case valid_app_id(Id) andalso valid_text(Title, 512) of
                                true -> maps:put(Id, Title, A);
                                false -> A
                            end;
                        (_, A) -> A
                    end, Acc, Games);
                _ -> Acc
            end;
            _ -> Acc
        end
    end, #{}, lists:reverse(Paths)).

source_flavor(Path, App) ->
    case lists:member(App, filename:split(Path)) of true -> flatpak; false -> native end.

with_runner(#{backend := Backend} = Launch, flatpak, _) ->
    App = case Backend of steam -> "com.valvesoftware.Steam";
                           heroic -> "com.heroicgameslauncher.hgl" end,
    WithApp = Launch#{flatpak_id => App},
    case os:find_executable("flatpak") of
        false -> WithApp;
        Path -> WithApp#{runner => Path}
    end;
with_runner(#{backend := Backend} = Launch, native, S) ->
    case maps:get(Backend, maps:get(runners, S), #{}) of
        #{flatpak_id := _} ->
            %% Native and Flatpak clients have different installation metadata.
            %% Do not silently route a native record through a different client.
            Launch;
        #{available := true, executable := Path} ->
            Launch#{runner => Path};
        _ -> Launch
    end.

add_first(Profile, Launch, S) -> add_launch(Profile, Launch, first, S).
add(Profile, Launch, S) -> add_launch(Profile, Launch, last, S).
add_launch(#{id := Id} = Profile, Launch, Position, S) ->
    Installs = maps:get(installs, S),
    Current = maps:get(Id, Installs, []),
    Combined = case lists:member(Launch, Current) of
        true -> Current;
        false when Position =:= first -> [Launch | Current];
        false -> Current ++ [Launch]
    end,
    Extras = case erm_games_catalog:get(Id) of
        {ok, _} -> maps:get(extras, S);
        _ -> maps:put(Id, Profile, maps:get(extras, S))
    end,
    S#{installs := maps:put(Id, lists:sublist(Combined, 16), Installs), extras := Extras}.

%%--------------------------------------------------------------------
%% Bounded Valve KeyValues parser. Strings remain binaries throughout.
%% Supports comments, escaped quotes/backslashes and old/new libraryfiles.
%%--------------------------------------------------------------------
-spec parse_vdf(binary()) -> {ok, map()} | {error, term()}.
parse_vdf(Bytes) when is_binary(Bytes), byte_size(Bytes) =< ?MAX_METADATA ->
    try
        Tokens = tokens(Bytes, [], 0),
        {Map, []} = pairs(Tokens, 0, #{}),
        {ok, Map}
    catch
        throw:Reason -> {error, Reason};
        _:_ -> {error, invalid_vdf}
    end;
parse_vdf(_) -> {error, metadata_too_large_or_invalid}.

tokens(_, _, N) when N > 40000 -> throw(too_many_vdf_tokens);
tokens(<<>>, Acc, _) -> lists:reverse(Acc);
tokens(<<C, Rest/binary>>, Acc, N) when C =:= 32; C =:= 9; C =:= 13; C =:= 10 ->
    tokens(Rest, Acc, N);
tokens(<<"//", Rest/binary>>, Acc, N) -> tokens(skip_comment(Rest), Acc, N);
tokens(<<${, Rest/binary>>, Acc, N) -> tokens(Rest, [open | Acc], N + 1);
tokens(<<$}, Rest/binary>>, Acc, N) -> tokens(Rest, [close | Acc], N + 1);
tokens(<<$", Rest/binary>>, Acc, N) ->
    {Value, Tail} = quoted(Rest, [], 0),
    tokens(Tail, [{string, Value} | Acc], N + 1);
tokens(<<0, _/binary>>, _, _) -> throw(invalid_vdf);
tokens(Bytes, Acc, N) ->
    {Value, Tail} = bare(Bytes, [], 0),
    tokens(Tail, [{string, Value} | Acc], N + 1).

skip_comment(<<10, Rest/binary>>) -> Rest;
skip_comment(<<_, Rest/binary>>) -> skip_comment(Rest);
skip_comment(<<>>) -> <<>>.

quoted(_, _, N) when N > 8192 -> throw(vdf_string_too_long);
quoted(<<$", Rest/binary>>, Acc, _) -> {list_to_binary(lists:reverse(Acc)), Rest};
quoted(<<$\\, C, Rest/binary>>, Acc, N) when C =:= $\\; C =:= $" ->
    quoted(Rest, [C | Acc], N + 1);
quoted(<<$\\, $n, Rest/binary>>, Acc, N) -> quoted(Rest, [10 | Acc], N + 1);
quoted(<<$\\, $r, Rest/binary>>, Acc, N) -> quoted(Rest, [13 | Acc], N + 1);
quoted(<<$\\, $t, Rest/binary>>, Acc, N) -> quoted(Rest, [9 | Acc], N + 1);
quoted(<<C, Rest/binary>>, Acc, N) when C =/= 0 -> quoted(Rest, [C | Acc], N + 1);
quoted(_, _, _) -> throw(unterminated_vdf_string).

bare(_, _, N) when N > 8192 -> throw(vdf_string_too_long);
bare(<<>>, [], _) -> throw(invalid_vdf);
bare(<<>>, Acc, _) -> {list_to_binary(lists:reverse(Acc)), <<>>};
bare(<<C, _/binary>> = Rest, Acc, _) when
    C =:= 32; C =:= 9; C =:= 13; C =:= 10; C =:= ${; C =:= $} ->
    case Acc of [] -> throw(invalid_vdf); _ -> {list_to_binary(lists:reverse(Acc)), Rest} end;
bare(<<C, Rest/binary>>, Acc, N) when C =/= 0, C =/= $" -> bare(Rest, [C | Acc], N + 1);
bare(_, _, _) -> throw(invalid_vdf).

pairs(_, Depth, _) when Depth > 16 -> throw(vdf_nesting_too_deep);
pairs([], 0, Map) -> {Map, []};
pairs([close | Rest], Depth, Map) when Depth > 0 -> {Map, Rest};
pairs([{string, Key}, open | Rest], Depth, Map) ->
    {Value, Tail} = pairs(Rest, Depth + 1, #{}),
    pairs(Tail, Depth, maps:put(Key, Value, Map));
pairs([{string, Key}, {string, Value} | Rest], Depth, Map) ->
    pairs(Rest, Depth, maps:put(Key, Value, Map));
pairs(_, _, _) -> throw(invalid_vdf).

-spec steam_library_paths(binary()) -> {ok, [string()]} | {error, term()}.
steam_library_paths(Bytes) ->
    case parse_vdf(Bytes) of
        {ok, Root} ->
            case ci_get(<<"libraryfolders">>, Root, undefined) of
                Libraries when is_map(Libraries) ->
                    Paths = [Path || {Key, Value} <- maps:to_list(Libraries), numeric(Key),
                        {ok, Path} <- [strict_absolute(case Value of
                            M when is_map(M) -> ci_get(<<"path">>, M, undefined);
                            _ -> Value end)]],
                    {ok, lists:sublist(lists:usort(Paths), ?MAX_ROOTS)};
                _ -> {error, missing_libraryfolders}
            end;
        Error -> Error
    end.

-spec parse_steam_manifest(binary()) -> {ok, map()} | {error, term()}.
parse_steam_manifest(Bytes) ->
    case parse_vdf(Bytes) of
        {ok, Root} ->
            try
                M = ci_get(<<"appstate">>, Root, undefined),
                true = is_map(M),
                Id = ci_get(<<"appid">>, M, undefined),
                true = numeric(Id),
                Dir = ci_get(<<"installdir">>, M, undefined),
                true = basename(Dir),
                Title = ci_get(<<"name">>, M, Id),
                true = valid_text(Title, 512),
                Flags = ci_get(<<"stateflags">>, M, <<"0">>),
                true = numeric(Flags),
                {ok, #{app_id => binary_to_list(Id), title => Title,
                    install_dir => unicode:characters_to_list(Dir),
                    installed => (binary_to_integer(Flags) band 4) =:= 4}}
            catch _:_ -> {error, invalid_steam_manifest} end;
        Error -> Error
    end.

ci_get(Key, M, Default) ->
    case maps:find(Key, M) of
        {ok, V} -> V;
        error ->
            case [V || {K, V} <- maps:to_list(M), ascii_lower(K) =:= Key] of
                [V | _] -> V;
                [] -> Default
            end
    end.
ascii_lower(Bin) -> << <<(case C >= $A andalso C =< $Z of true -> C + 32; false -> C end)>>
                         || <<C>> <= Bin >>.

%%--------------------------------------------------------------------
%% Store metadata. Epic app names are read from the installation record;
%% GOG titles are joined from Heroic's local cache, never remote APIs.
%%--------------------------------------------------------------------
-spec parse_installed(legendary | gog, binary()) -> {ok, [map()]} | {error, term()}.
parse_installed(Store, Bytes) ->
    case decode_json(Bytes) of
        {ok, M} when Store =:= legendary, is_map(M), map_size(M) =< ?MAX_ENTRIES ->
            {ok, [R || {Key, Record} <- lists:sort(maps:to_list(M)),
                        {ok, R} <- [installed_record(legendary, Key, Record)]]};
        {ok, #{<<"installed">> := L}} when Store =:= gog, is_list(L), length(L) =< ?MAX_ENTRIES ->
            {ok, [R || Record <- L, {ok, R} <- [installed_record(gog, undefined, Record)]]};
        {ok, _} -> {error, unsupported_install_metadata};
        Error -> Error
    end.

installed_record(Store, Key, M) when is_map(M) ->
    try
        false = maps:get(<<"is_dlc">>, M, false),
        Id = case Store of
            legendary -> maps:get(<<"app_name">>, M, Key);
            gog -> maps:get(<<"appName">>, M)
        end,
        true = valid_app_id(Id),
        true = (Store =/= legendary orelse Key =:= Id),
        {ok, Path} = strict_absolute(maps:get(<<"install_path">>, M)),
        Title = maps:get(<<"title">>, M, <<>>),
        true = (Title =:= <<>> orelse valid_text(Title, 512)),
        {ok, #{app_id => binary_to_list(Id), title => Title, install_path => Path}}
    catch _:_ -> error end;
installed_record(_, _, _) -> error.

decode_json(Bytes) when is_binary(Bytes), byte_size(Bytes) =< ?MAX_METADATA ->
    try
        ok = json_depth(Bytes, 0, false),
        {ok, jsx:decode(Bytes, [return_maps])}
    catch
        error:undef -> {error, json_decoder_unavailable};
        _:_ -> {error, invalid_json_metadata}
    end;
decode_json(_) -> {error, metadata_too_large_or_invalid}.

json_depth(_, N, _) when N > 64; N < 0 -> error(json_depth);
json_depth(<<>>, 0, false) -> ok;
json_depth(<<>>, _, _) -> error(invalid_json);
json_depth(<<$\\, _, Rest/binary>>, N, true) -> json_depth(Rest, N, true);
json_depth(<<$", Rest/binary>>, N, InString) -> json_depth(Rest, N, not InString);
json_depth(<<C, Rest/binary>>, N, false) when C =:= ${; C =:= $[ -> json_depth(Rest, N + 1, false);
json_depth(<<C, Rest/binary>>, N, false) when C =:= $}; C =:= $] -> json_depth(Rest, N - 1, false);
json_depth(<<_, Rest/binary>>, N, InString) -> json_depth(Rest, N, InString).

%%--------------------------------------------------------------------
%% Local file/path helpers. Shell expansion and environment substitution are
%% deliberately absent; only an initial ~/ is expanded for configured roots.
%%--------------------------------------------------------------------
home(Opts) ->
    Default = case os:getenv("HOME") of false -> "/"; H -> H end,
    case strict_absolute(maps:get(home, Opts, Default)) of {ok, P} -> P; _ -> Default end.

config_home(Opts, Home) ->
    Default = case {maps:is_key(home, Opts), os:getenv("XDG_CONFIG_HOME")} of
        {false, P} when is_list(P), P =/= [] -> P;
        _ -> filename:join(Home, ".config")
    end,
    case absolute_path(maps:get(config_home, Opts, Default), Home) of
        {ok, Path} -> Path;
        _ -> filename:join(Home, ".config")
    end.

paths(Key, Opts, Defaults, Home) ->
    Values = case maps:get(Key, Opts, Defaults) of L when is_list(L) -> L; _ -> Defaults end,
    lists:usort([Path || V <- lists:sublist(Values, ?MAX_ROOTS),
                        {ok, Path} <- [absolute_path(V, Home)]]).

absolute_path(Value, Home) ->
    case text(Value) of
        {ok, "~/" ++ Rest} -> strict_absolute(filename:join(Home, Rest));
        {ok, Path} -> strict_absolute(Path);
        _ -> error
    end.

strict_absolute(Value) ->
    case text(Value) of
        {ok, Path} ->
            case filename:pathtype(Path) =:= absolute of
                true -> {ok, filename:absname(Path)};
                false -> error
            end;
        _ -> error
    end.

text(Value) when is_binary(Value); is_list(Value) ->
    try unicode:characters_to_list(Value) of
        L when is_list(L), L =/= [], length(L) =< 4096 ->
            case lists:all(fun(C) -> is_integer(C) andalso C >= 32 andalso C =/= 127 end, L) of
                true -> {ok, L}; false -> error
            end;
        _ -> error
    catch _:_ -> error end;
text(_) -> error.

valid_text(B, Limit) when is_binary(B), byte_size(B) > 0, byte_size(B) =< Limit ->
    case text(B) of {ok, _} -> true; _ -> false end;
valid_text(_, _) -> false.

valid_app_id(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 256 ->
    re:run(B, "^[A-Za-z0-9][A-Za-z0-9_.-]*$", [{capture, none}]) =:= match;
valid_app_id(_) -> false.

numeric(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 12 ->
    lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(B));
numeric(_) -> false.

basename(B) ->
    valid_text(B, 255) andalso B =/= <<".">> andalso B =/= <<"..">> andalso
        binary:match(B, <<"/">>) =:= nomatch andalso binary:match(B, <<"\\">>) =:= nomatch.

executable(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, mode = Mode}} -> (Mode band 8#111) =/= 0;
        _ -> false
    end.

read_bounded(Path, Limit) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, size = N}} when N =< Limit ->
            case file:open(Path, [read, raw, binary]) of
                {ok, Fd} -> try
                    case file:read(Fd, Limit + 1) of
                        {ok, Bytes} when byte_size(Bytes) =< Limit -> {ok, Bytes};
                        eof -> {ok, <<>>};
                        {ok, _} -> {error, metadata_too_large};
                        Error -> Error
                    end
                after file:close(Fd) end;
                Error -> Error
            end;
        {ok, #file_info{type = regular}} -> {error, metadata_too_large};
        {ok, _} -> {error, metadata_not_regular};
        Error -> Error
    end.

limit_warning(N, What, S) when N > ?MAX_ENTRIES -> warn(What, scan_limit_reached, S);
limit_warning(_, _, S) -> S.

warn(What, Reason, S) ->
    Warnings = maps:get(warnings, S),
    case length(Warnings) < ?MAX_WARNINGS of
        true -> S#{warnings := [unicode:characters_to_binary(io_lib:format("~s: ~p", [What, Reason])) | Warnings]};
        false -> S
    end.
