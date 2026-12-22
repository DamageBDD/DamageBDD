-module(whisper_trigger_ui_tests).
-include_lib("eunit/include/eunit.hrl").

offline_settings_round_trip_test_() ->
    {setup, fun setup/0, fun cleanup/1, {timeout, 15, fun round_trip/0}}.

%% Rebar can run this test in the umbrella VM. Never read or update the
%% developer's voice.config, which takes precedence over application defaults.
setup() ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"), "erm-voice-ui-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Config = os:getenv("XDG_CONFIG_HOME"),
    Old = [{K, application:get_env(erm, K)} || K <- [whisper_trigger, dj_session, log_to_file, voice_notes]],
    ok = file:make_dir(Root),
    true = os:putenv("XDG_CONFIG_HOME", Root),
    {Root, Config, Old}.

cleanup({Root, Config, Old}) ->
    lists:foreach(fun({K, undefined}) -> application:unset_env(erm, K);
                     ({K, {ok, V}}) -> application:set_env(erm, K, V) end, Old),
    case Config of
        false -> os:unsetenv("XDG_CONFIG_HOME");
        _ -> os:putenv("XDG_CONFIG_HOME", Config)
    end,
    ok = file:del_dir_r(Root).

round_trip() ->
    %% Exercise the real GTKGS event protocol, form, resolver and preference file.
    application:set_env(erm, whisper_trigger, #{enabled => false,
        trigger_phrases => ["computer"], model => "/legacy/wake.bin"}),
    application:set_env(erm, dj_session, #{voice => #{whisper_model => "/legacy/dj.bin"}}),
    application:set_env(erm, voice_notes, #{}),
    application:set_env(erm, log_to_file, false),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake}),
    unlink(Sup),
    try
        ok = gtknode4:await_ready(1000),
        ok = whisper_trigger_ui:show_settings(),
        #{page := settings, window := W} = whisper_trigger_ui:status(),
        Nodes = maps:from_list(widgets(W)),
        ?assertEqual(true, prop(Nodes, apply_voice_settings, enable)),
        ?assertEqual(<<"/legacy/dj.bin">>, prop(Nodes, model_entry, text)),
        Wake = maps:get(trigger_entry, Nodes),
        ok = gtkgs:config(Wake, [{text, "   "}]),
        click(Nodes, apply_voice_settings),
        wait(fun() -> prop(Nodes, feedback_label, text) =:= <<"Enter a wake phrase.">> end),
        ok = gtkgs:config(Wake, [{text, "HELLO ERM, morning DJ"}]),
        ok = whisper_trigger_ui:refresh(),
        ?assertEqual(<<"HELLO ERM, morning DJ">>, prop(Nodes, trigger_entry, text)),
        click(Nodes, apply_voice_settings),
        wait(fun() -> prop(Nodes, feedback_label, text) =:= <<"Voice settings saved.">> end),
        {ok, #{trigger_phrases := [<<"HELLO ERM">>, <<"morning DJ">>],
               enabled := false}} = erm_voice_settings:get(),
        {ok, #{model := "/legacy/wake.bin"}} = erm_voice_settings:trigger_options(),
        ok = gtkgs:inject(maps:get(backend_picker, Nodes), select, #{index => 0}),
        ok = whisper_trigger_ui:refresh(),
        ?assertEqual(<<"Voice settings saved.">>, prop(Nodes, feedback_label, text)),
        ?assertEqual(true, prop(Nodes, whisper_paths, show)),
        ok = gtkgs:config(Wake, [{text, "!!!"}]),
        click(Nodes, apply_voice_settings),
        wait(fun() -> prop(Nodes, feedback_label, text) =:=
            <<"Enter one or more wake phrases containing letters or numbers.">> end),
        ?assertEqual(<<"!!!">>, prop(Nodes, trigger_entry, text)),
        {ok, #{trigger_phrases := [<<"HELLO ERM">>, <<"morning DJ">>]}} = erm_voice_settings:get(),
        click(Nodes, wake_toggle),
        wait(fun() -> prop(Nodes, wake_toggle, label) =:= <<"Wake listening on">> end),
        {ok, #{enabled := false}} = erm_voice_settings:get(),
        ok = gtkgs:inject(maps:get(backend_picker, Nodes), select, #{index => 2}),
        wait(fun() -> prop(Nodes, wake_fields, show) =:= false end),
        ?assertEqual(true, prop(Nodes, open_voice_training, show)),
        ?assertEqual(false, prop(Nodes, stream_fields, show)),
        ok = gtkgs:config(Wake, [{text, "never overwrite the trained wake"}]),
        click(Nodes, apply_voice_settings),
        wait(fun() -> {ok, S} = erm_voice_settings:get(), maps:get(backend, S) =:= phrases end),
        ok = whisper_trigger_ui:stop(),
        ok = whisper_trigger_ui:show_settings(),
        #{window := Reopened} = whisper_trigger_ui:status(),
        NewNodes = maps:from_list(widgets(Reopened)),
        ?assertEqual(2, prop(NewNodes, backend_picker, selected_index)),
        ?assertEqual(<<"Wake listening on">>, prop(NewNodes, wake_toggle, label)),
        ok = gtkgs:inject(maps:get(backend_picker, NewNodes), select, #{index => 1}),
        wait(fun() -> prop(NewNodes, wake_fields, show) end),
        ?assertEqual(false, prop(NewNodes, open_voice_training, show)),
        ?assertEqual(false, prop(NewNodes, stream_fields, show)),
        ?assertEqual(undefined, whereis(whisper_trigger_srv))
    after
        whisper_trigger_ui:stop(),
        gen_server:stop(Sup)
    end.

widgets(Ref) ->
    [{gtkgs:read(Ref, name), Ref} |
     lists:append([widgets(C) || C <- gtkgs:read(Ref, children)])].

click(Nodes, Name) -> gtkgs:inject(maps:get(Name, Nodes), click, #{}).
prop(Nodes, Name, Key) -> gtkgs:read(maps:get(Name, Nodes), Key).
wait(Fun) -> wait(Fun, 200).
wait(_, 0) -> error(ui_event_timeout);
wait(Fun, N) ->
    case Fun() of true -> ok; false -> timer:sleep(5), wait(Fun, N - 1) end.
