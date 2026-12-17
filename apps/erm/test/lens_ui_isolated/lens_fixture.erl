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
    {ok, Config} = erm_lens_config:normalize(#{show_on_start => false,
        autoplay => os:getenv("LENS_AUTOPLAY") =/= "false",
        muted_video => os:getenv("LENS_MUTED") =/= "false"}),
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
        "snapshot\n" ->
            sys:replace_state(Ui, fun(S) ->
                Photos = maps:get(photos, S, #{}),
                Report = #{
                    rows => [maps:get(id, P) || P <- maps:get(rows, S, [])],
                    photos => lists:sort(maps:keys(Photos)),
                    video_order => maps:get(video_order, S, []),
                    active => nullable(maps:get(active_video, S, undefined)),
                    paused => maps:get(playback_paused, S, false),
                    muted => maps:get(video_muted, S, true),
                    skipped => maps:get(skipped_videos, S, 0),
                    blocked => maps:get(playback_blocked, S, undefined) =/= undefined,
                    widgets => [#{id => Id, native_id => gtkgs:read(maps:get(video, P), native_id),
                                  loaded => maps:get(loaded, P, false),
                                  ready => maps:get(native_ready, P, false)}
                                || {Id, P} <- maps:to_list(Photos), maps:get(video, P, undefined) =/= undefined]},
                write_json("ui-snapshot.json", Report), S
            end),
            commands(Ui);
        "release_failure\n" ->
            ok = gen_server:call(erm_lens_media, release_failure), commands(Ui);
        "refresh\n" ->
            sys:replace_state(Ui, fun(S) -> erm_lens_ui:action(refresh, S) end), commands(Ui);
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

nullable(undefined) -> null;
nullable(Value) -> Value.

write_json(Name, Report) ->
    {ok, Json} = erm_lens_codec:encode(Report),
    Path = filename:join(os:getenv("LENS_CAPTURE_DIR"), Name),
    ok = file:write_file(Path ++ ".new", Json),
    ok = file:rename(Path ++ ".new", Path).

init(erm_lens_media) -> {ok, #{pending => #{}}};
init(Name) -> {ok, Name}.
handle_call(release_failure, _, S = #{pending := Pending}) ->
    maps:foreach(fun({Key, To}, _) -> media_reply(Key, To, broken) end, Pending),
    {reply, ok, S#{pending := #{}}};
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
handle_cast({request, Key, _Media, To, _Priority}, S = #{pending := Pending}) ->
    N = binary_to_integer(element(2, Key), 16),
    case {os:getenv("LENS_SCENE"), N} of
        {"bad_prefix", Bad} when Bad =< 2 -> media_reply(Key, To, broken), {noreply, S};
        {"bad_prefix_paused", Bad} when Bad =< 2 -> media_reply(Key, To, broken), {noreply, S};
        {"all_bad", _} -> media_reply(Key, To, broken), {noreply, S};
        {"preload_error", 2} -> {noreply, S#{pending := Pending#{{Key, To} => true}}};
        _ -> media_reply(Key, To, good), {noreply, S}
    end;
handle_cast(_, S) -> {noreply, S}.

media_reply(Key, To, Kind) ->
    Env = case Kind of good -> "LENS_VIDEO"; broken -> "LENS_BROKEN_VIDEO" end,
    To ! {lens_media, Key, {ok, list_to_binary(os:getenv(Env))}}.

posts() ->
    case os:getenv("LENS_SCENE") of
        "empty" -> [];
        "verifier_unavailable" -> [];
        "bad_prefix" -> [post(1), post(2), post(3), post(4)];
        "bad_prefix_paused" -> [post(1), post(2), post(3), post(4)];
        _ -> [post(1), post(2), post(3)]
    end.
post(N) ->
    Id = list_to_binary(io_lib:format("~64.16.0b", [N])),
    #{id => Id, author => binary:copy(<<"a">>, 64),
      caption => <<"A moment in motion. Generated test footage for Lens layout validation.">>,
      likes => 128, comments => 12, reposts => 4, images => [],
      videos => [#{url => iolist_to_binary(["https://example.invalid/lens-fixture-", integer_to_list(N), ".mp4"]),
                   type => video, mime => <<"video/mp4">>, duration => 6,
                   width => 540, height => 960}], media_type => video, short_form => true}.
