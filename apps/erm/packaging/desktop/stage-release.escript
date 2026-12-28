#!/usr/bin/env escript
%%! -noshell
%% Add launch assets after relx, without replacing the parent build profile.
-include_lib("kernel/include/file.hrl").

main([Release0, Source0]) ->
    try
        Release = filename:absname(Release0),
        Source = filename:absname(Source0),
        {ok, Data} = file:read_file(filename:join([Release, "releases", "start_erl.data"])),
        [Erts, Vsn] = string:lexemes(binary_to_list(Data), " \t\r\n"),
        true = safe_component(Erts), true = safe_component(Vsn),
        %% Validate before writing generated files: no source-tree link or
        %% accidentally retained runtime cookie may become public package data.
        %% relx may refresh lib/erm-*/priv while retaining bin/elocate.
        %% Only preflight can defer this specific missing build output.
        Alias = filename:join([Release,"bin","elocate"]),
        Pending = [Old || {_,missing_elocate,Old} <- release_entries(Release,Alias)],
        required(filename:join([Release, "releases", Vsn, "start_clean.boot"])),
        clean_boot(Release, Vsn),
        required_executable(filename:join([Release, "erts-" ++ Erts, "bin", "erlexec"])),
        required_executable(filename:join([Release, "erts-" ++ Erts, "bin", "beam.smp"])),
        required_executable(filename:join([Release, "erts-" ++ Erts, "bin", "run_erl"])),
        required_executable(filename:join([Release, "erts-" ++ Erts, "bin", "to_erl"])),
        required_executable(filename:join([Release, "bin", "erm-user"])),
        required(filename:join([Release, "share", "erm-user", "systemd", "user", "erm-user.service"])),
        [Erm] = filelib:wildcard(filename:join([Release, "lib", "erm-*", "ebin", "erm.app"])),
        Ebin = filename:dirname(Erm),
        Priv = filename:join(filename:dirname(Ebin), "priv"),
        required(filename:join(Priv, "menu.css")),
        required(filename:join(Priv, "portal.css")),
        required(filename:join([Priv, "applications", "erm-desk.desktop"])),
        required(filename:join([Priv, "applications", "erm-robotics.desktop"])),
        lists:foreach(fun(Name) -> required(filename:join([Priv, "desk", Name])) end,
            ["main.py", "files.py", "scenery.py", "controls.py", "art.py", "style.css"]),
        lists:foreach(fun(M) -> required(filename:join(Ebin, M ++ ".beam")) end,
            ["erm_desktop", "erm_dm_sup", "erm_dm_switch", "erm_dm_session_host", "erm_tmux", "tmux_py",
             "erm_desk", "erm_desk_weather",
             "erm_menu", "erm_menu_session", "erm_menu_exec", "erm_menu_model", "erm_menu_view", "erm_menu_x11",
             "erm_window_layout", "erm_appmenu", "erm_clipmenu", "erm_passmenu",
             "erm_panel_kdeconnect", "erm_panel_devices", "erm_panel_file",
             "erm_panel_wifi", "erm_panel_wifi_ui", "erm_panel_wifi_nm", "erm_panel_wifi_scan",
             "erm_panel_keyboard", "erm_panel_sup", "erm_panel_hlwm", "erm_panel_x11", "erm_panel_x11_wire",
             "erm_portal", "erm_portal_backend", "erm_portal_files",
             "erm_portal_dialog", "erm_portal_view", "erm_portal_x11",
             "erm_panel_dbus", "erm_panel_dbus_wire",
             "erm_mpv", "erm_mpv_proc", "erm_mpv_service",
             "erm_theme", "erm_appearance",
             "erm_shop", "erm_shop_ui", "erm_shop_model", "erm_shop_store",
             "erm_shop_catalogue", "erm_shop_catalogue_http", "erm_shop_off", "erm_shop_off_bulk", "erm_shop_estimate",
             "erm_shop_woocommerce", "erm_shop_cln", "erm_shop_rest", "erm_shop_qr",
             "erm_gym_editor", "erm_gym_planner",
             "erm_gym", "erm_gym_ui", "erm_gym_session", "erm_gym_store", "erm_gym_program", "gymapp_gtkgs",
             "erm_shot", "erm_shot_x11", "erm_shot_export",
             "erm_cli", "erm_cli_server", "erm_cli_apps", "erm_locate",
             "erm_locate_watch", "erm_locate_schedule"]),
        required(filename:join([Priv, "applications", "erm-workbench.desktop"])),
        required(filename:join([Priv, "applications", "erm-locate.desktop"])),
        case filelib:wildcard(filename:join([Release,"lib","erm_pkg_graph-*","ebin","ecai_locate.beam"])) of
            [_] -> ok;
            _ -> error(missing_or_ambiguous_ecai_locate_client)
        end,
        required(filename:join([Priv, "applications", "erm-gym.desktop"])),
        required(filename:join([Priv, "erm_gym", "gym.css"])),
        required(filename:join([Priv, "applications", "erm-appearance.desktop"])),
        required(filename:join([Priv, "applications", "erm-shop.desktop"])),
        required(filename:join([Priv,"shop","off-au.jsonl"])),
        required(filename:join([Priv,"shop","woocommerce-au.json"])),
        lists:foreach(fun(Name) -> required(filename:join([Priv,"shop",Name ++ ".svg"])) end,
            ["mug","notebook","tote","cap","print","flask"]),
        required_executable(filename:join(Priv, "erm_greetd_auth")),
        required_executable(filename:join(Priv, "erm_tty_owner")),
        required_executable(filename:join([Priv, "bin", "gtknode4"])),
        required_executable(filename:join([Priv, "bin", "erm_tmux_server"])),
        Herbst = filename:join(Priv, "herbstluftwm"),
        required_executable(filename:join(Herbst, "autostart")),
        lists:foreach(fun(Name) ->
            required_executable(filename:join([Herbst, "bin", Name])) end,
            ["display-layout", "erm-switch-lock", "session-menu", "term.sh", "focus-term.sh", "focus-tag.sh",
             "window-index", "erm-menu", "erm-desk", "x11-env", "screenshot.sh"]),
        required(filename:join([Herbst, "lib", "common.sh"])),
        lists:foreach(fun(Name) ->
            required(filename:join([Herbst, "conf.d", Name ++ ".sh"])) end,
            ["00-platform", "10-environment", "20-behaviour", "30-theme", "40-tags",
             "50-keybindings", "60-rules", "70-monitors", "80-session", "90-services"]),
        lists:foreach(fun(Name) -> required(filename:join([Priv,"tmux",Name])) end,
            ["outer.conf", "inner.conf", "common.conf", "configs/default.yml"]),
        verify_boot(Release, Vsn, Ebin),
        Package = filename:join([Source, "apps", "erm", "packaging"]),
        Desktop = filename:join(Package, "desktop"),
        UserPackage = filename:join(Package, "userspace"),
        Share = filename:join([Release, "share", "erm-desktop"]),
        UserShare = filename:join([Release, "share", "erm-user"]),
        lists:foreach(fun(Name) -> copy(filename:join(Desktop, Name),
            filename:join(Share, Name), 8#755) end,
            ["install.sh", "erm_greeter", "erm_session", "erm-cli-cleanup"]),
        copy(filename:join(Desktop, "erm-desktop"), filename:join([Release,"bin","erm-desktop"]), 8#755),
        copy(filename:join([Herbst,"bin","session-menu"]),
             filename:join([Release,"bin","erm-session-menu"]), 8#755),
        copy(filename:join([Herbst,"bin","erm-menu"]),
             filename:join([Release,"bin","erm-menu"]), 8#755),
        copy(filename:join([Herbst,"bin","erm-desk"]),
             filename:join([Release,"bin","erm-desk"]), 8#755),
        copy(filename:join([Priv,"applications","erm-desk.desktop"]),
             filename:join(Share,"erm-desk.desktop"), 8#644),
        copy(filename:join([Priv,"applications","erm-robotics.desktop"]),
             filename:join(Share,"erm-robotics.desktop"), 8#644),
        copy(filename:join([Herbst,"bin","screenshot.sh"]),
             filename:join([Release,"bin","erm-shot"]), 8#755),
        lists:foreach(fun(Name) -> copy(filename:join(Desktop, Name),
            filename:join([Release,"bin",Name]), 8#755) end,
            ["erm-setup", "erm-login-manager"]),
        lists:foreach(fun(Name) -> copy(filename:join(UserPackage, Name),
            filename:join([Release,"bin",Name]), 8#755) end,
            ["erm", "erm-user", "erm-session", "erm-session-ready"]),
        relative_link("erm", filename:join([Release,"bin","erm-shell"])),
        %% An ERM-only release has no ecai application. Both the CLI and
        %% the supervised watcher use the same helper under ERM's priv.
        stage_locate(filename:join([Source,"apps","ecai"]), filename:join(Priv,"locate")),
        elocate_link(elocate_target(filename:basename(filename:dirname(Priv))), Alias, Pending),
        copy(filename:join(UserPackage,"install.sh"), filename:join(UserShare,"install.sh"), 8#755),
        lists:foreach(fun(Name) -> copy(filename:join(UserPackage,Name),
            filename:join([UserShare,"systemd","user",Name]),8#644) end,
            ["erm-user.service", "erm-panel.service"]),
        lists:foreach(fun(Name) -> copy(filename:join(UserPackage,Name),
            filename:join(UserShare,Name),8#644) end,
            ["erm-autostart.desktop", "erm-herbstluftwm.desktop"]),
        copy(filename:join([Desktop,"postinst.d","40-erm-setup.sh"]),
            filename:join([Share,"postinst.d","40-erm-setup.sh"]), 8#755),
        %% rebar3_pkg copies these hooks into the release root after staging.
        %% Stage our hook here too so its directory is included in the upgrade
        %% permission manifest even when pacman retains an old private mode.
        copy(filename:join([Desktop,"postinst.d","40-erm-setup.sh"]),
            filename:join([Release,"postinst.d","40-erm-setup.sh"]), 8#755),
        copy(filename:join(Priv, "erm_tty_owner"), filename:join([Release,"bin","erm-tty-owner"]), 8#755),
        lists:foreach(fun(Name) -> copy(filename:join([Package,"sysconfig",Name]),
            filename:join(Share,Name), 8#644) end, ["greeter.config","session-host.config"]),
        copy(filename:join([Package,"greetd","config.toml"]), filename:join(Share,"greetd.toml"), 8#644),
        copy(filename:join([Package,"greetd","switch.toml"]), filename:join(Share,"greetd-switch.toml"), 8#644),
        lists:foreach(fun(Name) -> copy(filename:join(Desktop,Name), filename:join(Share,Name),8#644) end,
            ["check-switch-vt.py", "erm-greeter.sysusers", "erm-greeter.tmpfiles", "greetd-erm.conf",
             "erm-greetd-switch.service", "erm-session.target", "user.config.example",
             "erm.portal", "erm-portals.conf", "org.freedesktop.impl.portal.desktop.erm.service",
             "xdg-desktop-portal-erm.service", "org.damagebdd.erm.apitor.policy"]),
        copy(filename:join([Source,"apps","erm","doc","erm_display_manager.md"]),
             filename:join(Share,"README.md"), 8#644),
        copy(filename:join([Source,"apps","erm","doc","tmux-workspaces.md"]),
             filename:join(Share,"tmux-workspaces.md"), 8#644),
        copy(filename:join([Source,"apps","erm","doc","erm_shell_mpv.md"]),
             filename:join(UserShare,"shell-and-media.md"), 8#644),
        copy(filename:join([Source,"apps","erm","doc","erm_cli.md"]),
             filename:join(UserShare,"cli.md"), 8#644),
        copy(filename:join([Source,"apps","erm","doc","erm_shop.md"]),
             filename:join(UserShare,"erm_shop.md"), 8#644),
        lists:foreach(fun(Name) ->
            copy(filename:join([Source,"apps","erm","doc",Name]),filename:join(UserShare,Name),8#644)
        end, ["erm_workbench.md","erm_work_node.md","erm_work_ecai.md","erm_codex.md"]),
        copy(filename:join([Source,"apps","erm","doc","erm_appearance.md"]),
             filename:join(UserShare,"erm_appearance.md"), 8#644),
        copy(filename:join([Source,"apps","erm","doc","ecai_robotics_lab.md"]),
             filename:join(UserShare,"ecai_robotics_lab.md"), 8#644),
        copy(filename:join([Source,"apps","erm","doc","erm_gym.md"]),
             filename:join(UserShare,"erm_gym.md"), 8#644),
        copy(filename:join([Source,"apps","erm","tools","erm_gym_import.py"]),
             filename:join(UserShare,"erm_gym_import.py"), 8#755),
        copy(filename:join(UserPackage,"README.md"), filename:join(UserShare,"README.md"), 8#644),
        write_public_directories(Release),
        normalize_release_modes(Release),
        io:format("ECAI Desktop entries and assets verified and staged.~n")
    catch
        C:R -> io:format(standard_error,"Desktop staging failed: ~p:~p~n",[C,R]), halt(1)
    end;
main(_) -> io:format(standard_error,"usage: stage-release.escript RELEASE SOURCE_ROOT~n",[]), halt(64).

stage_locate(App, Dest) ->
    Target = filename:join(Dest,"elocate"),
    Builder = filename:join([App,"scripts","build_locate.escript"]),
    required(Builder),
    Port = open_port({spawn_executable,os:find_executable("escript")},
                     [exit_status, binary, {args, [Builder, "--output", Target]}]),
    locate_build_result(Port),
    required_executable(Target).

locate_build_result(Port) ->
    receive
        {Port,{data,Data}} -> io:put_chars(Data), locate_build_result(Port);
        {Port,{exit_status,0}} -> ok;
        {Port,{exit_status,Code}} -> error({native_elocate_build_failed,Code})
    end.

verify_boot(Release, Vsn, Ebin) ->
    case filelib:wildcard(filename:join([Release,"lib","yamerl-*","ebin","yamerl.app"])) of
        [_] ->
            {ok,[{script,_,Instructions}]} = file:consult(filename:join([Release,"releases",Vsn,"start.script"])),
            Preloaded = lists:append([Mods || {primLoad,Mods} <- Instructions]),
            verify_workbench(Ebin, Preloaded),
            case lists:member(yamerl_constr,Preloaded) of
                true -> verify_robotics(Ebin, Preloaded);
                false -> error({yamerl_not_in_boot, "Add {yamerl, load} to the erm_user relx release goals"})
            end;
        [] -> error({missing_yamerl, "Add {yamerl, load} to the erm_user relx release goals"});
        _ -> error(ambiguous_yamerl_versions)
    end.

%% The desktop VM is embedded. Finding files in priv alone cannot establish
%% that the launcher can start the lab or reach the supervised Bluetooth UI.
verify_robotics(Ebin, Preloaded) ->
    lists:foreach(fun(M) ->
        required(filename:join(Ebin, atom_to_list(M) ++ ".beam")),
        lists:member(M, Preloaded) orelse error({robotics_module_missing_from_boot,M})
    end, [erm_launcher_catalog,erm_robotics_sup,erm_robotics_app,erm_robotics_view,
          erm_robotics_kit,erm_robotics_trial,erm_robotics_journal,erm_robotics_live,
          erm_robotics_link]).

%% Desktop-only staging can have a minimal boot graph. A userspace build
%% or any release carrying the CLI must contain the entire Workbench.
verify_workbench(Ebin, Preloaded) ->
    case os:getenv("ERM_USERSPACE_BUILD") =:= "1" orelse lists:member(erm_cli, Preloaded)
         orelse filelib:wildcard("erm_work*.beam", Ebin) =/= [] of
        true ->
            lists:foreach(fun(M) -> required(filename:join(Ebin, M ++ ".beam")) end,
                ["erm_workbench", "erm_work_visual", "erm_work_visual_model",
                 "erm_work_feedback", "erm_work_feedback_ui", "erm_work_feedback_ecai",
                 "erm_work_ecai", "erm_work", "erm_work_os",
                 "erm_work_git", "erm_work_store", "erm_work_legacy", "erm_work_flow", "erm_work_release",
                 "erm_work_batch", "erm_work_merge_memory", "erm_work_recheck",
                 "erm_work_resolution", "erm_work_chunks", "erm_work_line_diff",
                 "erm_work_chunk_review", "erm_work_chunk_brief", "erm_work_diff_color",
                 "erm_work_change_summary", "erm_work_patch_view",
                 "erm_work_inbox", "erm_work_info", "erm_work_trust", "erm_work_deps",
                 "erm_work_verify", "erm_work_eunit_guard", "erm_work_pool", "erm_work_semantic", "erm_work_auto", "erm_work_watch",
                 "erm_work_pilot", "erm_work_pilot_worker", "erm_work_pilot_merge", "erm_work_pilot_codex",
                 "erm_work_codex", "erm_codex_port", "erm_codex_session", "erm_codex_sup",
                 "erm_codex_store", "erm_chat", "erm_chat_codex",
                 "erm_work_support", "erm_chat_api", "erm_chat_markdown"]),
            required(filename:join([filename:dirname(Ebin), "priv", "chat", "chat.css"])),
            %% The user's desktop starts embedded. A CLI upgrade alone
            %% must never disguise a missing node-side supervisor.
            lists:foreach(fun(M) ->
                required(filename:join(Ebin, atom_to_list(M) ++ ".beam")),
                lists:member(M, Preloaded) orelse error({work_module_missing_from_boot,M})
            end, [erm_work_sup,erm_work_control,erm_work_service,erm_work_poller,erm_work_worker,
                  erm_work_build_cache]),
            %% The CLI and desktop need the same ECAI codec and merge modules.
            %% Require a single implementation of each module on the boot path.
            Lib = filename:dirname(filename:dirname(Ebin)),
            lists:foreach(fun(M) ->
                case filelib:wildcard("*/ebin/" ++ atom_to_list(M) ++ ".beam", Lib) of
                    [_] ->
                        case lists:member(M, Preloaded) of
                            true -> ok;
                            false -> error({merge_module_missing_from_boot, M})
                        end;
                    _ -> error({missing_or_ambiguous_merge_module, M})
                end
            end, [ecai_semantic_merge, ecai_merge_forms, ecai_merge_clauses, ecai_merge_structured,
                  ecai_index_job_codec]);
        false -> ok
    end.

clean_boot(Release,Vsn) ->
    Directory = filename:join([Release,"releases",Vsn]),
    {ok,Bytes} = file:read_file(filename:join(Directory,"start_clean.boot")),
    {script,Name,Instructions} = binary_to_term(Bytes),
    %% A standard clean boot can invoke c:erlangrc. Remove that one hook so
    %% neither a home nor XDG .erlang file executes before authentication.
    Minimal = [I || I <- Instructions, I =/= {apply,{c,erlangrc,[]}}],
    Started = [App || {apply,{application,F,[App|_]}} <- Minimal,
                      F =:= start_boot orelse F =:= start],
    [] = Started -- [kernel,stdlib],
    Script = {script,Name,Minimal},
    Boot = filename:join(Directory,"desktop_clean.boot"),
    Text = filename:join(Directory,"desktop_clean.script"),
    ok = file:write_file(Boot,term_to_binary(Script)),
    ok = file:change_mode(Boot,8#644),
    ok = file:write_file(Text,io_lib:format("~tp.~n",[Script])),
    ok = file:change_mode(Text,8#644).
required(Path) -> case filelib:is_regular(Path) of true -> ok; false -> error({missing,Path}) end.
required_executable(Path) ->
    required(Path),
    case file:read_file_info(Path) of
        {ok, #file_info{mode = Mode}} when (Mode band 8#111) =/= 0 -> ok;
        {ok, _} -> error({not_executable,Path});
        {error,Reason} -> error({unreadable,Path,Reason})
    end.
copy(From,To,Mode) ->
    ok = filelib:ensure_dir(To), {ok,_} = file:copy(From,To), ok = file:change_mode(To,Mode).

elocate_target(App) ->
    filename:join(["..","lib",App,"priv","locate","elocate"]).

managed_elocate(Target) ->
    case filename:split(Target) of
        ["..","lib","erm-" ++ Vsn,"priv","locate","elocate"] ->
            safe_component(Vsn) andalso Target =:= elocate_target("erm-" ++ Vsn);
        _ -> false
    end.

%% Rebuilding repairs the current version in place. For a version change,
%% recheck the old link after a successful build before retiring it.
elocate_link(Target, Path, [Old]) when Old =/= Target ->
    case {file:read_link(Path),file:read_file_info(Path)} of
        {{ok,Old},{error,enoent}} ->
            ok = file:delete(Path),
            ok = file:make_symlink(Target,Path);
        _ -> error({conflicting_command_alias,Path})
    end;
elocate_link(Target, Path, _) ->
    relative_link(Target, Path).

relative_link(Target, Path) ->
    case file:read_link_info(Path) of
        {error,enoent} -> ok = file:make_symlink(Target,Path);
        {ok,#file_info{type=symlink}} ->
            case file:read_link(Path) of
                {ok,Target} -> ok;
                _ -> error({conflicting_command_alias,Path})
            end;
        _ -> error({conflicting_command_alias,Path})
    end.

%% Pacman preserves existing directory permissions during upgrades. Record
%% the directories of the validated package payload, so post-install can
%% migrate only those paths rather than chmod arbitrary installed data.
write_public_directories(Release) ->
    Root = filename:split(Release),
    Paths = [public_relative_directory(Root,Path) ||
                {Path,directory,_} <- release_entries(Release)],
    Names = ["." | lists:usort(Paths -- ["."])],
    Manifest = filename:join([Release,"share","erm-desktop","public-directories.manifest"]),
    case file:read_link_info(Manifest) of
        {error,enoent} -> ok;
        {ok,#file_info{type=regular,links=1}} -> ok;
        _ -> error({invalid_directory_manifest,Manifest})
    end,
    Bytes = unicode:characters_to_binary([[Name,$\n] || Name <- Names]),
    true = is_binary(Bytes),
    ok = file:write_file(Manifest,Bytes),
    ok = file:change_mode(Manifest,8#644).

public_relative_directory(Root,Path) ->
    Parts = lists:nthtail(length(Root),filename:split(Path)),
    case Parts of
        [] -> ".";
        _ ->
            true = lists:all(fun(Part) ->
                Part =/= [] andalso Part =/= "." andalso Part =/= ".." andalso
                lists:all(fun(C) -> C >= 32 andalso C =/= 127 end,Part)
            end,Parts),
            string:join(Parts,"/")
    end.

%% This is the immutable, publicly readable release payload. Per-user config,
%% credentials, cookies and logs live outside it. A build launched from ERM
%% inherits UMask=0077; copying that mode into a root-owned package prevents
%% both the greeter and the desktop user from traversing/reading the runtime.
%% Normalize the complete selected payload, including cached relx output.
%% First collect and validate every entry so a bad link cannot cause chmod
%% outside this release or leave a partially normalized payload on failure.
normalize_release_modes(Release) ->
    Entries = release_entries(Release),
    lists:foreach(fun
        ({Path, directory, _}) -> ok = file:change_mode(Path,8#755);
        ({Path, regular, Mode}) ->
            Public = case Mode band 8#111 of 0 -> 8#644; _ -> 8#755 end,
            ok = file:change_mode(Path,Public);
        ({_, symlink, _}) -> ok
    end, Entries).

release_entries(Release) ->
    release_entries(Release,none).

release_entries(Release,Recoverable) ->
    {ok,#file_info{type=directory}} = file:read_link_info(Release),
    release_entries(Release,Release,".",Recoverable).

release_entries(Release,Path,Relative,Recoverable) ->
    case filename:basename(Path) of
        ".erlang.cookie" -> error({runtime_cookie_in_release,Path});
        _ -> ok
    end,
    case file:read_link_info(Path) of
        {ok,#file_info{type=directory,mode=Mode}} ->
            {ok,Names} = file:list_dir(Path),
            [{Path,directory,Mode} | lists:append([
                release_entries(Release,filename:join(Path,Name),
                    filename:join(Relative,Name),Recoverable) || Name <- lists:sort(Names)])];
        {ok,#file_info{type=regular,mode=Mode,links=1}} -> [{Path,regular,Mode}];
        {ok,#file_info{type=regular}} -> error({shared_hardlink_in_release,Path});
        {ok,#file_info{type=symlink,mode=Mode}} ->
            {ok,Target} = file:read_link(Path),
            case filename:pathtype(Target) =:= relative andalso
                 filelib:safe_relative_path(Relative,Release) =/= unsafe of
                true ->
                    case file:read_file_info(Path) of
                        {ok,#file_info{type=Type}} when Type =:= regular; Type =:= directory ->
                            [{Path,symlink,Mode}];
                        {error,enoent} when Path =:= Recoverable ->
                            managed_elocate(Target) orelse error({invalid_release_symlink,Path}),
                            [{Path,missing_elocate,Target}];
                        _ -> error({invalid_release_symlink,Path})
                    end;
                false -> error({external_release_symlink,Path})
            end;
        {ok,#file_info{type=Type}} -> error({unsupported_release_entry,Path,Type});
        {error,Reason} -> error({unreadable_release_entry,Path,Reason})
    end.
safe_component(S) when is_list(S), S =/= [] ->
    S =/= "." andalso S =/= ".." andalso lists:all(fun(C) ->
        (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse lists:member(C,"._+-") end,S);
safe_component(_) -> false.
