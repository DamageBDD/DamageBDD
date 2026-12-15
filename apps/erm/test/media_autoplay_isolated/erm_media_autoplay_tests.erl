-module(erm_media_autoplay_tests).
-include_lib("eunit/include/eunit.hrl").
-include("erm_playlist.hrl").

fresh_queue_joins_scan_test() ->
    Track = #track{id = 1, path = "/music/new.flac"},
    with_state([], [Track], [idle()], fun(Path) ->
        ?assertMatch({reply, ok, _}, invoke(Path)),
        ?assertEqual([status, scan, status, {load, Path}], get(autoplay_events)),
        ?assertEqual({ok, <<"#EXTM3U\n/music/new.flac\n">>}, file:read_file(Path))
    end).

saved_progression_keeps_order_without_waiting_for_scan_test() ->
    Tracks = [#track{id = 7, path = "/music/current.flac"},
              #track{id = 2, path = "/music/next.flac"}],
    with_state(Tracks, [], [idle()], fun(Path) ->
        ?assertMatch({reply, ok, _}, invoke(Path)),
        ?assertEqual([status, status, {load, Path}], get(autoplay_events)),
        ?assertEqual({ok, <<"#EXTM3U\n/music/current.flac\n/music/next.flac\n">>},
                     file:read_file(Path))
    end).

live_mpv_does_not_wait_for_or_load_scan_test() ->
    Track = #track{id = 1, path = "/music/current.flac"},
    with_state([Track], [], [playing()], fun(Path) ->
        ?assertMatch({reply, ok, _}, invoke(Path)),
        ?assertEqual([status, {sync, <<"/music/current.flac">>}], get(autoplay_events)),
        ?assertEqual(false, filelib:is_regular(Path))
    end).

bootstrap_import_keeps_local_tracks_and_excludes_staged_catalog_audio_test() ->
    Current = <<"/music/current.flac">>,
    Key = binary:copy(<<"A">>,64),
    Root = filename:join(os:getenv("ERM_AUTOPLAY_TMP"),"ecdj-tracks-v1"),
    Dir = filename:join(Root,binary_to_list(Key)),
    Managed = filename:join(Dir,"audio.mp3"),
    Local = <<"/music/ecdj-tracks-v1/",Key/binary,"/audio.mp3">>,
    ok = filelib:ensure_dir(Managed),
    Marker = #{version=>1,tracks=>[#{local_path=>Managed,cache_root=>Root,id=>Key}]},
    ok = file:write_file(filename:join(Dir,"manifest.term"),term_to_binary(Marker)),
    with_state([], [], [playing()], fun(Path) ->
        put(autoplay_mpv_entries, [#{<<"filename">>=>P} || P <- [Current,Managed,Local]]),
        ?assertMatch({reply, ok, _}, invoke(Path)),
        ?assertEqual([status, {import,[Current,Local],Current}], get(autoplay_events))
    end).

mpv_started_during_scan_is_preserved_test() ->
    Track = #track{id = 1, path = "/music/new.flac"},
    with_state([], [Track], [idle(), playing()], fun(Path) ->
        ?assertMatch({reply, ok, _}, invoke(Path)),
        ?assertEqual([status, scan, status, {sync, <<"/music/current.flac">>}],
                     get(autoplay_events))
    end).

idle() -> #{idle_active => true}.
playing() -> #{path => <<"/music/current.flac">>, idle_active => false}.
invoke(Path) ->
    erm_media_autoplay:handle_call(play_default, {self(), make_ref()},
                                  {st, Path, 5000, 2000}).

with_state(Tracks, Scanned, Statuses, Fun) ->
    Path = filename:join(os:getenv("ERM_AUTOPLAY_TMP"),
        "queue-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".m3u8"),
    true = register(playlist, self()),
    put(autoplay_tracks, Tracks), put(autoplay_scanned_tracks, Scanned),
    put(autoplay_statuses, Statuses), put(autoplay_events, []),
    try Fun(Path)
    after
        unregister(playlist), file:delete(Path),
        lists:foreach(fun erase/1, [autoplay_tracks, autoplay_scanned_tracks,
                                   autoplay_statuses, autoplay_events, autoplay_mpv_entries])
    end.
