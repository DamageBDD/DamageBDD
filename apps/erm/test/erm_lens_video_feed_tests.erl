%%% Pure tests use UNSIGNED fixtures, never network ingestion.
-module(erm_lens_video_feed_tests).
-include_lib("eunit/include/eunit.hrl").

pub(N) -> erm_lens_nostr:hex(<<N:256>>).
event(Id, Author, Kind, At, Tags) ->
    #{<<"id">> => pub(Id), <<"pubkey">> => pub(Author), <<"kind">> => Kind,
        <<"created_at">> => At, <<"content">> => <<"A short film">>,
        <<"sig">> => binary:copy(<<"0">>, 128), <<"tags">> => Tags}.
clip(Id, Author, Kind, At, Duration) ->
    event(Id, Author, Kind, At, [[<<"imeta">>, <<"url https://example.com/clip.mp4">>,
        <<"m video/mp4">>, <<"duration ", Duration/binary>>, <<"dim 720x1280">>]]).
model(Events, C) ->
    lists:foldl(fun(E, M) -> erm_lens_model:insert(E, 1000, M) end,
        erm_lens_model:new(C), Events).
rank(Events) -> erm_lens_model:rank(model(Events, #{}), shorts, 1000).
ids(Posts) -> [maps:get(id, P) || P <- Posts].
with_tags(E, Extra) -> E#{<<"tags">> := maps:get(<<"tags">>, E) ++ Extra}.

short_video_imeta_test() ->
    {ok, P} = erm_lens_nostr:post(clip(1, 2, 22, 1000, <<"29.223">>)),
    ?assertMatch(#{media_type := video, short_form := true, images := [],
        videos := [#{url := <<"https://example.com/clip.mp4">>, type := video,
            mime := <<"video/mp4">>, duration := 29.223}]}, P).

legacy_video_tags_test() ->
    E = event(1, 2, 34236, 1000, [[<<"d">>, <<"legacy">>],
        [<<"url">>, <<"https://example.com/clip.webm">>], [<<"duration">>, <<"60">>]]),
    ?assertMatch({ok, #{videos := [#{mime := <<"video/webm">>, duration := 60}]}},
        erm_lens_nostr:post(E)).

bare_video_url_test() ->
    E = (event(1, 2, 1, 1000, []))#{<<"content">> :=
        <<"Hello https://example.com/a.WEBM?token=1">>},
    ?assertMatch({ok, #{videos := [#{mime := <<"video/webm">>, duration := undefined}]}},
        erm_lens_nostr:post(E)),
    ?assertEqual([pub(1)], ids(rank([E]))).

unsafe_video_urls_test() ->
    lists:foreach(fun(U) ->
        E = event(1, 2, 22, 1000, [[<<"imeta">>, <<"url ", U/binary>>, <<"m video/mp4">>]]),
        ?assertEqual(skip, erm_lens_nostr:post(E))
    end, [<<"http://example.com/a.mp4">>, <<"file:///etc/passwd">>,
        <<"https://user:pass@example.com/a.mp4">>, <<"https://example.com:444/a.mp4">>,
        <<"https://example.com/a.mp4#fragment">>]).

streaming_manifest_excluded_test() ->
    E = event(1, 2, 22, 1000, [[<<"imeta">>, <<"url https://example.com/a.m3u8">>,
        <<"m application/x-mpegURL">>]]),
    ?assertEqual(skip, erm_lens_nostr:post(E)).

content_warning_video_hidden_test() ->
    ?assertEqual([], rank([with_tags(clip(1, 2, 22, 1000, <<"30">>),
        [[<<"content-warning">>]])])).

invalid_metadata_cannot_fall_back_to_content_test() ->
    E = (clip(1, 2, 1, 1000, <<"-1">>))#{<<"content">> := <<"https://example.com/clip.mp4">>},
    ?assertEqual(skip, erm_lens_nostr:post(E)).

invalid_duration_test() ->
    lists:foreach(fun(D) ->
        ?assertEqual(skip, erm_lens_nostr:post(clip(1, 2, 22, 1000, D)))
    end, [<<"-1">>, <<"NaN">>, <<"1e20">>, <<"0">>, <<"90000">>]).

shorts_excludes_long_videos_and_images_test() ->
    Photo = event(3, 2, 20, 1000, [[<<"imeta">>, <<"url https://example.com/a.jpg">>]]),
    ?assertEqual([pub(1)], ids(rank([clip(1, 2, 22, 1000, <<"180">>),
        clip(2, 3, 22, 1000, <<"180.1">>), Photo]))).

normal_video_requires_known_short_duration_test() ->
    Unknown = event(2, 3, 21, 1000, [[<<"imeta">>, <<"url https://example.com/a.mp4">>]]),
    ?assertEqual([pub(1)], ids(rank([clip(1, 2, 21, 1000, <<"30">>), Unknown]))).

custom_duration_limit_test() ->
    M = model([clip(1, 2, 22, 1000, <<"31">>)], #{max_video_seconds => 30}),
    ?assertEqual([], erm_lens_model:rank(M, shorts, 1000)).

interest_affinity_test() ->
    A = clip(1, 2, 22, 1000, <<"30">>),
    B = with_tags(clip(2, 3, 22, 1000, <<"30">>), [[<<"t">>, <<"Science">>]]),
    M = model([A, B], #{interests => [<<"SCIENCE">>]}),
    ?assertEqual([pub(2), pub(1)], ids(erm_lens_model:rank(M, shorts, 1000))).

author_diversity_is_stable_test() ->
    Clips = [clip(1, 2, 22, 1000, <<"30">>), clip(2, 2, 22, 999, <<"30">>),
        clip(3, 3, 22, 998, <<"30">>)],
    ?assertEqual([pub(1), pub(3), pub(2)], ids(rank(Clips))),
    ?assertEqual(ids(rank(Clips)), ids(rank(lists:reverse(Clips)))).

muted_author_cannot_enter_shorts_test() ->
    M = model([clip(1, 2, 22, 1000, <<"30">>)], #{muted => [pub(2)]}),
    ?assertEqual([], erm_lens_model:rank(M, shorts, 1000)).

latest_addressable_revision_test() ->
    Old = with_tags(clip(1, 2, 34236, 999, <<"30">>), [[<<"d">>, <<"item">>]]),
    New = with_tags(clip(2, 2, 34236, 1000, <<"31">>), [[<<"d">>, <<"item">>]]),
    ?assertEqual([pub(2)], ids(rank([Old, New]))),
    ?assertEqual([pub(2)], ids(rank([New, Old]))).

addressable_tie_uses_lowest_id_test() ->
    A = with_tags(clip(1, 2, 34236, 1000, <<"30">>), [[<<"d">>, <<"item">>]]),
    B = A#{<<"id">> := pub(2)},
    ?assertEqual([pub(1)], ids(rank([B, A]))).

address_deletion_checks_signer_and_timestamp_test() ->
    Address = <<"34236:", (pub(2))/binary, ":item">>,
    Old = with_tags(clip(1, 2, 34236, 990, <<"30">>), [[<<"d">>, <<"item">>]]),
    Good = event(3, 2, 5, 995, [[<<"a">>, Address]]),
    Bad = Good#{<<"pubkey">> := pub(99)},
    ?assertEqual([], rank([Old, Good])),
    ?assertEqual([pub(1)], ids(rank([Old, Bad]))),
    New = Old#{<<"id">> := pub(4), <<"created_at">> := 1000},
    ?assertEqual([pub(4)], ids(rank([Old, Good, New]))).

deleted_latest_does_not_resurrect_old_revision_test() ->
    Old = with_tags(clip(1, 2, 34236, 990, <<"30">>), [[<<"d">>, <<"item">>]]),
    New = Old#{<<"id">> := pub(2), <<"created_at">> := 1000},
    Deletion = event(3, 2, 5, 1000, [[<<"e">>, pub(2)]]),
    ?assertEqual([], rank([Old, New, Deletion])).

video_targets_include_address_and_prioritize_shorts_test() ->
    A = with_tags(clip(1, 2, 34236, 999, <<"30">>), [[<<"d">>, <<"item">>]]),
    Photo = event(2, 3, 20, 1000, [[<<"imeta">>, <<"url https://example.com/a.jpg">>]]),
    ?assertEqual(#{ids => [pub(1), pub(2)],
        addresses => [<<"34236:", (pub(2))/binary, ":item">>]},
        erm_lens_model:targets(model([A, Photo], #{}), 1000)).

video_discovery_has_separate_budget_test() ->
    {Video, Other} = erm_lens_relay:discovery_filters(#{interests => [<<"Science">>]}, 1000),
    ?assertEqual([22, 34236], maps:get(<<"kinds">>, lists:last(Video))),
    ?assertEqual([<<"science">>], maps:get(<<"#t">>, hd(Video))),
    ?assert(lists:all(fun(F) -> not lists:member(1, maps:get(<<"kinds">>, F)) end, Video)),
    ?assert(lists:any(fun(F) -> lists:member(1, maps:get(<<"kinds">>, F)) end, Other)),
    ?assert(lists:all(fun(F) -> maps:get(<<"until">>, F) =:= 1000 end, Video ++ Other)).

video_defaults_and_validation_test() ->
    ?assertMatch({ok, #{show_on_start := true, feed_mode := shorts,
        autoplay := true, muted_video := true, preload_ahead := 2,
        max_video_seconds := 180, max_video_bytes := 33554432}}, erm_lens_config:normalize(#{})),
    lists:foreach(fun({Key, Value}) ->
        ?assertEqual({error, {bad_lens_config, Key}}, erm_lens_config:normalize(#{Key => Value}))
    end, [{feed_mode, unknown}, {preload_ahead, 100}, {autoplay, yes},
        {muted_video, 1}, {max_video_seconds, 0}, {max_video_bytes, 1000000000},
        {interests, [<<"#science">>]}, {interests, [<<"two words">>]}]).

parameterized_video_mime_test() ->
    E = event(1, 2, 34236, 1000, [[<<"d">>, <<"live-style">>],
        [<<"imeta">>, <<"url https://example.com/a.mp4">>,
            <<"m Video/MP4; codecs=\"avc1.640028,mp4a.40.2\"">>]]),
    ?assertMatch({ok, #{videos := [#{mime := <<"video/mp4">>}]}}, erm_lens_nostr:post(E)).

legacy_hash_retained_test() ->
    E = event(1, 2, 34236, 1000, [[<<"d">>, <<"legacy">>],
        [<<"url">>, <<"https://example.com/a.mp4">>], [<<"x">>, pub(3)]]),
    {ok, #{videos := [Video]}} = erm_lens_nostr:post(E),
    ?assertEqual(pub(3), maps:get(sha256, Video)).
