-module(erm_inherited_session_tests).
-include_lib("eunit/include/eunit.hrl").

inherited_lifecycle_test_() ->
    {timeout, 30, [
        {"existing DM display and authority survive ERM logout", fun inherited_logout/0},
        {"runtime failure leaves inherited display and authority intact", fun runtime_failure/0},
        {"invalid inherited credentials fail before WM or user runtime starts", fun invalid_authority/0},
        {"WM launch failure cannot remove inherited authority", fun missing_wm/0}
    ]}.

inherited_logout() -> with_case("ready", fun(External, XA) ->
    {ok, Sup} = erm_dm_sup:start_link(session_host),
    wait_running(80),
    ?assertMatch(#{xorg_owned := false, xorg_alive := false, wm_alive := true}, erm_dm_session_host:status()),
    ?assertEqual(os:getpid(), os:getenv("ERM_SESSION_OWNER_PID")),
    ?assert(length(os:getenv("ERM_SESSION_OWNER_START")) > 0),
    ok = erm_dm_session_host:stop(),
    wait_down(Sup),
    assert_inherited_intact(External, XA),
    ?assertNotEqual(nomatch, binary:match(events(), <<"\"kind\": \"wm-stop\"">>)),
    ?assertNotEqual(nomatch, binary:match(events(), <<"ERM_SESSION_OWNER_START">>))
end).

runtime_failure() -> with_case("unit-failure", fun(External, XA) ->
    {ok, Sup} = erm_dm_sup:start_link(session_host),
    wait_down(Sup),
    assert_inherited_intact(External, XA),
    ?assertNotEqual(nomatch, binary:match(events(), <<"\"stop\", \"erm-user.service\"">>))
end).

invalid_authority() -> with_case("ready", fun(External, XA) ->
    ok = file:change_mode(XA, 8#644),
    {ok, Sup} = erm_dm_sup:start_link(session_host),
    wait_down(Sup),
    ?assert(is_list(erlang:port_info(External))),
    ?assertEqual({ok, <<"inherited cookie fixture">>}, file:read_file(XA)),
    ?assertEqual(<<>>, events())
end).

missing_wm() -> with_case("ready", fun(External, XA) ->
    Dm = application:get_env(erm, display_manager, #{}),
    [Session] = maps:get(sessions, Dm),
    application:set_env(erm, display_manager,
        Dm#{sessions => [Session#{command => path("missing-herbstluftwm")}]}),
    {ok, Sup} = erm_dm_sup:start_link(session_host),
    wait_down(Sup),
    assert_inherited_intact(External, XA),
    ?assertEqual(nomatch, binary:match(events(), <<"\"kind\": \"wm-start\"">>))
end).

assert_inherited_intact(External, XA) ->
    ?assert(is_list(erlang:port_info(External))),
    ?assertEqual({ok, <<"inherited cookie fixture">>}, file:read_file(XA)),
    ?assertEqual(nomatch, binary:match(events(), <<"\"kind\": \"xorg-start\"">>)),
    ?assertEqual(nomatch, binary:match(events(), <<"\"kind\": \"xorg-stop\"">>)),
    ?assertEqual(nomatch, binary:match(events(), <<"\"kind\": \"xauth\"">>)).

with_case(Mode, Fun) ->
    process_flag(trap_exit, true),
    {ok, _} = application:ensure_all_started(crypto),
    Runtime = path("runtime"),
    _ = file:make_dir(Runtime),
    ok = file:change_mode(Runtime, 8#700),
    lists:foreach(fun(Name) -> file:delete(path(Name)) end, ["events", "ready", "logout"]),
    ok = file:write_file(path("mode"), Mode),
    XA = filename:join(Runtime, "inherited-authority"),
    ok = file:write_file(XA, <<"inherited cookie fixture">>),
    ok = file:change_mode(XA, 8#600),
    Auto = path("autostart"),
    ok = file:write_file(Auto, <<"#!/bin/sh\nexit 0\n">>),
    os:putenv("DISPLAY", ":59998"),
    os:putenv("XAUTHORITY", XA),
    os:putenv("XDG_RUNTIME_DIR", Runtime),
    os:putenv("XDG_SESSION_ID", "inherited-test"),
    os:putenv("HOME", Runtime),
    os:putenv("ERM_SESSION_ID", "herbstluftwm"),
    os:unsetenv("ERM_MANAGED_SESSION"),
    application:set_env(erm, display, [{x11, [{probe_commands, ["xdpyinfo"]}, {probe_timeout_ms, 500}]}]),
    application:set_env(erm, display_manager, #{mode => session_host, display_source => inherited,
        default_session => "herbstluftwm", herbstluftwm_autostart => Auto, wm_ready_timeout_ms => 1000,
        sessions => [#{id => "herbstluftwm", command => filename:join([path("bin"), "herbstluftwm"]),
                      desktop => "herbstluftwm"}]}),
    External = open_port({spawn_executable, os:find_executable("python3")},
        [binary, exit_status, {args, ["-c", "import time; time.sleep(30)"]}]),
    try Fun(External, XA) after
        case whereis(erm_dm_sup) of undefined -> ok; Pid -> catch gen_server:stop(Pid, normal, 10000) end,
        erm_dm_ops:stop_port(External)
    end.

path(Name) -> filename:join(os:getenv("ERM_DM_TEST_ROOT"), Name).
events() -> case file:read_file(path("events")) of {ok, B} -> B; _ -> <<>> end.
wait_running(0) -> error(session_not_ready);
wait_running(N) ->
    case catch erm_dm_session_host:status() of
        #{phase := running} -> ok;
        _ -> timer:sleep(25), wait_running(N - 1)
    end.
wait_down(Pid) ->
    Ref = monitor(process, Pid),
    receive {'DOWN', Ref, process, Pid, _} -> ok after 10000 -> error(session_did_not_stop) end.
