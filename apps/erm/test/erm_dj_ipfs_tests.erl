-module(erm_dj_ipfs_tests).
-include_lib("eunit/include/eunit.hrl").

ranked_quota_test() ->
    I = #{old => #{bytes => 12, score => 2, last_used => 5},
          later => #{bytes => 12, score => 2, last_used => 6},
          liked => #{bytes => 24, score => 10},
          playing => #{bytes => 30, score => -4}},
    ?assertEqual({ok, [old, later]}, erm_dj_ipfs:plan(I, [playing], 23, 6, 78)),
    ?assertEqual({ok, [later]}, erm_dj_ipfs:plan(I, #{playing => true, old => true}, 12, 2, 78)),
    ?assertEqual({error, quota_exhausted}, erm_dj_ipfs:plan(I, [playing], 25, 6, 78)),
    ?assertEqual({ok, [old,later,liked]}, erm_dj_ipfs:plan(I, [playing], 0, infinity, 30)),
    ?assertEqual({ok, []}, erm_dj_ipfs:plan(#{}, [], 0, infinity, 0)),
    ?assert(erm_dj_ipfs:charge(262145) > 2*262145),
    ?assertEqual({error, invalid_quota_inventory}, erm_dj_ipfs:plan(#{x => #{}}, [], 0, 1, 0)).

scope_validation_test() ->
    Opts = #{data_dir => "/tmp/fixture"},
    ?assertMatch({error, invalid_catalog_id}, erm_dj_ipfs:drop_track(<<"../../">>, Opts)),
    ?assertMatch({error, invalid_ipfs_api}, erm_dj_ipfs:catalog_root(Opts#{ipfs_api => "http://example.org:5001"})),
    ?assertMatch({error, invalid_ipfs_api}, erm_dj_ipfs:catalog_root(Opts#{ipfs_api => "http://127.0.0.1:5001/elsewhere"})).

snapshot_input_bounds_test() ->
    Id = <<"QmPZ4o2JpbEeEkvX2g9KZ9Pu6eauXS9EYjpeaTcCPZzxGg">>,
    ?assert(erm_dj_ipfs:valid_cid(Id)),
    ?assertNot(erm_dj_ipfs:valid_cid(<<Id/binary, "/catalog">>)),
    ?assertEqual({error,invalid_ipfs_cid}, erm_dj_ipfs:snapshot_pin(<<"/ipns/example.org">>, #{})),
    ?assertEqual({error,invalid_snapshot_limit}, erm_dj_ipfs:snapshot_ls(Id, 4097, #{})),
    ?assertEqual({error,invalid_snapshot_limit}, erm_dj_ipfs:snapshot_cat(Id, 0, #{})),
    ?assertEqual({error,invalid_snapshot_limit}, erm_dj_ipfs:snapshot_cat(Id, (128 bsl 20)+1, #{})),
    ?assertEqual({error,snapshot_timeout}, erm_dj_ipfs:snapshot_ls(Id, 8,
        #{starter_deadline_ms => erlang:monotonic_time(millisecond)-1})),
    ?assertEqual({error,invalid_ipfs_api}, erm_dj_ipfs:snapshot_cat(Id,512,
        #{ipfs_api => "http://example.org:5001"})).

%% Set ERM_TEST_KUBO_API to the HTTP address of a disposable Kubo daemon
%% (offline mode works). Verify the content through Kubo itself by CID.
kubo_roundtrip_test_() ->
    case os:getenv("ERM_TEST_KUBO_API") of
        false -> [];
        Api -> {timeout, 90, fun() -> roundtrip(Api) end}
    end.

roundtrip(Api) ->
    Dir = filename:join("/tmp", "ektoplazm-ipfs-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    Opts = #{data_dir => Dir, ipfs_api => Api},
    Other = Opts#{data_dir => filename:join(Dir, "sibling")},
    URL = <<"https://ektoplazm.com/free-music/fixture">>,
    Release = #{id => binary:encode_hex(crypto:hash(sha256, URL)), title => <<"Synthetic">>, artist => <<"Fixture">>,
        source_url => URL, tags => [<<"ambient">>], source => ektoplazm,
        license => #{id => <<"CC-BY-3.0">>, url => <<"https://creativecommons.org/licenses/by/3.0/">>},
        license_evidence => #{page_url => URL, html_sha256 => binary:encode_hex(crypto:hash(sha256, <<"fixture">>))}},
    try
        {ok, Empty} = erm_dj_ipfs:catalog_root(Opts),
        {ok, Metadata} = erm_dj_ipfs:put_metadata(Release#{local_path => <<"/private">>, score => 100}, Opts),
        Public = jsx:decode(cat(Api, Metadata), [return_maps]),
        ?assertEqual(false, maps:is_key(<<"local_path">>, Public)),
        ?assertEqual(false, maps:is_key(<<"score">>, Public)),
        ?assertEqual(URL, maps:get(<<"source_url">>, Public)),
        {ok, FirstCatalog} = erm_dj_ipfs:catalog_root(Opts),
        ?assertNotEqual(Empty, FirstCatalog),
        {ok, Shorter} = erm_dj_ipfs:put_metadata(Release#{title => <<"S">>}, Opts),
        ?assertNotEqual(Metadata, Shorter),
        {ok, Catalog} = erm_dj_ipfs:catalog_root(Opts),
        ReleaseId = maps:get(id, Release),
        ?assertEqual(cat(Api, Shorter), cat(Api, <<Catalog/binary, "/", ReleaseId/binary, ".json">>)),
        ?assertEqual(cat(Api, Metadata), cat(Api, <<FirstCatalog/binary, "/", ReleaseId/binary, ".json">>)),
        %% Multiple MiB cross Kubo MFS's old nondeterministic DAG flush
        %% boundary as well as the new importer's fixed UnixFS chunks.
        Audio = <<255, 251, 144, 100, (crypto:strong_rand_bytes(5300000))/binary>>,
        {ok, {_, Zip}} = zip:create("test.zip",[{"track.mp3",Audio}],[memory,{compress,[]}]),
        {ok, [Track]} = erm_dj_media:prepare_archive(Release, Zip, Dir, #{}),
        Id = maps:get(id, Track),
        {ok, Media} = erm_dj_ipfs:put_track(Track, Opts),
        {ok, Media} = erm_dj_ipfs:put_track(Track, Other),
        ?assertEqual(Audio, cat(Api, Media)),
        {ok, Before} = erm_dj_ipfs:music_root(Opts),
        {ok, Sibling} = erm_dj_ipfs:music_root(Other),
        {ok,RootLinks} = erm_dj_ipfs:snapshot_ls(Before, 2, Opts),
        ?assertEqual([{<<"audio">>,directory},{<<"catalog">>,directory}],
            lists:sort([{N,Kind} || #{name:=N,type:=Kind} <- RootLinks])),
        ?assertEqual({error,invalid_snapshot_listing}, erm_dj_ipfs:snapshot_ls(Before, 1, Opts)),
        ?assertMatch({ok,unpin}, erm_dj_ipfs:snapshot_pin(Media, Opts)),
        ?assertEqual({ok,Audio}, erm_dj_ipfs:snapshot_cat(Media, byte_size(Audio), Opts)),
        ?assertEqual({error,snapshot_too_large}, erm_dj_ipfs:snapshot_cat(Media, 32, Opts)),
        Attr = jsx:decode(cat(Api, <<Before/binary, "/audio/", Id/binary, "/attribution.json">>), [return_maps]),
        ?assertEqual(Media, maps:get(<<"media_cid">>, Attr)),
        ?assertEqual(false, maps:is_key(<<"cache_root">>, Attr)),
        ?assertEqual(ok, erm_dj_ipfs:drop_track(Id, Opts)),
        ?assertEqual(ok, erm_dj_ipfs:drop_track(Id, Opts)),
        ?assertEqual({ok, Sibling}, erm_dj_ipfs:music_root(Other)),
        ?assertEqual({ok, Catalog}, erm_dj_ipfs:catalog_root(Opts)),
        {ok, After} = erm_dj_ipfs:music_root(Opts),
        ?assertNotEqual(Before, After),
        ?assertEqual(Audio, cat(Api, <<Sibling/binary, "/audio/", Id/binary, "/media">>)),
        ok = erm_dj_ipfs:drop_track(Id, Other)
    after file:del_dir_r(Dir) end.

cat(Api, Cid) ->
    {ok, {{_,200,_}, _, Bytes}} = httpc:request(post,
        {Api ++ "/api/v0/cat?arg=" ++ binary_to_list(Cid), [], "", <<>>},
        [{timeout,10000}], [{body_format,binary}]),
    Bytes.
