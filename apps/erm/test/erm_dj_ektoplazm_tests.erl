-module(erm_dj_ektoplazm_tests).
-include_lib("eunit/include/eunit.hrl").

fixture() ->
    {ok, B} = file:read_file(filename:join([filename:dirname(?FILE), "fixtures", "ektoplazm_release.html"])), B.
url() -> <<"https://ektoplazm.com/free-music/example-release">>.

actual_markup_test() ->
    {ok, R} = erm_dj_ektoplazm:parse_release(fixture(), url()),
    ?assertEqual(<<"Example Release">>, maps:get(title, R)),
    ?assertEqual(<<"Example Artist">>, maps:get(artist, R)),
    ?assertEqual([<<"downtempo">>, <<"psy dub">>], maps:get(tags, R)),
    ?assertMatch(#{id := <<"CC-BY-NC-SA-4.0">>, nc := true, sa := true, nd := false}, maps:get(license, R)),
    [First, Second] = maps:get(tracks, R),
    ?assertEqual(<<"First & Light">>, maps:get(title, First)),
    ?assertEqual(<<"Second Track">>, maps:get(title, Second)),
    ?assertEqual(<<"https://ektoplazm.com/audio/example-first.mp3">>, maps:get(media_url, First)),
    ?assertEqual(2, length(maps:get(downloads, R))),
    ?assertEqual(64, byte_size(maps:get(html_sha256, maps:get(license_evidence, R)))).

footer_licence_cannot_authorise_release_test() ->
    HTML = binary:replace(fixture(), <<"Released under a">>, <<"An unrelated link to a">>),
    ?assertEqual({error, missing_release_license}, erm_dj_ektoplazm:parse_release(HTML, url())).

ambiguous_licence_test() ->
    HTML = binary:replace(fixture(), <<"for noncommercial usage.">>,
          <<"or <a href='https://creativecommons.org/licenses/by/4.0/'>another licence</a>.">>),
    ?assertEqual({error, ambiguous_release_license}, erm_dj_ektoplazm:parse_release(HTML, url())).

unsupported_licence_test() ->
    HTML = binary:replace(fixture(), <<"by-nc-sa/4.0/">>, <<"by-nc-sa/4.0/au/">>, [global]),
    ?assertEqual({error, unsupported_release_license}, erm_dj_ektoplazm:parse_release(HTML, url())).

untrusted_media_ignored_test() ->
    HTML = binary:replace(fixture(), <<"https:\\/\\/ektoplazm.com\\/audio\\/example-second.mp3">>,
                                 <<"https:\\/\\/evil.example\\/audio\\/example-second.mp3">>),
    {ok, R} = erm_dj_ektoplazm:parse_release(HTML, url()),
    ?assertEqual(1, length(maps:get(tracks, R))).

release_url_required_test() ->
    ?assertEqual({error, invalid_release_url},
                 erm_dj_ektoplazm:parse_release(fixture(), <<"https://ektoplazm.com/free-music">>)).

malformed_and_large_test() ->
    ?assertMatch({error, _}, erm_dj_ektoplazm:parse_release(<<"<div class='post'><div class='entry'>">>, url())),
    ?assertEqual({error, invalid_html}, erm_dj_ektoplazm:parse_release(binary:copy(<<"x">>, 2097153), url())).

discovery_filters_test() ->
    {ok, URLs} = erm_dj_ektoplazm:parse_discovery(
        <<"<a href='https://ektoplazm.com/free-music/example-release'>yes</a>",
          "<a href='https://ektoplazm.com/free-music/example-release'>duplicate</a>",
          "<a href='https://ektoplazm.com/free-music/example-release#comments'>comments</a>",
          "<a href='https://evil.example/free-music/no'>evil</a>",
          "<a href='https://ektoplazm.com/free-music/page/2'>page</a>">>),
    ?assertEqual([url()], URLs).

catalog_page_test() ->
    Next = <<"<link rel='next' href='https://ektoplazm.com/section/free-music/page/2'>">>,
    Second = binary:replace(fixture(), <<"example-release">>, <<"compilation">>, [global]),
    Page = iolist_to_binary([fixture(), Second, Next]),
    {ok, #{releases := [R1, R2], next := Cursor, skipped := 0}} =
        erm_dj_ektoplazm:parse_catalog_page(Page, <<"https://ektoplazm.com/free-music">>),
    ?assertEqual(<<"https://ektoplazm.com/section/free-music/page/2">>, Cursor),
    ?assertEqual(url(), maps:get(source_url, R1)),
    ?assertNotEqual(maps:get(id, R1), maps:get(id, R2)),
    [A, B] = maps:get(tracks, R1),
    ?assertEqual([95,100], [maps:get(bpm,T) || T <- [A,B]]),
    ?assertEqual(<<"https://ektoplazm.com/files/Example%20-%20MP3.zip">>, maps:get(archive_url,A)),
    ?assertMatch([#{encoding := mp3},#{encoding := flac}], maps:get(downloads,R1)),
    {ok, #{releases := [Same], next := none}} =
        erm_dj_ektoplazm:parse_catalog_page(fixture(), <<"https://ektoplazm.com/style/ambient">>),
    ?assertEqual(R1, Same).

unsigned_catalog_metadata_test() ->
    Html = binary:replace(fixture(), <<"Released under a">>, <<"An unrelated link to a">>),
    {ok,#{releases := [R]}} = erm_dj_ektoplazm:parse_catalog_page(Html, <<"https://ektoplazm.com/free-music">>),
    [T | _] = maps:get(tracks,R),
    ?assertEqual(missing_release_license, maps:get(license_status, T)),
    ?assertNot(maps:is_key(license_evidence,T)),
    ?assertNot(maps:is_key(license,T)),
    ?assertEqual({error,missing_licence},erm_dj_media:permitted(T,#{})).

artist_and_source_alignment_test() ->
    Html = binary:replace(fixture(), <<"https:\\/\\/ektoplazm.com\\/audio\\/example-first.mp3">>,
                                      <<"https:\\/\\/example.org\\/audio\\/example-first.mp3">>),
    VA = binary:replace(Html, <<"<span class=\"t\">Second">>,
         <<"<span class=\"a\">Guest Artist</span> - <span class=\"t\">Second">>),
    {ok,#{releases := [R]}} = erm_dj_ektoplazm:parse_catalog_page(VA, <<"https://ektoplazm.com/style/goa">>),
    [F,S] = maps:get(tracks,R),
    ?assertNot(maps:is_key(media_url,F)),
    ?assertEqual(<<"Second Track">>,maps:get(title,S)),
    ?assertEqual(<<"Guest Artist">>,maps:get(artist,S)),
    ?assertEqual(<<"https://ektoplazm.com/audio/example-second.mp3">>,maps:get(media_url,S)).

album_teaser_test() ->
    Html = binary:replace(fixture(), <<",&quot;https:\\/\\/ektoplazm.com\\/audio\\/example-second.mp3&quot;">>, <<>>),
    {ok,#{releases := [R]}} = erm_dj_ektoplazm:parse_catalog_page(Html, <<"https://ektoplazm.com/style/goa">>),
    Ts = maps:get(tracks,R),
    ?assertEqual(2,length(Ts)),
    ?assert(lists:all(fun(T)->maps:is_key(archive_url,T) andalso not maps:is_key(media_url,T) end,Ts)).

catalog_cursor_validation_test() ->
    URL = <<"https://ektoplazm.com/style/techno">>,
    Next = fun(H) -> erm_dj_ektoplazm:parse_catalog_page(
        iolist_to_binary([fixture(),<<"<link rel='next' href='">>, H, <<"'>">>]),URL) end,
    ?assertMatch({ok,#{next := <<"https://ektoplazm.com/style/techno/page/2">>}},Next(<<"/style/techno/page/2">>)),
    lists:foreach(fun(H)->?assertEqual({error,invalid_catalog_next},Next(H)) end,
        [<<"/style/goa/page/2">>,<<"/style/techno/page/3">>,<<"/style/techno">>,
         <<"https://example.org/style/techno/page/2">>]),
    ?assertMatch({error,_},erm_dj_ektoplazm:parse_catalog_page(fixture(), <<"https://ektoplazm.com/audio/t.mp3">>)),
    ?assertMatch({error,_},erm_dj_ektoplazm:parse_catalog_page(<<"<h1>Not found</h1>">>, URL)).
