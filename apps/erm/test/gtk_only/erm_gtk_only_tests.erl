-module(erm_gtk_only_tests).
-ifdef(ERM_GTK_ONLY_TEST).
-include_lib("eunit/include/eunit.hrl").

no_toolkit_imports_test() ->
    Dir = filename:dirname(code:which(?MODULE)),
    Beams = filelib:wildcard(filename:join(Dir, "*.beam")),
    ?assert(length(Beams) > 20),
    lists:foreach(fun(File) ->
        {ok, {Mod, [{imports, Imports}]}} = beam_lib:chunks(File, [imports]),
        ?assertEqual({Mod, []}, {Mod, [I || I = {M, _, _} <- Imports,
                                         lists:prefix("wx", atom_to_list(M))]})
    end, Beams).

headless_test() ->
    ?assertEqual([], erm_sup:desktop_specs()),
    ?assertEqual({error, erm_sup_not_running}, erm_gtk_session:ensure_ready()),
    ?assertEqual(undefined, erm:ask_password("No terminal")),
    ?assertEqual(ok, erm_app:stop(undefined)),
    ?assertEqual(undefined, whereis(gtkgs)),
    ?assertEqual(false, code:is_loaded(wx)).

desktop_workers_test() ->
    Ids = fun() -> [maps:get(id, S) || S <- erm_sup:desktop_specs()] end,
    try
        os:putenv("WAYLAND_DISPLAY", "test-wayland"),
        application:set_env(erm, media_enabled, false),
        ?assertEqual([], Ids()),
        os:putenv("DISPLAY", ":99"),
        ?assertEqual([hlwm_events, erm_dpms], Ids()),
        application:set_env(erm, media_enabled, true),
        ?assertEqual([hlwm_events, erm_dpms, erm_media_autoplay], Ids())
    after
        os:unsetenv("DISPLAY"),
        os:unsetenv("WAYLAND_DISPLAY"),
        application:unset_env(erm, media_enabled)
    end.

reuse_renderer_test() ->
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake}),
    unlink(Sup),
    try
        ok = erm_gtk_session:ensure_ready(),
        Server = whereis(gtkgs),
        ?assert(is_pid(Server)),
        {ok, _} = erm_nostr_client:show(),
        {ok, _} = nosternity_gui:show(),
        ok = erm_nostr_client:close(),
        ok = nosternity_gui:close(),
        ?assertEqual(ok, erm_gtk_session:ensure_ready()),
        ?assertEqual(Server, whereis(gtkgs)),
        ?assertEqual(false, code:is_loaded(wx))
    after
        gen_server:stop(Sup)
    end.

catch_value_semantics_are_preserved_test() ->
    ?assertEqual(result, erm_otp_compat:catch_value(fun() -> result end)),
    ?assertEqual(thrown, erm_otp_compat:catch_value(fun() -> throw(thrown) end)),
    ?assertEqual({'EXIT', stopped}, erm_otp_compat:catch_value(fun() -> exit(stopped) end)),
    ?assertMatch({'EXIT', {badarg, [_|_]}},
        erm_otp_compat:catch_value(fun() -> error(badarg) end)).

-endif.
