%% No relays, signatures or wallet operations: deterministic UI service data.
-module(lens_fixture).
-behaviour(gen_server).
-export([main/0, init/1, handle_call/3, handle_cast/2]).

main() ->
    logger:set_primary_config(level, notice),
    logger:add_handler(lens_test_log, logger_std_h,
        #{level => all, filter_default => log, config => #{type => standard_io}}),
    application:set_env(erm, log_to_file, false),
    process_flag(trap_exit, true),
    {ok, _} = application:ensure_all_started(crypto),
    lists:foreach(fun(Name) -> {ok, _} = gen_server:start_link({local, Name}, ?MODULE, Name, []) end,
                  [erm_lens_feed, erm_lens_sync, erm_lens_media]),
    {ok, _} = gtknode4_sup:start_link(#{mode => local_cnode,
        port => #{executable => os:getenv("LENS_NATIVE"), use_erm_display => false}}),
    ok = gtknode4:await_ready(15000),
    {ok, Config} = erm_lens_config:normalize(#{show_on_start => false}),
    {ok, Ui} = erm_lens_ui:start_link(Config),
    {ok, visible} = erm_lens_ui:show(),
    [_ | _] = gtkgs:stylesheets(),
    Width = list_to_integer(os:getenv("LENS_WIDTH")),
    Height = list_to_integer(os:getenv("LENS_HEIGHT")),
    sys:replace_state(Ui, fun(S) ->
        ok = gtkgs:config(lens_window, [{width, Width}, {height, Height}]),
        ok = file:write_file(filename:join(os:getenv("LENS_CAPTURE_DIR"), "play-control.txt"),
                            integer_to_binary(gtkgs:read(lens_play, native_id))),
        ok = file:write_file(filename:join(os:getenv("LENS_CAPTURE_DIR"), "sound-control.txt"),
                            integer_to_binary(gtkgs:read(lens_sound, native_id))), S
    end),
    io:format("LENS_READY~n"),
    commands(Ui).

commands(Ui) ->
    case io:get_line("") of
        eof -> halt();
        "quit\n" -> halt();
        "status\n" -> io:format("LENS_STATUS ~p~n", [erm_lens_ui:status()]), commands(Ui);
        "audio_status\n" ->
            Report = erm_lens_ui:audio_status(),
            {ok, Json} = erm_lens_codec:encode(Report#{state := atom_to_binary(maps:get(state, Report))}),
            Path = filename:join(os:getenv("LENS_CAPTURE_DIR"), "audio-status.json"),
            ok = file:write_file(Path ++ ".new", Json),
            ok = file:rename(Path ++ ".new", Path),
            commands(Ui);
        "pause\n" ->
            sys:replace_state(Ui, fun(S) -> erm_lens_ui:action(video_pause, S) end),
            io:format("LENS_OK~n"), commands(Ui);
        "scroll\n" ->
            sys:replace_state(Ui, fun(S) ->
                H = gtkgs:read(lens_scroll, viewport_height),
                ok = gtkgs:config(lens_scroll, [{scroll_y, H}]), S end),
            io:format("LENS_OK~n"), commands(Ui);
        _ -> commands(Ui)
    end.

init(Name) -> {ok, Name}.
handle_call({snapshot, _}, _, S) -> {reply, posts(), S};
handle_call(status, _, erm_lens_feed = S) ->
    Health = case os:getenv("LENS_SCENE") of
        "verifier_unavailable" -> #{state => verifier_unavailable};
        _ -> #{state => ready}
    end,
    {reply, #{events => length(posts()), rejected => 0, revision => 1,
              epoch => fixture, health => Health}, S};
handle_call(status, _, erm_lens_sync = S) -> {reply, #{}, S};
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast({request, Key, _Media, To, _Priority}, S) ->
    To ! {lens_media, Key, {ok, list_to_binary(os:getenv("LENS_VIDEO"))}}, {noreply, S};
handle_cast(_, S) -> {noreply, S}.

posts() ->
    case os:getenv("LENS_SCENE") of
        "empty" -> [];
        "verifier_unavailable" -> [];
        _ -> [post(1), post(2), post(3)]
    end.
post(N) ->
    Id = list_to_binary(io_lib:format("~64.16.0b", [N])),
    #{id => Id, author => binary:copy(<<"a">>, 64),
      caption => <<"A moment in motion. Generated test footage for Lens layout validation.">>,
      likes => 128, comments => 12, reposts => 4, images => [],
      videos => [#{url => <<"https://example.invalid/lens-fixture.mp4">>,
                   type => video, mime => <<"video/mp4">>, duration => 6,
                   width => 540, height => 960}], media_type => video, short_form => true}.
