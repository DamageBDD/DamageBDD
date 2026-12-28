%%% Fixed command-line app catalog for the already running ERM desktop VM.
%%% User input is matched against strings; it never becomes an atom, module,
%%% expression, or arbitrary MFA. Each entry uses its existing public UI API.
-module(erm_cli_apps).
-export([list/0, commands/0, open/1]).

-ifdef(TEST).
-export([open_with/2]).
-endif.

-define(GTK_TIMEOUT, 15000).

-spec list() -> [{string(), string()}].
list() ->
    [{Name, Description} || {Name, Description, _} <- catalog()].

%% Keep one primary desktop descriptor per app. Secondary actions are
%% fixed commands on the same allowlist, subject to the same session checks.
-spec commands() -> [{string(), string()}].
commands() ->
    [{Name, Description} || {Name, Description, _} <- catalog() ++ actions()].

actions() ->
    [{"games-ecai", "Open ERM Games with ECAI selected", games_ecai}].

-spec open(string() | binary()) -> ok | {error, term()}.
open(Name) -> open_with(Name, fun erlang:apply/3).

catalog() ->
    [
        {"lens", "Short video and photo feed", lens},
        {"chat", "ECAI conversations", chat},
        {"workbench", "Recall work, review the patch inbox and create Git worktrees", workbench},
        {"robotics", "ECAI Robotics Lab for Junior. Use the Apitor simulator or run Robot J over Bluetooth with adult approval.", robotics},
        {"locate", "Search local files, duplicates and path history", locate},
        {"dj", "ECDJ music discovery", dj},
        {"games", "Native game library and launcher", games},
        {"gym", "Follow a training plan and log sets solo or with a coach", gym},
        {"shop", "Browse products, check out with Lightning and view receipts", shop},
        {"appearance", "Theme & Appearance settings for ECAI Desktop", appearance},
        {"packages", "Manage Arch packages, holds, upgrades and verification", packages},
        {"player", "MPV music player", player},
        {"maps", "Maps (requires libshumate)", maps},
        {"anatomy", "Anatomy viewer", anatomy},
        {"voice", "Voice status and training", voice},
        {"node-unlock", "Unlock the local DamageBDD node", node_unlock}
    ].

%% The injected call function is exported only in isolated TEST builds. It is
%% never sourced from application settings or from the command-line request.
open_with(Name0, Call) ->
    case lookup(Name0) of
        {error, _} = Error -> Error;
        {ok, App} ->
            try
                case ensure_runtime(Call) of
                    ok ->
                        case ensure_gtk(Call) of
                            ok -> launch(App, Call, 1);
                            {error, _} = GtkError -> GtkError
                        end;
                    {error, _} = RuntimeError -> RuntimeError
                end
            catch
                exit:{timeout, _} -> {error, app_open_timeout};
                exit:{noproc, _} -> {error, app_unavailable};
                Class:Reason -> {error, {app_open_failed, Class, Reason}}
            end
    end.

lookup(Name) when is_binary(Name), byte_size(Name) =< 32 -> lookup(binary_to_list(Name));
lookup(Name) when is_list(Name), length(Name) =< 32 ->
    case lists:keyfind(Name, 1, catalog() ++ actions()) of
        {_, _, App} -> {ok, App};
        false -> {error, unknown_app}
    end;
lookup(_) -> {error, unknown_app}.

ensure_runtime(Call) ->
    case Call(erlang, whereis, [erm_sup]) of
        Pid when is_pid(Pid) ->
            case Call(application, get_env, [erm, enabled, true]) of
                false -> {error, erm_disabled};
                _ -> user_session(Call)
            end;
        _ -> {error, erm_not_started}
    end.

user_session(Call) ->
    Config = Call(application, get_env, [erm, display_manager, #{}]),
    case options_map(Config) of
        {ok, C} ->
            case maps:get(mode, C, disabled) of
                disabled -> ok;
                _ -> {error, not_a_user_session}
            end;
        error -> {error, {invalid_config, display_manager}}
    end.

%% Always reconcile via erm_sup even if GTK is already registered. This keeps
%% an explicit enabled=false authoritative and avoids a standalone GTK stack.
ensure_gtk(Call) ->
    case Call(erm_sup, start_gtknode4, []) of
        {ok, _} -> await_gtk(Call);
        ok -> await_gtk(Call);
        {error, {already_started, _}} -> await_gtk(Call);
        {error, _} = Error -> Error;
        _ -> {error, gtk_start_failed}
    end.

await_gtk(Call) ->
    case Call(gtknode4, await_ready, [?GTK_TIMEOUT]) of
        ok ->
            case Call(erlang, whereis, [gtkgs]) of
                Pid when is_pid(Pid) -> ok;
                _ -> {error, gtkgs_not_started}
            end;
        {error, Reason} -> {error, {gtk_not_ready, Reason}};
        _ -> {error, gtk_not_ready}
    end.

launch(App, Call, Retries) ->
    case dispatch(App, Call) of
        ok -> ok;
        {ok, _} -> ok;
        {ok, _, _} -> ok;
        {error, {already_started, _}} when Retries > 0 ->
            %% Two CLI invocations can race the first start. Re-enter the
            %% public show API once to reveal the process that won the race.
            launch(App, Call, Retries - 1);
        {error, _} = Error -> Error;
        _ -> {error, invalid_app_reply}
    end.

dispatch(lens, Call) -> Call(erm_lens, show, []);
dispatch(chat, Call) -> Call(erm_chat, show, []);
dispatch(workbench, Call) -> Call(erm_workbench, show, []);
dispatch(robotics, Call) -> Call(erm_robotics_sup, start_ui, []);
dispatch(locate, Call) -> Call(erm_locate, show, []);
dispatch(dj, Call) -> Call(erm_dj, show, []);
dispatch(games, Call) -> Call(erm_games, show, []);
dispatch(games_ecai, Call) -> Call(erm_games, show, [ecai]);
dispatch(gym, Call) -> Call(erm_gym, show, []);
dispatch(shop, Call) -> Call(erm_shop, show, []);
dispatch(appearance, Call) -> Call(erm_appearance, show, []);
dispatch(packages, Call) -> Call(erm_pkg_ui, show, []);
dispatch(maps, Call) -> Call(erm_maps, show, []);
dispatch(anatomy, Call) -> Call(erm_anatomy, show, []);
dispatch(voice, Call) -> Call(erm_voice_widget, start, []);
dispatch(node_unlock, Call) -> Call(erm_node_unlock, show, []);
dispatch(player, Call) ->
    case Call(application, get_env, [erm, media_enabled, auto]) of
        false -> {error, media_disabled};
        _ ->
            case ensure_player(Call) of
                {ok, Pid} ->
                    %% Use the exact supervised PID. The public show/0 has a
                    %% call-or-start fallback that would relink a replacement
                    %% UI to this CLI worker if the child died in this gap.
                    Call(gen_server, call, [Pid, show, 5000]);
                {error, _} = Error -> Error
            end
    end.

ensure_player(Call) ->
    case Call(erlang, whereis, [erm_mpv]) of
        Pid when is_pid(Pid) -> {ok, Pid};
        _ ->
            %% erm_mpv:show/0 starts a linked UI when absent. Give that process
            %% a supervisor parent, not a short-lived CLI connection worker.
            Spec = #{id => erm_mpv, start => {erm_mpv, start_link, []},
                     restart => temporary, shutdown => 5000,
                     type => worker, modules => [erm_mpv]},
            case Call(supervisor, start_child, [erm_sup, Spec]) of
                {error, already_present} ->
                    player_started(Call(supervisor, restart_child, [erm_sup, erm_mpv]));
                Result -> player_started(Result)
            end
    end.

player_started({ok, Pid}) when is_pid(Pid) -> {ok, Pid};
player_started({ok, Pid, _}) when is_pid(Pid) -> {ok, Pid};
player_started({error, {already_started, Pid}}) when is_pid(Pid) -> {ok, Pid};
player_started({error, _} = Error) -> Error;
player_started(_) -> {error, player_start_failed}.

options_map(Map) when is_map(Map) -> {ok, Map};
options_map(List) when is_list(List) ->
    try {ok, maps:from_list(List)} catch _:_ -> error end;
options_map(_) -> error.
