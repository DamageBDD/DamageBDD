-module(erm_subsonic_library_tests).
-include_lib("eunit/include/eunit.hrl").

%% The fixture uses real ERM candidate shapes. The projection must not
%% inspect these deliberately nonexistent files or start a playback worker.
tracks() ->
    [#{id => <<"local:11">>, source => playlist, playlist_id => 11,
       path => <<"/private/music/alpha/one.flac">>, title => <<"One & <two>">>,
       artist => <<"Alice">>, album => <<"First">>, tags => [<<"Ambient">>, <<"calm">>],
       duration => 180.9, bytes => 12000000, track_number => 2, year => 2020, mtime => 1700000000},
     #{id => <<"local:12">>, source => playlist, playlist_id => 12,
       path => <<"/private/music/alpha/two.flac">>, title => <<"Another">>,
       artist => <<"Alice">>, album => <<"First">>, tags => [<<"ambient">>],
       duration => 120, track_number => 1, year => 2020, mtime => 1700000001},
     #{id => <<"local:21">>, source => playlist, playlist_id => 21,
       path => <<"/private/music/beta/song.wav">>, title => <<"One & <two>">>,
       artist => <<"Björk"/utf8>>, album => <<"Second">>, tags => [<<"Pop">>],
       duration => 90, track_number => 1, year => 2023, mtime => 1700000002}].

snapshot() -> erm_subsonic_library:build(tracks()).
request(Name, P, S) -> erm_subsonic_library:request(Name, P, S).
request(Name, P) -> request(Name, P, snapshot()).
entries(S) -> erm_subsonic_library:entries(S).
by_name(Name, Entries) ->
    hd([E || E <- Entries, maps:get(<<"name">>, E) =:= Name]).
song_by_source(Id, S) ->
    hd([Public || Public <- maps:get(songs, entries(S)),
        {ok, #{id := Original}} <- [erm_subsonic_library:lookup(maps:get(<<"id">>, Public), S)],
        Original =:= Id]).

source_identity_is_stable_and_metadata_stays_private_test() ->
    S = snapshot(),
    Reordered = erm_subsonic_library:build(lists:reverse(tracks())),
    ?assertEqual(entries(S), entries(Reordered)),
    ?assertEqual(maps:get(revision, S), maps:get(revision, Reordered)),
    [First | Rest] = tracks(),
    Relocated = First#{path => <<"/another/private/location/one.flac">>},
    S2 = erm_subsonic_library:build([Relocated | Rest]),
    OriginalSong = song_by_source(<<"local:11">>, S),
    MovedSong = song_by_source(<<"local:11">>, S2),
    ?assertEqual(maps:get(<<"id">>, OriginalSong), maps:get(<<"id">>, MovedSong)),
    All = entries(S),
    ?assertEqual(nomatch, binary:match(term_to_binary(All), <<"/private">>)),
    lists:foreach(fun(Public) ->
        ?assertEqual(false, maps:is_key(<<"path">>, Public)),
        ?assertEqual(false, maps:is_key(<<"local_path">>, Public)),
        ?assertEqual(false, maps:is_key(<<"source_url">>, Public))
    end, lists:append(maps:values(All))),
    ?assertEqual(3, erm_subsonic_library:count(S)),
    ?assertEqual(1700000002000, maps:get(last_modified, S)).

album_and_artist_schema_and_track_order_test() ->
    S = snapshot(),
    #{artists := Artists, albums := Albums} = entries(S),
    Alice = by_name(<<"Alice">>, Artists), Album = by_name(<<"First">>, Albums),
    ?assertEqual(1, maps:get(<<"albumCount">>, Alice)),
    ?assertEqual(2, maps:get(<<"songCount">>, Album)),
    ?assertEqual(300, maps:get(<<"duration">>, Album)),
    AlbumId = maps:get(<<"id">>, Album),
    {ok, #{<<"album">> := Expanded}} = request(<<"getAlbum">>, [{<<"id">>, AlbumId}], S),
    [Second, First] = maps:get(<<"song">>, Expanded),
    ?assertEqual(<<"Another">>, maps:get(<<"title">>, Second)),
    ?assertEqual(<<"One & <two>">>, maps:get(<<"title">>, First)),
    ?assertEqual(false, maps:get(<<"isDir">>, First)),
    ?assertEqual(<<"audio/flac">>, maps:get(<<"contentType">>, First)),
    ?assertEqual(<<"flac">>, maps:get(<<"suffix">>, First)),
    ?assertEqual(180, maps:get(<<"duration">>, First)),
    ?assertEqual(12000000, maps:get(<<"size">>, First)),
    ?assertEqual(maps:get(<<"id">>, Alice), maps:get(<<"artistId">>, First)),
    ?assertMatch({ok, _}, erm_subsonic_library:lookup(maps:get(<<"coverArt">>, Album), S)),
    {ok, #{<<"artist">> := ExpandedArtist}} =
        request(<<"getArtist">>, [{<<"id">>, maps:get(<<"id">>, Alice)}], S),
    ?assertEqual([AlbumId], [maps:get(<<"id">>, A) || A <- maps:get(<<"album">>, ExpandedArtist)]).

legacy_directory_tree_is_navigable_test() ->
    S = snapshot(),
    {ok, #{<<"musicFolders">> := #{<<"musicFolder">> := [#{<<"id">> := 1}]}}} =
        request(<<"getMusicFolders">>, [], S),
    {ok, #{<<"directory">> := Root}} = request(<<"getMusicDirectory">>, [{<<"id">>, <<"1">>}], S),
    [Artist | _] = maps:get(<<"child">>, Root),
    ?assertEqual(true, maps:get(<<"isDir">>, Artist)),
    {ok, #{<<"directory">> := ArtistDir}} =
        request(<<"getMusicDirectory">>, [{<<"id">>, maps:get(<<"id">>, Artist)}], S),
    [Album | _] = maps:get(<<"child">>, ArtistDir),
    ?assertEqual(true, maps:get(<<"isDir">>, Album)),
    ?assert(is_binary(maps:get(<<"title">>, Album))),
    {ok, #{<<"directory">> := AlbumDir}} =
        request(<<"getMusicDirectory">>, [{<<"id">>, maps:get(<<"id">>, Album)}], S),
    Songs = maps:get(<<"child">>, AlbumDir),
    ?assert(Songs =/= []),
    ?assert(lists:all(fun(T) -> maps:get(<<"isDir">>, T) =:= false end, Songs)),
    {ok, #{<<"albumList">> := #{<<"album">> := Listed}}} =
        request(<<"getAlbumList">>, [{<<"type">>, <<"alphabeticalByName">>}], S),
    ?assert(lists:all(fun(A) -> maps:get(<<"isDir">>, A) =:= true end, Listed)).

search_sync_pagination_and_unicode_test() ->
    S = snapshot(),
    ReadPage = fun(Offset) ->
        {ok, #{<<"searchResult3">> := Result}} = request(<<"search3">>,
            [{<<"query">>, <<>>}, {<<"songCount">>, <<"1">>},
             {<<"songOffset">>, integer_to_binary(Offset)},
             {<<"artistCount">>, <<"0">>}, {<<"albumCount">>, <<"0">>}], S),
        ?assertEqual([], maps:get(<<"artist">>, Result)),
        ?assertEqual([], maps:get(<<"album">>, Result)),
        maps:get(<<"song">>, Result)
    end,
    Synced = lists:append([ReadPage(N) || N <- lists:seq(0, 3)]),
    ?assertEqual(maps:get(songs, entries(S)), Synced),
    ?assertEqual(3, length(lists:usort([maps:get(<<"id">>, T) || T <- Synced]))),
    {ok, #{<<"searchResult3">> := Unicode}} =
        request(<<"search3">>, [{<<"query">>, <<"BJÖRK"/utf8>>}], S),
    ?assertEqual(1, length(maps:get(<<"artist">>, Unicode))),
    ?assertEqual(1, length(maps:get(<<"song">>, Unicode))),
    {ok, #{<<"searchResult2">> := Legacy}} =
        request(<<"search2">>, [{<<"query">>, <<"Alice First">>}], S),
    ?assertEqual(2, length(maps:get(<<"song">>, Legacy))),
    [LegacyAlbum] = maps:get(<<"album">>, Legacy),
    ?assertEqual(true, maps:get(<<"isDir">>, LegacyAlbum)),
    {ok, #{<<"searchResult3">> := Wildcard}} =
        request(<<"search3">>, [{<<"query">>, <<"*">>}], S),
    ?assertEqual(3, length(maps:get(<<"song">>, Wildcard))).

genre_counts_are_per_song_and_per_album_test() ->
    S = snapshot(),
    {ok, #{<<"genres">> := #{<<"genre">> := Genres}}} = request(<<"getGenres">>, [], S),
    [Ambient] = [G || G <- Genres, maps:get(<<"value">>, G) =:= <<"Ambient">>],
    ?assertEqual(2, maps:get(<<"songCount">>, Ambient)),
    ?assertEqual(1, maps:get(<<"albumCount">>, Ambient)),
    {ok, #{<<"songsByGenre">> := #{<<"song">> := Songs}}} =
        request(<<"getSongsByGenre">>, [{<<"genre">>, <<"AMBIENT">>}], S),
    ?assertEqual(2, length(Songs)),
    {ok, #{<<"albumList2">> := #{<<"album">> := Albums}}} =
        request(<<"getAlbumList2">>,
            [{<<"type">>, <<"byGenre">>}, {<<"genre">>, <<"ambient">>}], S),
    ?assertEqual(1, length(Albums)),
    ?assertEqual(<<"First">>, maps:get(<<"name">>, hd(Albums))).

bounded_lists_year_order_and_random_filters_test() ->
    S = snapshot(),
    {ok, #{<<"albumList2">> := #{<<"album">> := ByYear}}} =
        request(<<"getAlbumList2">>, [{<<"type">>, <<"byYear">>},
            {<<"fromYear">>, <<"2025">>}, {<<"toYear">>, <<"2019">>}], S),
    ?assertEqual([2023, 2020], [maps:get(<<"year">>, A) || A <- ByYear]),
    {ok, #{<<"albumList2">> := #{<<"album">> := [Newest]}}} =
        request(<<"getAlbumList2">>, [{<<"type">>, <<"newest">>}, {<<"size">>, <<"1">>}], S),
    ?assertEqual(<<"Second">>, maps:get(<<"name">>, Newest)),
    {ok, #{<<"randomSongs">> := #{<<"song">> := Random}}} =
        request(<<"getRandomSongs">>, [{<<"genre">>, <<"Ambient">>},
            {<<"fromYear">>, <<"2019">>}, {<<"toYear">>, <<"2021">>}, {<<"size">>, <<"500">>}], S),
    ?assertEqual(2, length(Random)),
    ?assert(lists:all(fun(T) -> maps:get(<<"artist">>, T) =:= <<"Alice">> end, Random)),
    ?assertMatch({error, 0, _}, request(<<"getRandomSongs">>, [{<<"size">>, <<"501">>}], S)),
    ?assertMatch({error, 0, _}, request(<<"search3">>, [{<<"query">>, <<>>},
        {<<"songOffset">>, <<"-1">>}], S)),
    {ok, #{<<"searchResult3">> := Beyond}} = request(<<"search3">>, [{<<"query">>, <<>>},
        {<<"songOffset">>, <<"2147483647">>}], S),
    ?assertEqual([], maps:get(<<"song">>, Beyond)).

managed_catalog_wins_duplicate_recording_test() ->
    Id = <<"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef">>,
    Cached = #{id => Id, title => <<"Old">>, artist => <<"Artist">>, album => <<"Release">>,
               source => ecdj, local_path => <<"/private/cache/file.mp3">>},
    Managed = Cached#{source => ektoplazm_catalog, title => <<"Current">>},
    A = erm_subsonic_library:build([Cached, Managed]),
    B = erm_subsonic_library:build([Managed, Cached]),
    ?assertEqual(entries(A), entries(B)),
    ?assertEqual(1, erm_subsonic_library:count(A)),
    [Song] = maps:get(songs, entries(A)),
    ?assertEqual(<<"Current">>, maps:get(<<"title">>, Song)),
    ?assertMatch({ok, #{source := ektoplazm_catalog}},
                 erm_subsonic_library:lookup(maps:get(<<"id">>, Song), A)).

release_identity_and_same_name_local_albums_test() ->
    [A, _, B] = tracks(),
    SameTitle = B#{album => <<"First">>},
    Local = erm_subsonic_library:build([A, SameTitle]),
    ?assertEqual(2, length(maps:get(albums, entries(Local)))),
    Compilation = erm_subsonic_library:build([
        A#{release_id => <<"release-1">>},
        SameTitle#{release_id => <<"release-1">>}]),
    [Album] = maps:get(albums, entries(Compilation)),
    ?assertEqual(<<"Various Artists">>, maps:get(<<"artist">>, Album)),
    ?assertEqual(2, maps:get(<<"songCount">>, Album)),
    #{artists := Artists} = entries(Compilation),
    ?assertEqual(3, length(Artists)),
    ?assert(lists:all(fun(Artist) -> maps:get(<<"albumCount">>, Artist) =:= 1 end, Artists)).

missing_values_and_invalid_records_are_safe_test() ->
    S = erm_subsonic_library:build([
        #{id => <<"minimal">>, title => <<"bad", 0, " control">>},
        #{title => <<"Missing identity">>}, bad_row]),
    ?assertEqual(1, erm_subsonic_library:count(S)),
    ?assertEqual(2, maps:get(rejected, S)),
    [Song] = maps:get(songs, entries(S)),
    ?assertEqual(<<"bad control">>, maps:get(<<"title">>, Song)),
    ?assertEqual(<<"Unknown artist">>, maps:get(<<"artist">>, Song)),
    ?assertEqual(0, maps:get(<<"duration">>, Song)),
    ?assertEqual(<<"1970-01-01T00:00:00Z">>, maps:get(<<"created">>, Song)),
    ?assertEqual(<<"application/octet-stream">>, maps:get(<<"contentType">>, Song)),
    ?assertError(invalid_library, erm_subsonic_library:build(#{tracks => []})),
    ?assertError(library_too_large,
        erm_subsonic_library:build(lists:duplicate(100001, #{id => <<"x">>}))).

errors_and_optional_endpoints_test() ->
    ?assertMatch({error, 10, _}, request(<<"getSong">>, [])),
    ?assertMatch({error, 70, _}, request(<<"getSong">>, [{<<"id">>, <<"/etc/passwd">>}])),
    ?assertMatch({error, 70, _}, request(<<"getArtistInfo2">>, [{<<"id">>, <<"no-such-artist">>}])),
    ?assertMatch({error, 0, _}, request(<<"search3">>,
        [{<<"query">>, <<"one">>}, {<<"query">>, <<"two">>}])),
    ?assertMatch({error, 70, _}, request(<<"getArtists">>, [{<<"musicFolderId">>, <<"2">>}])),
    ?assertMatch({error, 0, _}, request(<<"getAlbumList2">>, [{<<"type">>, <<"invented">>}])),
    ?assertEqual(unhandled, request(<<"getAlbumList2">>, [{<<"type">>, <<"starred">>}])),
    ?assertEqual(unhandled, request(<<"stream">>, [{<<"id">>, <<"does-not-resolve-here">>}])).

empty_catalogue_schemas_test() ->
    S = erm_subsonic_library:build([]),
    {ok, #{<<"artists">> := #{<<"index">> := []}}} = request(<<"getArtists">>, [], S),
    {ok, #{<<"indexes">> := #{<<"index">> := [], <<"child">> := []}}} =
        request(<<"getIndexes">>, [{<<"ifModifiedSince">>, <<"0">>}], S),
    {ok, #{<<"genres">> := #{<<"genre">> := []}}} = request(<<"getGenres">>, [], S),
    {ok, #{<<"searchResult3">> := #{<<"song">> := [], <<"album">> := [], <<"artist">> := []}}} =
        request(<<"search3">>, [{<<"query">>, <<>>}], S),
    ?assertEqual(0, erm_subsonic_library:count(S)).
