-module(erm_lens_theme_tests).
-include_lib("eunit/include/eunit.hrl").

empty_state_distinguishes_verification_and_network_test() ->
    Relay = #{<<"wss://example.com">> => #{state => ok}},
    {Verifier, _} = erm_lens_theme:empty(shorts, #{health => #{state => verifier_unavailable}}, Relay),
    ?assertEqual("Verification unavailable", Verifier),
    {Offline, _} = erm_lens_theme:empty(shorts, #{}, #{relay => #{state => error}}),
    ?assertEqual("Could not reach the relays", Offline),
    {Waiting, _} = erm_lens_theme:empty(shorts, #{}, #{relay => #{state => connecting}}),
    ?assertEqual("Finding your next discovery", Waiting),
    {Following, _} = erm_lens_theme:empty(following, #{}, Relay),
    ?assertEqual("Find your people", Following).

video_height_fits_small_and_large_viewports_test() ->
    ?assertEqual(385, erm_lens_theme:media_height(560, 336)),
    ?assertEqual(560, erm_lens_theme:media_height(900, 1200)),
    ?assertEqual(260, erm_lens_theme:media_height(300, 250)).

compact_layout_and_selected_tab_test() ->
    S = #{mode => shorts, ui_capabilities => #{lens_layout => true, scrolled => true}},
    Nodes = flatten_nodes(erm_lens_ui:lens_tree(S)),
    Buttons = [Opts || {button, _, Opts} <- Nodes],
    ?assert(length(Buttons) > 8),
    lists:foreach(fun(O) ->
        ?assertEqual(false, proplists:get_value(vexpand, O)),
        ?assertEqual(undefined, proplists:get_value(expand, O)),
        ?assert(proplists:get_value(min_height, O) =< 40),
        ?assertNotEqual(undefined, proplists:get_value(accessible_label, O))
    end, Buttons),
    {button, lens_shorts, Shorts} = lists:keyfind(lens_shorts, 2, Nodes),
    {button, lens_popular, Popular} = lists:keyfind(lens_popular, 2, Nodes),
    ?assertEqual(<<"lens-tab lens-tab-active">>, proplists:get_value(classes, Shorts)),
    ?assertEqual(<<"lens-tab">>, proplists:get_value(classes, Popular)),
    {scrolled, lens_scroll, Scroll} = lists:keyfind(lens_scroll, 2, Nodes),
    ?assertEqual(true, proplists:get_value(vexpand, Scroll)),
    {frame, lens_body, Body} = lists:keyfind(lens_body, 2, Nodes),
    ?assertEqual(640, proplists:get_value(max_width, Body)).

old_backend_uses_text_controls_test() ->
    Nodes = flatten_nodes(erm_lens_ui:lens_tree(#{mode => popular, ui_capabilities => #{}})),
    lists:foreach(fun({_, _, O}) ->
        ?assertEqual(undefined, proplists:get_value(icon_name, O)),
        ?assertEqual(undefined, proplists:get_value(max_width, O))
    end, Nodes),
    {button, lens_sound, Sound} = lists:keyfind(lens_sound, 2, Nodes),
    ?assertEqual("Unmute", proplists:get_value(label, Sound)).

audio_diagnostics_without_native_support_test() ->
    {ok, S} = erm_lens_ui:init(#{show_on_start => false}),
    erlang:cancel_timer(maps:get(timer, S)),
    ?assertMatch({reply, #{state := no_video}, _},
        erm_lens_ui:handle_call(audio_status, self(), S)),
    %% A stale/older native backend must not be queried for an unsupported
    %% property. No GTK server exists in this test.
    S1 = S#{active_video := 1, photos := #{1 => #{video => make_ref()}}},
    ?assertMatch({reply, #{state := unsupported_backend}, _},
        erm_lens_ui:handle_call(audio_status, self(), S1)).

flatten_nodes(Trees) -> lists:append([flatten_node(T) || T <- Trees]).
flatten_node({Type, Name, Options, Children}) -> [{Type, Name, Options} | flatten_nodes(Children)];
flatten_node({Type, Name, Options}) -> [{Type, Name, Options}].

native_controls_keep_toolbar_and_single_playback_consistent_test_() ->
    {setup, fun() ->
        {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, gs => #{test_mode => true}}),
        unlink(Sup), ok = gtknode4:await_ready(1000), Sup
    end, fun(Sup) ->
        Ref = monitor(process, Sup), exit(Sup, shutdown),
        receive {'DOWN', Ref, process, Sup, _} -> ok after 2000 -> error(cleanup_timeout) end
    end, fun(_) -> fun native_controls/0 end}.

native_controls() ->
    {ok, Init} = erm_lens_ui:init(#{show_on_start => true}),
    erlang:cancel_timer(maps:get(timer, Init)),
    S = Init#{ui_capabilities := #{video => true, scrolled => true, picture => true}},
    {ok, [Win]} = gtkgs:create_tree(gtkgs:server(), erm_lens_ui:lens_tree(S)),
    Post = fun(Id) -> #{id => Id, author => binary:copy(<<"a">>, 64), caption => <<"Fixture">>,
        likes => 0, comments => 0, reposts => 0, images => [],
        videos => [#{type => video, url => <<"https://example.com/a.mp4">>, mime => <<"video/mp4">>}]} end,
    S0 = erm_lens_ui:render(S#{window := Win, rows := [Post(1), Post(2)], snapshot_loaded := true}),
    ?assertEqual(S0, erm_lens_ui:action(previous, S0)),
    ?assertEqual(S0, erm_lens_ui:action(next, S0)),
    Photos = maps:map(fun(_, P) -> P#{ready => true, loaded => true, playing => false} end, maps:get(photos, S0)),
    V1 = maps:get(video, maps:get(1, Photos)), V2 = maps:get(video, maps:get(2, Photos)),
    Gen = maps:get(generation, S0),
    S1 = S0#{active_video := 1, photos := Photos},
    {noreply, S2} = erm_lens_ui:handle_info({gtkgs, V1, video_state, {video, Gen, 1},
        [#{playing => false, muted => true, changed => playing}]}, S1),
    ?assertEqual(true, maps:get(playback_paused, S2)),
    ?assertEqual("Play", binary_to_list(gtkgs:read(lens_play, label))),
    {noreply, S3} = erm_lens_ui:handle_info({gtkgs, V1, video_state, {video, Gen, 1},
        [#{playing => false, muted => false, changed => muted}]}, S2),
    ?assertEqual(true, maps:get(playback_paused, S3)),
    ?assertEqual(false, gtkgs:read(V2, muted)),
    ?assertEqual("Mute", binary_to_list(gtkgs:read(lens_sound, label))),
    S4 = erm_lens_ui:action(video_pause, S3),
    S4Muted = erm_lens_ui:action(video_mute, S4),
    {noreply, S5} = erm_lens_ui:handle_info({gtkgs, V2, video_state, {video, Gen, 2},
        [#{playing => true, muted => false, changed => playing}]}, S4Muted),
    ?assertEqual(1, maps:get(active_video, S5)),
    ?assertEqual(true, gtkgs:read(V1, muted)),
    ?assertEqual(true, gtkgs:read(V1, playing)),
    ?assertEqual(false, gtkgs:read(V2, playing)),
    ?assertEqual({noreply, S5}, erm_lens_ui:handle_info({gtkgs, V1, video_state, {video, Gen - 1, 1},
        [#{playing => false, muted => true}]}, S5)),
    ok = gtkgs:destroy(Win).
