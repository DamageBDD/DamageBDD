%% A private VM, temporary XDG directories and the actual Python subprocess.
-module(erm_locate_watch_tests).
-include_lib("eunit/include/eunit.hrl").
-ifdef(ERM_LOCATE_ISOLATED).
-export([init/1]).

%% Exclude unrelated login, sound and display services from the test supervisor.
init([]) ->
    Child = #{id => erm_optional_services, start => {erm_optional_services, start_link, []}},
    {ok, {#{strategy => one_for_one, intensity => 10, period => 10}, [Child]}}.

lifecycle_test_() -> {timeout, 45, fun lifecycle/0}.

lifecycle() ->
    ok = application:set_env(erm, gtknode4, #{enabled => false}),
    ok = application:set_env(erm, lens, #{enabled => false}),
    Root = filename:join(os:getenv("XDG_STATE_HOME"), "Watched files"),
    File = filename:join(Root, "watched.erl"),
    ok = filelib:ensure_dir(File),
    {ok, _} = ecai_locate:index(Root, #{hash => true}),
    {ok, Sup} = supervisor:start_link({local, erm_sup}, ?MODULE, []),
    unlink(Sup),
    try
        %% No graphical session, no automatic scans. Exercise the user service
        %% path separately from the two pre-login and development contexts.
        ok = erm_locate_watch:sync(scheduled),
        true = os:putenv("ERM_USER_SERVICE", "1"),
        lists:foreach(fun(Mode) ->
            application:set_env(erm, display_manager, Mode),
            ?assertEqual(ok, erm_locate_watch:sync(scheduled))
        end, [#{mode => greeter}, [{mode, session_host}]]),
        application:unset_env(erm, display_manager),
        application:set_env(erm, enabled, false),
        ?assertEqual(ok, erm_locate_watch:sync(scheduled)),
        application:unset_env(erm, enabled),
        persistent_term:put({erm, damage_dev_shell}, true),
        ?assertEqual(ok, erm_locate_watch:sync(scheduled)),
        persistent_term:erase({erm, damage_dev_shell}),
        %% Exercise the actual scheduled bootstrap, even on a slow host.
        whereis(erm_optional_services) ! reconcile,
        wait(fun() -> scans() >= 1 end),
        #{state := running, interval := 300, reason := <<"startup">>, count := 1,
          errors := 0, scans := 1} = status(),
        ?assertEqual(undefined, whereis(erm_locate)),
        Owner = whereis(erm_locate_watch),
        P = port(),
        ?assertMatch({ok, Owner}, erm_locate_watch:sync(scheduled)),
        ?assertEqual(1, scans()),
        ?assertMatch(#{locate := {ok, Owner}, gtknode4 := ok, lens := ok,
                       share := ok, subsonic := ok}, erm_sup:sync_optional()),
        wait(fun() -> scans() >= 2 end),
        ?assertEqual(<<"reload">>, maps:get(reason, status())),
        ?assertEqual(P, port()),
        ok = file:write_file(File, <<"version one">>),
        wait(fun() -> maps:get(reason, status()) =:= <<"event">> end),
        ?assertMatch({ok, #{<<"results">> := [#{<<"sha256">> := <<_:64/binary>>}]}},
                     ecai_locate:search("watched.erl")),
        schedule(),
        conflict(),
        %% A helper that exits unexpectedly is replaced by the same OTP owner.
        Old = port(),
        ActiveOwner = whereis(erm_locate_watch),
        true = erlang:port_command(Old, <<"stop\n">>),
        wait(fun() -> state() =:= running andalso port() =/= Old end),
        ?assertEqual(ActiveOwner, whereis(erm_locate_watch)),
        Final = port(),
        ok = gen_server:stop(Sup),
        ?assertEqual(undefined, whereis(erm_locate_watch)),
        ?assertEqual(undefined, erlang:port_info(Final)),
        %% Prove that shutdown released the actual cross-process lock.
        standalone(fun() -> ok end)
    after
        persistent_term:erase({erm, damage_dev_shell}),
        try gen_server:stop(Sup) catch exit:noproc -> ok end,
        os:unsetenv("ERM_USER_SERVICE")
    end.

schedule() ->
    C = #{enabled => true, interval => 1, rescan_at => <<"03:15">>},
    ok = erm_locate_watch:configure(C),
    wait(fun() -> state() =:= running andalso maps:get(reason, status()) =:= <<"interval">> end),
    P = port(),
    ?assertEqual({ok, C}, erm_locate_schedule:load()),
    [?assertEqual({error, invalid_schedule}, erm_locate_watch:configure(Invalid))
        || Invalid <- [C#{interval := 0}, C#{interval := 86401}, C#{enabled := 1},
                       C#{rescan_at := <<"23:60">>}, C#{rescan_at := <<"24:00">>},
                       C#{extra => 1}]],
    ?assertEqual({ok, C}, erm_locate_schedule:load()),
    Config = erm_locate_schedule:path(),
    ok = file:write_file(Config, <<"{">>),
    ?assertEqual({error, invalid_schedule}, erm_locate_watch:reload()),
    ?assertEqual(P, port()),
    ?assertMatch(#{interval := 1, state := running}, status()),
    Off = C#{enabled := false},
    ok = erm_locate_schedule:save(Off),
    ok = erm_locate_watch:reload(),
    wait(fun() -> state() =:= disabled end),
    ?assertEqual(undefined, port()),
    ok = supervisor:terminate_child(erm_sup, erm_locate_watch),
    {ok, _} = supervisor:restart_child(erm_sup, erm_locate_watch),
    wait(fun() -> state() =:= disabled end),
    ?assertEqual({ok, Off}, erm_locate_schedule:load()),
    ok = supervisor:terminate_child(erm_sup, erm_locate_watch),
    ok = file:write_file(Config, <<"{}">>),
    {ok, _} = supervisor:restart_child(erm_sup, erm_locate_watch),
    wait(fun() -> state() =:= error end),
    ?assertEqual(undefined, port()),
    ok = erm_locate_watch:configure(Off).

conflict() ->
    standalone(fun() ->
        ok = erm_locate_watch:configure(erm_locate_schedule:defaults()),
        wait(fun() -> state() =:= external end),
        ?assertEqual(undefined, port())
    end),
    ok = erm_locate_watch:reload(),
    wait(fun() -> state() =:= running andalso scans() > 0 end).

standalone(F) ->
    {ok, Other} = ecai_locate:open_watch(300, <<>>),
    try
        receive
            {Other, {data, {eol, Line}}} -> ?assertMatch(#{<<"event">> := <<"ready">>}, json:decode(Line))
        after 4000 -> error(watcher_start_timeout) end,
        F()
    after
        try erlang:port_command(Other, <<"stop\n">>) catch error:badarg -> ok end,
        receive {Other, {exit_status, _}} -> ok after 4000 -> error(watcher_stop_timeout) end
    end.

port() -> maps:get(port, sys:get_state(erm_locate_watch)).
status() -> erm_locate_watch:status().
scans() -> maps:get(scans, status(), 0).
state() -> maps:get(state, status()).
wait(F) -> wait(F, 250).
wait(_, 0) -> error({timeout, status()});
wait(F, N) ->
    case F() of true -> ok; false -> timer:sleep(20), wait(F, N - 1) end.
-endif.
