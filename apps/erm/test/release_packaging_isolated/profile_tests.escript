#!/usr/bin/env escript
%%! -noshell
-mode(compile).

main([Source, Rebar, Temporary, Plugin]) ->
    try
        {ok, Sections} = escript:extract(Rebar, []),
        Archive = proplists:get_value(archive, Sections),
        true = is_binary(Archive),
        Runtime = filename:join(Temporary, "rebar-runtime"),
        ok = filelib:ensure_dir(filename:join(Runtime, "placeholder")),
        {ok, _} = zip:extract(Archive, [{cwd, Runtime}]),
        ok = code:add_paths(filelib:wildcard(filename:join([Runtime,"*","ebin"]))),
        Fixture = filename:join(Temporary, "project"),
        ok = filelib:ensure_dir(filename:join([Fixture,"apps","erm_user","placeholder"])),
        Parent = filename:join(Fixture, "rebar.config"),
        {ok, _} = file:copy(filename:join(Source,"rebar.config"), Parent),
        {ok, Original} = file:read_file(Parent),
        {ok, Raw} = file:consult(Parent),
        ok = file:set_cwd(Fixture),
        Adapter = filename:join([Source,"apps","erm","packaging","userspace","build.config.script"]),
        Default = rebar_state:apply_profiles(rebar_state:new(Raw), [prod]),
        check(default_release, {release,{damage,git},element(3,hd(releases(Default)))}, hd(releases(Default))),
        check(default_package_hook, "apps/damage/priv/pkg/postinst.d", pkg(postinst_d,Default)),
        check(default_package_unit, "apps/damage/priv/pkg/damage.service", pkg(systemd_unit,Default)),
        check(default_package_dependencies_unchanged,
            proplists:get_value(depends,proplists:get_value(pkg,Raw)), pkg(depends,Default)),
        ok = file:write_file(Parent ++ ".script", <<
            "true = filename:pathtype(SCRIPT) =:= absolute,\n"
            "true = filename:basename(SCRIPT) =:= \"rebar.config.script\",\n"
            "[{erm_parent_script_ran,true}|CONFIG].\n">>),
        true = os:putenv("ERM_USERSPACE_BUILD", "1"),
        User = state(Adapter,"erm_user",[prod,erm_user]),
        [{release,{erm_user,git},UserApps,_}] = releases(User),
        check(userspace_single_release, 1, length(releases(User))),
        check(userspace_yamerl_loaded, true, lists:member({yamerl,load},UserApps)),
        check(parent_script_binding, true, rebar_state:get(User,erm_parent_script_ran)),
        check(scoped_config_hook_guard, "1", os:getenv("ERM_USERSPACE_CONFIG_READY")),
        check(userspace_no_inherited_overlay, [],
            proplists:get_all_values(overlay,rebar_state:get(User,relx))),
        Packaged = state(Adapter,"erm-user",[prod,erm_user,erm_pkg]),
        package_hook_checks(Adapter,User,Packaged),
        [{release,{'erm-user',git},PackageApps}] = releases(Packaged),
        check(package_same_boot_goals, UserApps, PackageApps),
        check(package_single_release, 1, length(releases(Packaged))),
        check(package_directory_prefix, "/opt", pkg(install_prefix,Packaged)),
        check(package_unit_disabled, false, pkg(systemd_unit,Packaged)),
        check(package_user_disabled, "false", pkg(create_user,Packaged)),
        check(package_service_start_disabled, "false", pkg(auto_start,Packaged)),
        check(package_own_hook, "apps/erm/packaging/desktop/postinst.d", pkg(postinst_d,Packaged)),
        check(package_no_old_hooks, ["apps/erm/packaging/desktop/postinst.d"],
            proplists:get_all_values(postinst_d,rebar_state:get(Packaged,pkg))),
        check(package_no_old_unit, [false],
            proplists:get_all_values(systemd_unit,rebar_state:get(Packaged,pkg))),
        check(package_own_sysconfig, ["config/erm-user.sys.config"],
            proplists:get_all_values(sys_config,rebar_state:get(Packaged,relx))),
        check(automatic_staging_hook, ["sh apps/erm/packaging/userspace/stage-release.sh"],
            proplists:get_all_values(release,rebar_state:get(Packaged,post_hooks))),
        check(automatic_native_hook, true, lists:member(
            {compile,"sh apps/erm/packaging/userspace/build-native.sh"},
            rebar_state:get(Packaged,pre_hooks))),
        {ok, Original} = file:read_file(Parent),
        check(parent_unchanged, true, true),
        plugin_checks(Plugin,Raw,Packaged,Fixture),
        lens_checks(Adapter,Source),
        io:format("Rebar profile checks passed (~p).~n",[get(check_count)])
    catch
        C:R:S -> io:format(standard_error,"Release profile test failed: ~p:~p~n~p~n",[C,R,S]),halt(1)
    end;
main(_) -> halt(64).

%% Exercise the actual tracked link and app descriptor in a throwaway
%% umbrella. A release goal on its own cannot make relx discover an app.
lens_checks(Adapter,Source) ->
    Library = "apps/erm/packaging/userspace/nostrlib",
    Erl = filename:join([Library,"src","nostrlib_schnorr.erl"]),
    {ok,Link} = file:read_link(filename:join(Source,Erl)),
    ok = filelib:ensure_dir(Erl),
    ok = file:make_symlink(Link,Erl),
    Local = "apps/nosternity/src/nostrlib_schnorr.erl",
    ok = filelib:ensure_dir(Local),
    ok = file:write_file(Local,<<"-module(nostrlib_schnorr).\n">>),
    check(verifier_source_link,true,filelib:is_regular(Erl)),
    {ok,[{application,nostrlib,Spec}]} = file:consult(
        filename:join([Source,Library,"src","nostrlib.app.src"])),
    check(verifier_dependencies,[kernel,stdlib,crypto],proplists:get_value(applications,Spec)),
    check(verifier_no_service,undefined,proplists:get_value(mod,Spec)),
    Write = fun(AppDirs, Deps) ->
        ok = file:write_file("rebar.config",io_lib:format("~p.~n~p.~n",[
            {project_app_dirs,AppDirs},
            {profiles,[{erm_user,[{relx,[{release,{erm_user,"1"},[erm_user]}]}]},
                       {erm_pkg,[{deps,Deps},{relx,[{release,{'erm-user',"1"},[erm_user]}]}]}]}]))
    end,
    Dirs = fun(Name) ->
        true = os:putenv("ERM_USERSPACE_RELEASE",Name),
        proplists:get_value(project_app_dirs,rebar_config:consult_file(Adapter))
    end,
    Apps = ["apps/*"],
    Graph = "apps/erm/packaging/userspace/erm_pkg_graph",
    %% The graph app is always present. Only the fallback verifier is conditional.
    Fallback = Apps ++ [Library,Graph],
    Provided = Apps ++ [Graph],
    Write(Apps,[]),
    check(verifier_release_provider,Fallback,Dirs("erm_user")),
    check(verifier_package_provider,Fallback,Dirs("erm-user")),
    Write(Apps,[{nostrlib,"1.0.0"}]),
    check(verifier_package_pin,Provided,Dirs("erm-user")),
    check(verifier_inactive_profile,Fallback,Dirs("erm_user")),
    Write(Apps,[]),
    Checkout = "_checkouts/nostrlib/src/nostrlib.app.src",
    ok = filelib:ensure_dir(Checkout),
    ok = file:write_file(Checkout,<<>>),
    check(verifier_checkout_release,Provided,Dirs("erm_user")),
    check(verifier_checkout_package,Provided,Dirs("erm-user")),
    ok = file:delete(Checkout),
    Write([Graph|Apps],[]),
    check(existing_graph_release,[Graph|Apps] ++ [Library],Dirs("erm_user")),
    check(existing_graph_package,[Graph|Apps] ++ [Library],Dirs("erm-user")),
    Write(Apps,[]),
    ok = filelib:ensure_dir("apps/nostrlib/src/nostrlib.app.src"),
    ok = file:write_file("apps/nostrlib/src/nostrlib.app.src",<<>>),
    check(verifier_umbrella_provider,Provided,Dirs("erm_user")),
    check(verifier_umbrella_package,Provided,Dirs("erm-user")).

state(Adapter,Name,Profiles) ->
    true = os:putenv("ERM_USERSPACE_RELEASE",Name),
    Effective = rebar_config:consult_file(Adapter),
    rebar_state:apply_profiles(rebar_state:new(Effective),Profiles).

package_hook_checks(Adapter,User,Packaged) ->
    Lock = filename:absname("rebar.lock"),
    {error,enoent} = file:read_link_info(Lock),
    Write = fun(Ref) ->
        Pin = {<<"aebytecode">>,{git,"https://github.com/aeternity/aebytecode.git",{ref,Ref}},0},
        file:write_file(Lock,io_lib:format("~p.~n",[{"1.2.0",[Pin]}]))
    end,
    Overrides = fun(S) -> rebar_state:get(S,overrides,[]) end,
    Package = fun() -> Overrides(state(Adapter,"erm-user",[prod,erm_user,erm_pkg])) end,
    Old = Overrides(Packaged),
    Fix = {override,aebytecode,[{provider_hooks,[{post,[{compile,{default,escriptize}}]}]}]},
    try
        ok = Write("6bd6f82c70d800950ea1a2c70c364a4181ff5291"),
        check(package_escriptize_namespace,lists:sort([Fix|Old]),lists:sort(Package())),
        check(release_hooks_unchanged,Overrides(User),Overrides(state(Adapter,"erm_user",[prod,erm_user]))),
        Checkout = "_checkouts/aebytecode",
        ok = filelib:ensure_dir(Checkout),
        ok = file:make_dir(Checkout),
        try check(checkout_hooks_unchanged,Old,Package())
        after ok = file:del_dir(Checkout) end,
        ok = Write(lists:duplicate(40,$0)),
        check(other_pin_unchanged,Old,Package())
    after
        file:delete(Lock)
    end.

releases(State) ->
    [R || R <- rebar_state:get(State,relx), is_tuple(R), element(1,R) =:= release].
pkg(Key,State) -> proplists:get_value(Key,rebar_state:get(State,pkg)).
check(Name,Expected,Actual) ->
    case Actual =:= Expected of
        true ->
            put(check_count,case get(check_count) of undefined -> 1; N -> N+1 end),
            io:format("PASS ~p~n",[Name]);
        false -> error({check_failed,Name,Expected,Actual})
    end.

plugin_checks("",_,_,_) ->
    io:format("SKIP plugin API checks: set ERM_TEST_PKG_SOURCE to official rebar3_pkg_prv.erl.~n");
plugin_checks(Source,Raw,State,Fixture) ->
    Compile = compile:file(Source,[binary,export_all,return_errors,return_warnings]),
    Binary = case Compile of
        {ok,rebar3_pkg_prv,Bin} -> Bin;
        {ok,rebar3_pkg_prv,Bin,_} -> Bin;
        Error -> error({plugin_compile,Error})
    end,
    {module,rebar3_pkg_prv} = code:load_binary(rebar3_pkg_prv,Source,Binary),
    Naive = rebar_state:apply_profiles(rebar_state:new(Raw),[prod,erm_user,erm_pkg]),
    check(regression_raw_merge_selects_damage,{ok,damage},
        rebar3_pkg_prv:maybe_release_app_from_config(Naive)),
    check(plugin_release_selection,{ok,'erm-user'},
        rebar3_pkg_prv:maybe_release_app_from_config(State)),
    check(plugin_project_name,{'erm-user',undefined,"erm-user"},
        rebar3_pkg_prv:project_app(State,"prod+erm_user+erm_pkg")),
    Metadata = [{app,"erm-user"},{base_dir,filename:join(Fixture,"_build")},
                {version,"1.0.0"}|rebar_state:get(State,pkg)],
    Vars = rebar3_pkg_prv:meta_to_vars(Metadata),
    check(plugin_install_directory,"/opt/erm-user",rebar3_pkg_prv:package_install_dir(Vars)),
    Release = filename:join(Fixture,"release"),
    ok = file:make_dir(Release),
    check(plugin_release_only_payload,[Release ++ "/=/opt/erm-user"],
        rebar3_pkg_prv:fpm_inputs(Vars,Release,"/opt/erm-user")),
    ArchDependencies = rebar3_pkg_prv:plat_specs(Metadata,depends,arch),
    check(plugin_arch_terminal,true,lists:member("xterm",ArchDependencies)),
    check(plugin_arch_mpv,true,lists:member("mpv",ArchDependencies)),
    check(plugin_deb_mpv,true,lists:member("mpv",rebar3_pkg_prv:plat_specs(Metadata,depends,deb))),
    check(plugin_rpm_mpv,true,lists:member("mpv",rebar3_pkg_prv:plat_specs(Metadata,depends,rpm))),
    lists:foreach(fun({Target,Expected}) ->
        check({plugin_display_dependencies,Target}, [], Expected --
            rebar3_pkg_prv:plat_specs(Metadata,depends,Target))
        end,
        [{arch,["xorg-xrandr","xorg-xinput","xorg-setxkbmap"]},
         {deb,["x11-xserver-utils","x11-xkb-utils","xinput"]},
         {rpm,["xrandr","xinput","setxkbmap"]}]),
    lists:foreach(fun({Platform,RadioPackages}) ->
        check({apitor_runtime,Platform},[],RadioPackages --
            rebar3_pkg_prv:plat_specs(Metadata,depends,Platform))
        end,
        [{arch,["bluez","polkit","polkit-gnome"]},
         {deb,["bluez","polkitd","lxqt-policykit"]},
         {rpm,["bluez","polkit","lxqt-policykit"]}]),
    check(plugin_arch_cli_escript,true,lists:member("erlang-core",ArchDependencies)),
    check(plugin_no_damage_dependencies,[],ArchDependencies --
        ["bash","coreutils","util-linux","systemd","herbstluftwm","tmux","xterm","greetd","mpv",
         "erlang-core","bluez","polkit","polkit-gnome",
         "python","dbus","xorg-server","xf86-input-libinput","xorg-xauth","xorg-xdpyinfo",
         "xorg-xrandr","xorg-xinput","xorg-setxkbmap","gtk4",
         "libshumate","libx11","libxcb","openssl","ncurses","zlib","gcc-libs"]).
