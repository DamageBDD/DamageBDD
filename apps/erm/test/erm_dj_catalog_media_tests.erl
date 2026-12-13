-module(erm_dj_catalog_media_tests).
-include_lib("eunit/include/eunit.hrl").

archive_picks_only_selected_track_test() ->
    Track = full_track(),
    Audio = frame(1),
    Archive = zip([{"Disc 1/01 - Someone Else - Popping Out.mp3", frame(2)},
                   {"Disc 2/02 - Globular - Popping Out.mp3", frame(3)},
                   {"Folder/01 - Globular - POPPING_out.mp3", Audio}]),
    ?assertEqual({ok,Audio}, erm_dj_media:track_from_archive(Track,Archive,#{},byte_size(Audio))),
    ?assertEqual({error,audio_too_large},
                 erm_dj_media:track_from_archive(Track,Archive,#{},byte_size(Audio)-1)),
    ?assertEqual({error,archive_too_large},
                 erm_dj_media:track_from_archive(Track,Archive,#{max_archive_bytes=>15},65536)).

ambiguous_and_missing_recordings_test() ->
    A = frame(1),
    Multiple = zip([{"CD1/01 - Popping Out.mp3",A}, {"CD2/01 - Globular - Popping Out.mp3",A}]),
    Missing = zip([{"01 - Popping Out (Remix).mp3",A}, {"02 - Popping Out.mp3",A}]),
    ?assertEqual({error,ambiguous_archive_track}, erm_dj_media:track_from_archive(full_track(),Multiple,#{},65536)),
    ?assertEqual({error,archive_track_not_found}, erm_dj_media:track_from_archive(full_track(),Missing,#{},65536)).

signature_and_license_gates_test() ->
    Zip = zip([{"01 - Popping Out.mp3",<<"<html>unavailable</html>">>}]),
    ?assertEqual({error,invalid_audio_signature}, erm_dj_media:track_from_archive(full_track(),Zip,#{},65536)),
    ?assertEqual({error,noncommercial_licence},
                 erm_dj_media:track_from_archive(full_track(),Zip,#{commercial=>true},65536)),
    ?assertEqual({error,untrusted_url},
        erm_dj_media:fetch_track((full_track())#{archive_url=><<"https://example.org/files/album.zip">>},#{},65536)),
    ?assertEqual({error,invalid_byte_limit},erm_dj_media:fetch_track(full_track(),#{},0)).

manifest_and_owned_eviction_test() ->
    with_cache(fun(Dir) ->
        Track = full_track(), A = frame(1),
        {ok,Ready} = erm_dj_media:store_track(Track,A,Dir,#{}),
        ?assertEqual(full,maps:get(media_kind,Ready)),
        ?assertEqual(maps:get(id,Track),maps:get(id,Ready)),
        ?assertEqual({ok,A},file:read_file(maps:get(local_path,Ready))),
        ?assertEqual(ok,erm_dj_media:verify_track(Ready)),
        ?assertEqual({ok,Ready},erm_dj_media:store_track(Track#{score=>70},A,Dir,#{})),
        ?assertEqual({error,cache_manifest_mismatch},erm_dj_media:store_track(Track,frame(2),Dir,#{})),
        {ok,Second} = erm_dj_media:store_track(Track#{id=>key(2)},frame(2),Dir,#{}),
        ok = erm_dj_media:remove_track(Dir,key(1)),
        ?assertEqual(ok,erm_dj_media:remove_track(Dir,key(1))),
        ?assertEqual(ok,erm_dj_media:verify_track(Second)),
        ?assertNot(filelib:is_file(maps:get(local_path,Ready)))
    end).

preview_and_source_validation_test() ->
    with_cache(fun(Dir) ->
        Track = (full_track())#{media_kind=>preview, media_url=><<"https://ektoplazm.com/audio/popping-out.mp3">>},
        {ok,Ready} = erm_dj_media:store_track(Track,frame(1),Dir,#{}),
        ?assertEqual(preview,maps:get(media_kind,Ready)),
        ?assertEqual({error,invalid_audio_signature},erm_dj_media:store_track(Track,<<"M3U">>,Dir,#{})),
        ?assertEqual({error,unsupported_media_url},
                     erm_dj_media:fetch_track(Track#{media_url=><<"https://ektoplazm.com/feed.xml">>},#{},256))
    end).

eviction_rejects_foreign_paths_test() ->
    with_cache(fun(Dir) ->
        {ok,Ready} = erm_dj_media:store_track(full_track(),frame(1),Dir,#{}),
        ?assertEqual({error,invalid_track_id},erm_dj_media:remove_track(Dir,<<"../outside">>)),
        Target = filename:dirname(maps:get(local_path,Ready)),
        Foreign = filename:join(Target,"another.mp3"),
        ok = file:write_file(Foreign,<<"mine">>),
        ?assertEqual({error,unsafe_cache_entry},erm_dj_media:remove_track(Dir,key(1))),
        ?assertEqual({ok,<<"mine">>},file:read_file(Foreign)),
        ok = file:delete(Foreign),
        ok = file:make_symlink(Target,filename:join(maps:get(cache_root,Ready),binary_to_list(key(2)))),
        ?assertEqual({error,unsafe_cache_entry},erm_dj_media:remove_track(Dir,key(2))),
        ?assertEqual(ok,erm_dj_media:verify_track(Ready)),
        Stage = Target ++ ".part",
        ok = file:make_dir(Stage),
        ok = file:write_file(filename:join(Stage,"audio.mp3"),frame(2)),
        ok = erm_dj_media:remove_track(Dir,key(1)),
        ?assertNot(filelib:is_dir(Stage))
    end).

full_track() ->
    URL = <<"https://ektoplazm.com/free-music/globular-entangled-everything">>,
    #{id=>key(1), media_kind=>full, source=>ektoplazm, title=><<"Popping Out">>,
      artist=><<"Globular">>, track_number=>1, tags=>[<<"downtempo">>],
      archive_url=><<"https://ektoplazm.com/files/album-MP3.zip">>, source_url=>URL,
      license=>#{url=><<"https://creativecommons.org/licenses/by-nc-sa/4.0/">>},
      license_evidence=>#{page_url=>URL, html_sha256=>key(3)}}.

key(N) -> binary:encode_hex(crypto:hash(sha256,<<N:16>>)).
frame(N) -> <<255,251,144,100,N:8,0:2400>>.
zip(Files) -> {ok,{_,B}}=zip:create("release.zip",Files,[memory,{compress,[]}]), B.
with_cache(F) ->
    Dir = filename:join("/tmp", "ecdj-catalog-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok = file:make_dir(Dir),
    try F(Dir) after file:del_dir_r(Dir) end.
