-module(erm_music_index_data_tests).
-include_lib("eunit/include/eunit.hrl").

track(Id, Artist, Tags, Bpm) ->
    T = #{id => Id, title => <<"Track ", Id/binary>>, artist => Artist,
          tags => Tags, source => playlist, playlist_id => 7,
          path => <<"/tmp/music.flac">>, album => <<"Album">>, mtime => 123},
    case Bpm of undefined -> T; _ -> T#{bpm => Bpm} end.

fixture() ->
    [track(<<"b">>, <<"Artist One">>, [<<"deep house">>, <<"ambient">>], 123.75),
     track(<<"a">>, <<"Artist Two">>, [<<"house">>, <<"deep">>], 124),
     track(<<"c">>, <<"Artist One">>, [<<"rockabilly">>], undefined),
     track(<<"d">>, <<"Artist One">>, [<<"rock">>], 400)].

ids(Tracks) -> [maps:get(id, T) || T <- Tracks].

indexed_constraints_test() ->
    {ok, I} = erm_music_index_data:build(fixture()),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>, <<"d">>], ids(erm_music_index_data:query(I, #{}))),
    ?assertEqual([<<"b">>, <<"c">>, <<"d">>],
        ids(erm_music_index_data:query(I, #{artist => <<"  ARTIST ONE ">>}))),
    ?assertEqual([<<"a">>, <<"b">>], ids(erm_music_index_data:query(I, #{tags => [<<"house">>]}))),
    %% The two words must occur within the same genre tag.
    ?assertEqual([<<"b">>], ids(erm_music_index_data:query(I, #{tags => [<<"deep house">>]}))),
    ?assertEqual([<<"d">>], ids(erm_music_index_data:query(I, #{tags => [<<"rock">>]}))),
    ?assertEqual([<<"b">>], ids(erm_music_index_data:query(I, #{artist => <<"Artist One">>,
        tags => [<<"house">>, <<"ambient">>], tempo => #{min => 123.7, max => 123.8}}))),
    ?assertEqual([], erm_music_index_data:query(I, #{tempo => #{min => 123.76, max => 123.99}})),
    ?assertEqual([<<"b">>], ids(erm_music_index_data:query(I, #{tempo => 118.75}))),
    ?assertEqual([], erm_music_index_data:query(I, #{tempo => 0})),
    ?assertEqual([<<"d">>], ids(erm_music_index_data:query(I, #{tempo => #{min => 400, max => 400}}))),
    ?assertEqual([], erm_music_index_data:query(I, #{tempo => #{min => 400.1, max => 500}})).

unicode_artist_and_genre_test() ->
    {ok, I} = erm_music_index_data:build([track(<<"x">>, <<"Straße"/utf8>>,
        [<<"Deep-House">>, <<"Électronique"/utf8>>], 20.1)]),
    ?assertEqual([<<"x">>], ids(erm_music_index_data:query(I,
        #{artist => <<"STRASSE">>, tags => [<<"house">>, <<"électronique"/utf8>>]}))).

stable_digest_and_metadata_test() ->
    Tracks = fixture(),
    {ok, A} = erm_music_index_data:build(Tracks),
    {ok, B} = erm_music_index_data:build(lists:reverse(Tracks)),
    ?assertEqual(erm_music_index_data:digest(A), erm_music_index_data:digest(B)),
    ?assertEqual(lists:sort(Tracks), lists:sort(erm_music_index_data:records(A))),
    ?assertMatch(#{tracks := 4, artists := 2, rejected := 0}, erm_music_index_data:stats(A)),
    {ok, Changed} = erm_music_index_data:build([T#{album => <<"Changed">>} || T <- Tracks]),
    ?assertNotEqual(erm_music_index_data:digest(A), erm_music_index_data:digest(Changed)).

malformed_rows_do_not_hide_valid_tracks_test() ->
    T = hd(fixture()),
    Bad = [#{}, not_a_track, T#{id => <<255>>}, T#{bpm => 500},
           T#{tags => [<<255>>]}, T#{artist => fun() -> ok end}],
    {ok, I} = erm_music_index_data:build([T | Bad]),
    ?assertEqual([T], erm_music_index_data:records(I)),
    ?assertMatch(#{rejected := 6}, erm_music_index_data:stats(I)),
    ?assertEqual({error, {duplicate_music_id, maps:get(id,T)}},
        erm_music_index_data:build([T, T#{path => <<"/elsewhere.flac">>}])),
    {ok, Same} = erm_music_index_data:build([T,T]),
    ?assertMatch(#{tracks := 1, rejected := 0}, erm_music_index_data:stats(Same)).

executable_and_unknown_metadata_test() ->
    T = hd(fixture()),
    {ok, I} = erm_music_index_data:build([T#{untrusted_extra => fun() -> ok end}]),
    ?assertEqual([T], erm_music_index_data:records(I)),
    {ok, Empty} = erm_music_index_data:build([T#{license => #{url => self()}}]),
    ?assertMatch(#{tracks := 0, rejected := 1}, erm_music_index_data:stats(Empty)).

license_provenance_roundtrip_test() ->
    with_temp(fun(Path) ->
        T = (hd(fixture()))#{source => ecdj, local_path => "/tmp/source.flac",
            sha256 => <<"abc">>, bytes => 99, media_format => flac,
            cache_root => "/tmp/erm/audio", archive_name => <<"original.flac">>,
            release_id => <<"release">>, source_url => <<"https://ektoplazm.com/free-music/test">>,
            license => #{id => <<"CC-BY-NC-SA-4.0">>, url => <<"https://creativecommons.org/licenses/by-nc-sa/4.0/">>,
                         version => <<"4.0">>, nc => true, nd => false, sa => true},
            license_evidence => #{page_url => <<"source">>, html_sha256 => <<"hash">>,
                                  kind => release_page_assertion, license_url => <<"license">>}},
        {ok, I} = erm_music_index_data:build([T]),
        ?assertEqual(ok, erm_music_index_data:save(I, Path)),
        {ok, Restored} = erm_music_index_data:load(Path),
        ?assertEqual(I, Restored),
        ?assertEqual([T], erm_music_index_data:records(Restored))
    end).

snapshot_integrity_and_validation_test() ->
    with_temp(fun(Path) ->
        {ok, I} = erm_music_index_data:build(fixture()),
        ?assertEqual(ok, erm_music_index_data:save(I, Path)),
        {ok, I} = erm_music_index_data:load(Path),
        {ok, Bytes} = file:read_file(Path),
        ?assertEqual({error, invalid_music_index},
            write_load(Path, <<Bytes/binary, 0>>)),
        ?assertEqual({error, invalid_music_index},
            write_load(Path, binary:part(Bytes, 0, byte_size(Bytes)-3))),
        ?assertEqual({error, compressed_index_not_supported},
            write_load(Path, term_to_binary({ecai_music_metadata_index, 1, I}, [compressed]))),
        ?assertEqual({error, invalid_music_index},
            write_load(Path, term_to_binary({ecai_music_metadata_index, 2, I}))),
        ?assertEqual({error, invalid_music_index},
            write_load(Path, term_to_binary({ecai_music_metadata_index, 1, I#{digest => <<0:256>>}}))),
        %% Even recomputed integrity cannot authorize incorrect postings.
        Bad0 = I#{artists => #{}},
        Bad = Bad0#{digest => crypto:hash(sha256, term_to_binary(maps:remove(digest, Bad0), [deterministic]))},
        ?assertEqual({error, invalid_music_index},
            write_load(Path, term_to_binary({ecai_music_metadata_index, 1, Bad})))
    end).

file_policy_test() ->
    with_temp(fun(Path) ->
        ?assertEqual({error, enoent}, erm_music_index_data:load(Path)),
        {ok, I} = erm_music_index_data:build([]),
        ?assertEqual(ok, erm_music_index_data:save(I, Path)),
        {ok, Info} = file:read_file_info(Path),
        %% file_info tuple mode is field8 / tuple element8 on OTP.
        ?assertEqual(8#600, element(8, Info) band 8#777),
        Link = Path ++ ".link",
        ok = file:make_symlink(Path, Link),
        ?assertEqual({error, invalid_index_file}, erm_music_index_data:load(Link)),
        ok = file:delete(Link),
        ?assertMatch({error, _}, erm_music_index_data:save(I, Path ++ "/child"))
    end).

late_catalogue_match_test() ->
    Tracks = [track(integer_to_binary(N), <<"Common">>, [<<"ambient">>], 80)
              || N <- lists:seq(1, 11000)],
    Rare = track(<<"zz-last">>, <<"Rare artist">>, [<<"rare-house">>], 123.45),
    {ok, I} = erm_music_index_data:build(Tracks ++ [Rare]),
    ?assertEqual([Rare], erm_music_index_data:query(I, #{artist => <<"rare artist">>,
        tags => [<<"house">>], tempo => #{min => 123.4, max => 123.5}})).

query_matches_existing_hard_filters_test() ->
    Tracks = fixture(),
    {ok, I} = erm_music_index_data:build(Tracks),
    Contexts = [#{}, #{artist => <<"Artist One">>}, #{tags => [<<"deep house">>]},
        #{tags => [<<"deep">>, <<"house">>]}, #{tags => [<<"rock">>]},
        #{tempo => 124}, #{tempo => #{min => 123.76, max => 124}},
        #{artist => <<"Artist Two">>, tags => [<<"house">>], tempo => 124}],
    lists:foreach(fun(C) ->
        Expected = lists:sort([maps:get(id, T) || T <- Tracks, erm_dj_match:matches(T,C)]),
        ?assertEqual(Expected, ids(erm_music_index_data:query(I,C)))
    end, Contexts).

write_load(Path, Bin) ->
    ok = file:write_file(Path, Bin),
    erm_music_index_data:load(Path).

with_temp(Fun) ->
    Root = os:getenv("MUSIC_INDEX_TMP", "/tmp"),
    Path = filename:join(Root, "music-index-" ++ integer_to_list(erlang:unique_integer([positive]))),
    try Fun(Path) after file:delete(Path) end.
