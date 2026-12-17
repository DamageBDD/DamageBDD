-module(erm_lens_playable_ui_tests).
-include_lib("eunit/include/eunit.hrl").

playable_ui_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [
        fun preparation_and_skip_preserve_current_video/0,
        fun pause_and_mute_survive_active_failure/0,
        fun scroll_gap_keeps_latest_preload_horizon/0,
        fun failed_page_boundary_and_all_failed_settle/0,
        fun image_posts_survive_video_failures/0,
        fun shared_timeout_does_not_reject_alternative/0,
        fun expired_candidate_restores_without_restarting/0,
        fun local_failure_blocks_and_busy_retries/0,
        fun refresh_retains_quarantine_and_explicit_retry_clears/0
    ] end}.

setup() ->
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, gs => #{test_mode => true}}),
    unlink(Sup), ok = gtknode4:await_ready(1000), Sup.
cleanup(Sup) ->
    Mon = monitor(process, Sup), exit(Sup, shutdown),
    receive {'DOWN', Mon, process, Sup, _} -> ok after 2000 -> error(cleanup_timeout) end.

media(N) -> #{type => video, url => iolist_to_binary(["https://example.com/", integer_to_list(N), ".mp4"]),
              mime => <<"video/mp4">>, sha256 => <<>>}.
post(N) -> (post(N, [media(N)]))#{images => []}.
post(N, Videos) -> #{id => N, author => binary:copy(<<"a">>,64), caption => <<"Fixture">>,
                    likes => 0, comments => 0, reposts => 0, videos => Videos, images => []}.
photo(Id, S) -> maps:get(Id, maps:get(photos, S)).
video(Id, S) -> maps:get(video, photo(Id, S)).
ids(S) -> [maps:get(id, P) || P <- maps:get(rows, S)].

fixture(Rows, Config, Fun) ->
    {ok, Init} = erm_lens_ui:init(maps:merge(#{show_on_start => true, preload_ahead => 2}, Config)),
    erlang:cancel_timer(maps:get(timer, Init)),
    {ok, [Win]} = gtkgs:create_tree(gtkgs:server(), [
        {window, lens_window, [{map,true}], [
            {scrolled, lens_scroll, [], [{frame, lens_body, [], []}]},
            {label,lens_status,[]}, {button,lens_play,[]}, {button,lens_sound,[]}
        ]}]),
    Path = filename:join("/tmp", "erm-playable-ui-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".mp4"),
    ok = file:write_file(Path, <<"fake backend only">>),
    try
        S = erm_lens_ui:render(Init#{window := Win, rows := Rows, snapshot_loaded := true,
            ui_capabilities := #{video => true, scrolled => true, picture => true, video_preflight => true}}),
        Fun(S, unicode:characters_to_binary(Path))
    after
        file:delete(Path), gtkgs:destroy(Win)
    end.

result(Id, Index, Result, S) ->
    {noreply, Next} = erm_lens_ui:handle_info({lens_media, {maps:get(generation,S), Id, Index}, Result}, S), Next.
load(Id, Path, S) ->
    V = video(Id, S),
    %% The fake backend accepts this property; real source generation semantics
    %% are covered by the native GTK harness.
    ok = gtknode4:call({config, gtkgs:read(V, native_id), #{video_source => maps:get(index, photo(Id,S))}}),
    result(Id, maps:get(index, photo(Id,S)), {ok, Path}, S).
event(Id, Kind, Info, S) ->
    {noreply, Next} = erm_lens_ui:handle_info({gtkgs, video(Id,S), Kind,
        {video, maps:get(generation,S), Id}, [Info]}, S), Next.
visible(Id, S) -> event(Id, viewport, #{fraction => 1.0, mapped => true}, S).
prepared(Id, S) -> event(Id, video_prepared, #{source => maps:get(native_source,photo(Id,S)),
    has_video => true, has_audio => true, duration_us => 1000000}, S).
native_fail(Id, S) -> event(Id, video_error, #{source => maps:get(native_source,photo(Id,S)),
    message => <<"Fixture decoder failure">>}, S).

preparation_and_skip_preserve_current_video() ->
    fixture([post(N) || N <- lists:seq(1,4)], #{}, fun(S0,Path) ->
        S1 = lists:foldl(fun(Id,S) -> load(Id,Path,S) end,S0,[1,2,3]),
        S2 = visible(1,S1), V1 = video(1,S2), V2 = video(2,S2),
        ?assertEqual(false,gtkgs:read(V1,playing)),
        ?assertEqual(S2,event(1,video_prepared,#{source=>99,has_video=>true},S2)),
        S3 = prepared(2,prepared(1,S2)),
        ?assertEqual(true,gtkgs:read(V1,playing)),
        ?assertEqual(false,gtkgs:read(V2,playing)),
        S4 = native_fail(2,S3),
        ?assertEqual([1,3,4],ids(S4)),
        ?assertEqual(photo(1,S3),photo(1,S4)),
        ?assertEqual(true,gtkgs:read(V1,playing)),
        ?assertEqual(true,maps:get(requested,photo(4,S4))),
        ?assertEqual(1,maps:get(skipped_videos,S4)),
        ?assertEqual(S4,result(2,1,{ok,Path},S4)),
        S5 = native_fail(1,S4),
        ?assertEqual(undefined,maps:get(active_video,S5)),
        ?assertEqual(3,maps:get(pending_video,S5)),
        S6 = prepared(3,S5),
        ?assertEqual(false,gtkgs:read(video(3,S6),playing)),
        S7 = visible(3,S6),
        ?assertEqual(true,gtkgs:read(video(3,S7),playing)),
        ?assertEqual(false,maps:get(playback_paused,S7))
    end).

pause_and_mute_survive_active_failure() ->
    fixture([post(1),post(2)], #{}, fun(S0,Path) ->
        S1 = visible(1,load(2,Path,load(1,Path,S0))),
        S2 = erm_lens_ui:action(video_mute,erm_lens_ui:action(video_pause,prepared(1,S1))),
        S3 = visible(2,prepared(2,native_fail(1,S2))),
        ?assertEqual(true,maps:get(playback_paused,S3)),
        ?assertEqual(false,maps:get(video_muted,S3)),
        ?assertEqual(false,gtkgs:read(video(2,S3),playing)),
        ?assertEqual(false,gtkgs:read(video(2,S3),muted))
    end).

scroll_gap_keeps_latest_preload_horizon() ->
    fixture([post(N) || N <- lists:seq(1,6)], #{}, fun(S0,Path) ->
        S1 = visible(3,load(3,Path,S0)),
        S2 = event(3,viewport,#{fraction=>0.0,mapped=>true},S1),
        ?assertEqual(undefined,maps:get(active_video,S2)),
        ?assertEqual(3,maps:get(pending_video,S2)),
        ?assertEqual(true,maps:get(loaded,photo(3,S2))),
        ?assertEqual(false,maps:get(requested,photo(1,S2))),
        S3 = result(4,1,{error,invalid_video},S2),
        ?assertEqual(3,maps:get(pending_video,S3)),
        ?assertEqual(true,maps:get(loaded,photo(3,S3))),
        ?assertEqual(true,maps:get(requested,photo(6,S3)))
    end).

failed_page_boundary_and_all_failed_settle() ->
    fixture([post(1),post(2),post(3)], #{page_size=>1}, fun(S0,_Path) ->
        Gen = maps:get(generation,S0),
        S1 = result(1,1,{error,invalid_video},S0),
        ?assertEqual([2],maps:get(video_order,S1)),
        ?assertEqual(Gen,maps:get(generation,S1)),
        ?assertEqual(true,maps:get(requested,photo(2,S1))),
        S2 = result(2,1,{error,invalid_video},S1),
        ?assertEqual([3],maps:get(video_order,S2)),
        S3 = result(3,1,{error,invalid_video},S2),
        ?assertEqual([],ids(S3)), ?assertEqual(#{},maps:get(photos,S3)),
        ?assertEqual(3,maps:get(skipped_videos,S3)),
        ?assertNotEqual(Gen,maps:get(generation,S3)),
        Empty = maps:get(empty_refs,S3),
        %% Inspect creation text: the fake backend's label read aliases label,
        %% while native GTK accepts text at both creation and configuration.
        {ok, Heading} = gtknode4:call({inspect,gtkgs:read(maps:get(heading,Empty),native_id)}),
        ?assertEqual(<<"No playable videos in this sample">>,maps:get(text,maps:get(props,Heading))),
        ?assert(lists:member(<<"Retry skipped videos">>,[gtkgs:read(B,label) || B <- maps:get(actions,Empty)])),
        ?assertEqual(S3,erm_lens_ui:check_video_timeouts(S3)),
        ?assertEqual({noreply,S3},erm_lens_ui:handle_info({lens_media,{Gen,3,1},{error,invalid_video}},S3))
    end).

image_posts_survive_video_failures() ->
    ImagePost = (post(2,[]))#{images=>[#{url=><<"https://example.com/image.png">>,mime=><<"image/png">>}]},
    fixture([post(1),ImagePost,post(3)], #{}, fun(S0,_Path) ->
        Pic = maps:get(picture,photo(2,S0)),
        S1 = result(1,1,{error,video_http_status_404},S0),
        ?assertEqual([2,3],ids(S1)),
        ?assertEqual(Pic,maps:get(picture,photo(2,S1))),
        S2 = result(2,1,{error,image_decode_failed},S1),
        ?assertEqual([2,3],ids(S2)),
        ?assertEqual(1,maps:get(skipped_videos,S2))
    end).

shared_timeout_does_not_reject_alternative() ->
    A = media(100), B = media(101),
    fixture([post(1,[A,B]),post(2,[A,B])], #{}, fun(S0,Path) ->
        S1 = load(2,Path,load(1,Path,S0)),
        Photos = maps:map(fun(_,P) -> P#{prepare_started=>erlang:monotonic_time(millisecond)-20000} end,
                         maps:get(photos,S1)),
        S2 = erm_lens_ui:check_video_timeouts(S1#{photos:=Photos}),
        ?assertEqual([1,2],ids(S2)),
        ?assertEqual(B,maps:get(image,photo(1,S2))),
        ?assertEqual(B,maps:get(image,photo(2,S2))),
        ?assertEqual(2,maps:get(index,photo(2,S2))),
        ?assertEqual(1,maps:get(skipped_videos,S2)),
        ?assertEqual(S2,result(1,1,{error,invalid_video},S2)),
        ?assertEqual(S2,event(1,video_error,#{source=>1,message=><<"stale">>},S2)),
        ?assertEqual(S2,event(1,video_prepared,#{source=>1,has_video=>true},S2))
    end).

expired_candidate_restores_without_restarting() ->
    A = media(100), B = media(101), Original = post(1,[A,B]),
    fixture([Original,post(2)], #{}, fun(S0,Path) ->
        S1 = result(1,1,{error,video_decode_timeout},S0),
        S2 = prepared(1,visible(1,load(1,Path,S1))),
        Before = photo(1,S2),
        with_feed([Original,post(2)],fun() ->
            S3 = erm_lens_ui:refresh_tail(test_revision,S2#{playability_failures:=#{}}),
            ?assertEqual([A,B],maps:get(videos,hd(maps:get(rows,S3)))),
            ?assertEqual(B,maps:get(image,photo(1,S3))),
            ?assertEqual(maps:get(native_source,Before),maps:get(native_source,photo(1,S3))),
            ?assertEqual(true,gtkgs:read(video(1,S3),playing)),
            S4 = result(2,1,{error,invalid_video},S3),
            ?assertEqual(photo(1,S3),photo(1,S4)),
            ?assertEqual(true,gtkgs:read(video(1,S4),playing)),
            S5 = native_fail(1,S4),
            ?assertEqual(A,maps:get(image,photo(1,S5))),
            ?assertEqual(3,maps:get(index,photo(1,S5)))
        end)
    end).

local_failure_blocks_and_busy_retries() ->
    fixture([post(1),post(2)], #{}, fun(S0,_Path) ->
        Busy = result(1,1,{error,media_queue_full},S0),
        ?assertEqual([],maps:keys(maps:get(playability_failures,Busy))),
        ?assertEqual(false,maps:get(requested,photo(1,Busy))),
        BusyAgain = visible(1,Busy),
        ?assertEqual(false,maps:get(requested,photo(1,BusyAgain))),
        S1 = result(1,1,{error,local_storage_unavailable},BusyAgain),
        ?assertEqual([1,2],ids(S1)),
        ?assertEqual(local_unavailable,maps:get(playback_blocked,S1)),
        ?assertEqual(local_storage_unavailable,maps:get(playback_error,S1)),
        ?assertEqual(#{},maps:get(playability_failures,S1)),
        ?assertEqual(0,maps:get(skipped_videos,S1)),
        ?assertEqual(false,maps:get(requested,photo(2,S1)))
    end).

refresh_retains_quarantine_and_explicit_retry_clears() ->
    Rows = [post(1),post(2)],
    fixture(Rows,#{},fun(S0,_Path) ->
        S1 = result(1,1,{error,invalid_video},S0),
        with_feed(Rows,fun() ->
            S2 = erm_lens_ui:action(refresh,S1),
            ?assertEqual([2],ids(S2)),
            ?assertEqual(1,map_size(maps:get(playability_failures,S2))),
            S3 = erm_lens_ui:action(retry_skipped,S2),
            ?assertEqual([1,2],ids(S3)),
            ?assertEqual(#{},maps:get(playability_failures,S3))
        end)
    end).

with_feed(Rows,Fun) ->
    Pid = spawn(fun() -> feed_loop(Rows) end),
    true = register(erm_lens_feed,Pid),
    try Fun() after unregister(erm_lens_feed), exit(Pid,kill) end.
feed_loop(Rows) ->
    receive
        {'$gen_call',From,{snapshot,_Mode}} -> gen_server:reply(From,Rows), feed_loop(Rows)
    end.
