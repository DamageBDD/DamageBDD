-module(erm_lens_playability_tests).
-include_lib("eunit/include/eunit.hrl").

media(N) -> #{url => <<"https://example.com/", (integer_to_binary(N))/binary, ".mp4">>,
              mime => <<"video/mp4">>}.
post(Id, Videos) -> #{id => Id, videos => Videos, images => []}.

failed_source_is_filtered_across_posts_and_refresh_test() ->
    A = media(1), B = media(2),
    Failed = erm_lens_playability:reject(A, invalid_video, -5000, #{}),
    Rows = [post(one, [A]), post(two, [A]), post(three, [B])],
    ?assertEqual([post(three, [B])], erm_lens_playability:filter(Rows, Failed, -4000)),
    ?assertEqual([post(three, [B])], erm_lens_playability:filter(Rows, Failed, 1000)),
    ?assertEqual(Rows, erm_lens_playability:filter(Rows, Failed, 3595000)).

alternate_source_survives_and_images_are_unchanged_test() ->
    A = media(1), B = media(2), Image = #{id => picture, images => [#{url => <<"photo">>}]},
    Failed = erm_lens_playability:reject(A, native_video_error, 0, #{}),
    ?assertEqual([post(one, [B]), Image],
        erm_lens_playability:filter([post(one, [A, B]), Image], Failed, 1)).

transient_failure_expires_without_permanent_event_loss_test() ->
    P = post(one, [media(1)]),
    Failed = erm_lens_playability:reject(media(1), <<"video_http_status_503">>, 10, #{}),
    ?assertEqual([], erm_lens_playability:filter([P], Failed, 60009)),
    ?assertEqual([P], erm_lens_playability:filter([P], Failed, 60010)).

native_decoder_failure_has_bounded_longer_retry_test() ->
    P = post(one, [media(1)]),
    Failed = erm_lens_playability:reject(media(1), media_decode_failed, 0, #{}),
    ?assertEqual(native_error, erm_lens_playability:classify(media_decode_failed)),
    ?assertEqual([], erm_lens_playability:filter([P], Failed, 3599999)),
    ?assertEqual([P], erm_lens_playability:filter([P], Failed, 3600000)).

missing_local_tools_and_full_queue_do_not_blacklist_feed_test() ->
    lists:foreach(fun(Why) ->
        ?assertEqual(#{}, erm_lens_playability:reject(media(1), Why, 0, #{}))
    end, [ffmpeg_unavailable, <<"ffprobe_unavailable">>, python3_not_found,
          media_script_not_found, media_backend_unavailable, local_storage_unavailable,
          media_queue_full]),
    ?assertEqual(local_unavailable, erm_lens_playability:classify({error, <<"ffmpeg_unavailable">>})).

bounded_private_diagnostics_test() ->
    Failed = lists:foldl(fun(N, Acc) ->
        erm_lens_playability:reject(media(N), invalid_video, N, Acc)
    end, #{}, lists:seq(1, 700)),
    ?assertEqual(512, map_size(Failed)),
    ?assert(lists:all(fun(K) -> is_binary(K) andalso byte_size(K) =:= 32 end, maps:keys(Failed))),
    ?assertEqual(#{quarantined => 512, reasons => #{corrupt => 512}},
        erm_lens_playability:summary(Failed, 700)),
    ?assertNot(maps:is_key(erm_lens_playability:key(media(1)), Failed)),
    ?assert(maps:is_key(erm_lens_playability:key(media(700)), Failed)).

changed_integrity_or_mime_is_a_separate_candidate_test() ->
    M = media(1), Failed = erm_lens_playability:reject(M, invalid_video, 0, #{}),
    New = M#{sha256 => binary:copy(<<"a">>, 64)},
    ?assertEqual([post(one, [New])], erm_lens_playability:filter([post(one, [New])], Failed, 1)).

prepare_timeout_is_validated_test() ->
    ?assertMatch({ok, #{video_prepare_timeout_ms := 10000}}, erm_lens_config:normalize(#{})),
    ?assertEqual({error, {bad_lens_config, video_prepare_timeout_ms}},
        erm_lens_config:normalize(#{video_prepare_timeout_ms => 0})).
