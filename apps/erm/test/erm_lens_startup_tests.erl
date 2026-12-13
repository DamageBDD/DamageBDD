-module(erm_lens_startup_tests).
-include_lib("eunit/include/eunit.hrl").

desktop_autostart_test() ->
    with_display("DISPLAY", ":99", fun() ->
        ?assertEqual(run, erm_sup:gtknode4_run_decision(#{})),
        ?assertEqual(disabled, erm_sup:gtknode4_run_decision(#{enabled => false})),
        {ok, C} = erm_lens_config:normalize(#{}),
        ?assertEqual(true, maps:get(enabled, C)),
        ?assertEqual(true, maps:get(show_on_start, C)),
        ?assertEqual(shorts, maps:get(feed_mode, C))
    end).

headless_skips_native_ui_test() ->
    with_display("DISPLAY", false, fun() ->
        with_display("WAYLAND_DISPLAY", false, fun() ->
            with_display("MIR_SOCKET", false, fun() ->
                ?assertEqual(headless, erm_sup:gtknode4_run_decision(#{})),
                ?assertEqual(run, erm_sup:gtknode4_run_decision(#{allow_headless => true})),
                ?assertEqual(disabled, erm_sup:gtknode4_run_decision(#{enabled => false}))
            end)
        end)
    end).

explicit_lens_opt_out_test() ->
    {ok, C} = erm_lens_config:normalize(#{enabled => false, show_on_start => false}),
    ?assertEqual(false, maps:get(enabled, C)),
    ?assertEqual(false, maps:get(show_on_start, C)),
    ?assertEqual({error, disabled}, erm_lens:start_standalone(C)).

with_display(Key, Value, Fun) ->
    Old = os:getenv(Key),
    set_display(Key, Value),
    try Fun() after set_display(Key, Old) end.

set_display(Key, false) -> os:unsetenv(Key);
set_display(Key, Value) -> os:putenv(Key, Value).
