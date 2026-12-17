%%% Offline worker scheduling tests; no actual downloads or GTK processes.
-module(erm_lens_video_media_tests).
-include_lib("eunit/include/eunit.hrl").

video() -> #{type => video, url => <<"https://example.com/clip.mp4">>, mime => <<"video/mp4">>}.
image() -> #{url => <<"https://example.com/image.png">>}.
state() -> #{config => #{}, active => #{}, queue => queue:new()}.

helper_failure_codes_stay_machine_readable_test() ->
    lists:foreach(fun(Code) ->
        {ok, Data} = erm_lens_codec:encode(#{<<"error">> => Code}),
        ?assertEqual({error, Code}, erm_lens_media:decoder_reply(1, Data))
    end, [<<"ffmpeg_unavailable">>, <<"ffprobe_unavailable">>,
          <<"video_decode_failed">>, <<"video_decode_timeout">>, <<"video_http_status_404">>,
          <<"local_storage_unavailable">>]).

unknown_helper_failure_details_are_redacted_test() ->
    lists:foreach(fun(Code) ->
        {ok, Data} = erm_lens_codec:encode(#{<<"error">> => Code}),
        ?assertEqual({error, <<"media_decoder_failed">>}, erm_lens_media:decoder_reply(1, Data))
    end, [<<"https://example.com/clip?secret=hidden">>, <<"video_http_status_999">>,
          <<"video_http_status_404 /private/cache/file">>]).

busy() -> (state())#{active := maps:from_list([
    {make_ref(), #{key => {0, N, 1}, to => self(), type => video}}
    || N <- lists:seq(1, 3)])}.

foreground_is_queued_before_preloads_test() ->
    K1 = {1, one, 1}, K2 = {1, two, 1},
    {noreply, S1} = erm_lens_media:handle_cast({request, K1, video(), self(), preload}, busy()),
    {noreply, S2} = erm_lens_media:handle_cast({request, K2, video(), self(), active}, S1),
    ?assertEqual([K2, K1], [K || {K, _, _} <- queue:to_list(maps:get(queue, S2))]).

queued_preload_can_be_promoted_without_duplication_test() ->
    Keys = [{1, N, 1} || N <- lists:seq(1, 3)],
    S0 = (busy())#{queue := queue:from_list([{K, video(), self()} || K <- Keys])},
    {noreply, S1} = erm_lens_media:handle_cast({request, lists:last(Keys), video(), self(), active}, S0),
    ?assertEqual([lists:last(Keys) | lists:sublist(Keys, 2)],
        [K || {K, _, _} <- queue:to_list(maps:get(queue, S1))]).

horizon_retains_only_requested_videos_and_preserves_images_test() ->
    K1 = {1, one, 1}, K2 = {1, two, 1}, K3 = {1, image, 1},
    S0 = (state())#{queue := queue:from_list([
        {K1, video(), self()}, {K2, video(), self()}, {K3, image(), self()}])},
    {noreply, S1} = erm_lens_media:handle_cast({retain_videos, self(), [K2]}, S0),
    ?assertEqual([K2, K3], [K || {K, _, _} <- queue:to_list(maps:get(queue, S1))]).

cancelled_active_video_reenters_horizon_without_second_worker_test() ->
    Key = {1, clip, 1}, JobId = make_ref(),
    S0 = (state())#{active := #{JobId => #{key => Key, to => self(), type => video}}},
    {noreply, S1} = erm_lens_media:handle_cast({retain_videos, self(), []}, S0),
    ?assertEqual(true, maps:get(cancelled, maps:get(JobId, maps:get(active, S1)))),
    {noreply, S2} = erm_lens_media:handle_cast({request, Key, video(), self(), active}, S1),
    ?assertEqual(false, maps:get(cancelled, maps:get(JobId, maps:get(active, S2)))),
    ?assertEqual(1, map_size(maps:get(active, S2))),
    ?assertEqual(0, queue:len(maps:get(queue, S2))).

window_close_suppresses_old_result_and_drops_old_queue_test() ->
    Key = {1, clip, 1}, JobId = make_ref(),
    Timer = erlang:start_timer(60000, self(), unused),
    S0 = (state())#{
        active := #{JobId => #{key => Key, to => self(), type => video,
                              mon => make_ref(), timer => Timer}},
        queue := queue:from_list([{{1, next, 1}, video(), self()}])},
    {noreply, S1} = erm_lens_media:handle_cast({cancel_before, self(), 2}, S0),
    ?assertEqual(0, queue:len(maps:get(queue, S1))),
    {noreply, S2} = erm_lens_media:handle_info({media_result, JobId, {ok, <<"/cached.mp4">>}}, S1),
    ?assertEqual(0, map_size(maps:get(active, S2))),
    receive {lens_media, Key, _} -> error(stale_result_delivered) after 0 -> ok end.

generation_cancel_preserves_newer_requests_test() ->
    Old = {{1, old, 1}, video(), self()}, New = {{2, new, 1}, video(), self()},
    S0 = (state())#{queue := queue:from_list([Old, New])},
    {noreply, S1} = erm_lens_media:handle_cast({cancel_before, self(), 2}, S0),
    ?assertEqual([New], queue:to_list(maps:get(queue, S1))).

manifest_requests_rejected_before_worker_start_test() ->
    Key = {1, playlist, 1},
    Media = (video())#{mime := <<"application/vnd.apple.mpegurl">>},
    {noreply, S1} = erm_lens_media:handle_cast({request, Key, Media, self(), active}, state()),
    ?assertEqual(0, map_size(maps:get(active, S1))),
    receive
        {lens_media, Key, {error, invalid_media_request}} -> ok
    after 0 -> error(missing_invalid_media_result)
    end.

queue_has_fixed_capacity_test() ->
    S0 = (busy())#{queue := queue:from_list([
        {{1, N, 1}, video(), self()} || N <- lists:seq(1, 48)])},
    Key = {1, overflow, 1},
    {noreply, S1} = erm_lens_media:handle_cast({request, Key, video(), self(), preload}, S0),
    ?assertEqual(48, queue:len(maps:get(queue, S1))),
    receive
        {lens_media, Key, {error, media_queue_full}} -> ok
    after 0 -> error(missing_queue_limit_result)
    end.
