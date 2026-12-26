-module(erm_unified_tmux_tests).
-include_lib("eunit/include/eunit.hrl").

system_service_menu_test() ->
    Key = "ERM_UNIFIED_SESSION",
    Old = os:getenv(Key),
    try
        true = os:putenv(Key, "1"),
        [{submenu, {apps, _}, Apps}, {submenu, {logs, _}, Logs} | _] = erm_tray:default_menu(),
        ?assert(lists:keymember(open_dashboard, 1, Apps)),
        ?assertEqual([{open_robotics,"ECAI Robotics Lab"}], [E || {open_robotics,_}=E <- Apps]),
        ?assertMatch([{{logs, erm}, _}], Logs),
        lists:foreach(fun(Action) ->
            ?assertNot(lists:keymember(Action, 1, Apps)),
            ?assertEqual({error, system_service}, erm_tray:dispatch(Action, undefined))
        end, [{Op, App} || Op <- [app_start, app_stop], App <- [damage, ecai]])
    after
        case Old of false -> os:unsetenv(Key); _ -> os:putenv(Key, Old) end
    end.

legacy_damage_pane_test() ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"),
                         "erm-tmux-" ++ os:getpid() ++ "-" ++
                         integer_to_list(erlang:unique_integer([positive]))),
    Key = "ERM_UNIFIED_SESSION",
    Old = os:getenv(Key),
    ok = file:make_dir(Root),
    try
        Marker = filename:join([Root, "apps", "damage", "src", "damage.app.src"]),
        ok = filelib:ensure_dir(Marker),
        ok = file:write_file(Marker, <<>>),
        Pane = #{command => "rebar3 shell", directory => Root},
        true = os:putenv(Key, "1"),
        ?assertEqual(undefined, tmux_py:pane_command(Pane)),
        ?assertEqual(undefined, tmux_py:pane_command(Pane#{command => "  rebar3\tshell "})),
        ?assertEqual("rebar3 compile", tmux_py:pane_command(Pane#{command => "rebar3 compile"})),
        ?assertEqual("rebar3 shell", tmux_py:pane_command(Pane#{directory => filename:dirname(Marker)})),
        os:unsetenv(Key),
        ?assert(string:find(tmux_py:pane_command(Pane), "erm_damage_shell") =/= nomatch)
    after
        case Old of false -> os:unsetenv(Key); _ -> os:putenv(Key, Old) end,
        file:del_dir_r(Root)
    end.

phone_default_test() ->
    Key = "ERM_DEVICE_PROFILE",
    Profile = os:getenv(Key),
    Config = application:get_env(erm, tmux),
    try
        application:unset_env(erm, tmux),
        true = os:putenv(Key, "pinephone"),
        ?assertEqual(false, maps:get(enabled, erm_tmux:options())),
        application:set_env(erm, tmux, #{enabled => true}),
        ?assertEqual(true, maps:get(enabled, erm_tmux:options())),
        application:unset_env(erm, tmux),
        true = os:putenv(Key, "desktop"),
        ?assertEqual(auto, maps:get(enabled, erm_tmux:options()))
    after
        case Profile of false -> os:unsetenv(Key); _ -> os:putenv(Key, Profile) end,
        case Config of
            undefined -> application:unset_env(erm, tmux);
            {ok, Value} -> application:set_env(erm, tmux, Value)
        end
    end.
