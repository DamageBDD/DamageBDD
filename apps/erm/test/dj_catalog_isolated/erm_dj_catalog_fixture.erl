%% A deterministic two-page source and an observable IPFS service.
%% Only network operations are replaced; admission and disk writes use production code.
-module(erm_dj_catalog_fixture).
-export([start/0, count/1, toggle/2, id/1, audio/0, catalog_seeds/0, catalog_page/1,
         load/2, audio/4, fetch_track/3, store_track/4, remove_track/2, verify_track/1,
         put_track/2, drop_track/2, put_metadata/2, catalog_root/1, music_root/1]).

start() -> ets:new(?MODULE, [named_table,public,set]).
count(Key) -> ets:lookup_element(?MODULE, {count,Key}, 2, 0).
bump(Key) -> ets:update_counter(?MODULE, {count,Key}, 1, {{count,Key},0}).
toggle(Key, On) -> ets:insert(?MODULE, {{flag,Key},On}).
enabled(Key) -> ets:lookup_element(?MODULE, {flag,Key}, 2, false).
id(N) -> binary:encode_hex(crypto:hash(sha256, integer_to_binary(N)), lowercase).
audio() -> <<255,251,144,100,0:32768>>.

catalog_seeds() -> [<<"https://ektoplazm.com/free-music">>].
catalog_page(URL) ->
    bump({page,URL}),
    case {enabled(source_offline), URL} of
        {true, _} -> {error, offline};
        {false, <<"https://ektoplazm.com/free-music">>} ->
            {ok,#{releases => [release(1),release(2)],
                  next => <<"https://ektoplazm.com/free-music/page/2">>, skipped => 0}};
        {false, <<"https://ektoplazm.com/free-music/page/2">>} ->
            Ns = case enabled(large_catalog) of true -> lists:seq(2,20); false -> [2,3] end,
            {ok,#{releases => [release(N) || N <- Ns], next => none, skipped => 0}}
    end.

styles(6) -> [<<"progressive">>,<<"morning">>];
styles(7) -> [<<"morning">>,<<"progressive">>,<<"psytrance">>];
styles(8) -> [<<"progressive">>];
styles(9) -> [<<"morning">>];
styles(10) -> [<<"progressive">>,<<"downtempo">>];
styles(11) -> [<<"downtempo">>,<<"progressive">>];
styles(N) -> [lists:nth(1 + ((N-1) rem 3),[<<"ambient">>,<<"goa">>,<<"downtempo">>])].

release(N) ->
    Num = integer_to_binary(N),
    Page = <<"https://ektoplazm.com/free-music/test-",Num/binary>>,
    Zip = <<"https://ektoplazm.com/files/Test%20",Num/binary,"%20-%20MP3.zip">>,
    CC = <<"https://creativecommons.org/licenses/by/4.0/">>,
    Album = <<"Album ",Num/binary>>,
    Base = #{source => ektoplazm, source_url => Page, artist => <<"Artist">>, tags => styles(N),
             license => #{id => <<"CC-BY-4.0">>,url => CC},
             license_evidence => #{page_url => Page,html_sha256 => id(N),license_url => CC}},
    Rights = case N=:=1 andalso enabled(withdraw_license) of
        true -> maps:without([license,license_evidence],Base);
        false -> Base
    end,
    ReleaseId = id(N+100),
    Title = case enabled({updated_track,N}) of
        true -> <<"Track ",Num/binary," updated">>;
        false -> <<"Track ",Num/binary>>
    end,
    Track = Rights#{id => id(N), album => Album, release_id => ReleaseId,
                  title => Title, track_number => 1,
                  archive_url => Zip, media_kind => full},
    Rights#{id => ReleaseId, title => Album, display_title => Album, tracks => [Track],
          downloads => [#{format => zip,url => Zip}]}.

load(Root, Opts) ->
    bump(starter_load),
    Progress=maps:get(starter_progress,Opts),
    Progress(#{releases=>1,total_releases=>2,tracks=>1,recordings=>0}),
    wait_if_enabled(hold_starter),
    case enabled(starter_offline) of
        true -> {error,starter_offline};
        false ->
            N = case Root of
                <<"QmPZ4o2JpbEeEkvX2g9KZ9Pu6eauXS9EYjpeaTcCPZzxGg">> -> 4;
                _ -> 5
            end,
            Release = release(N),
            [Track] = maps:get(tracks,Release),
            Id = maps:get(id,Track),
            Identity = maps:with([id,release_id,title,artist,album,source_url,track_number,
                                  license,license_evidence,archive_url,media_kind],Track),
            Ref = #{root=>Root,bytes=>byte_size(audio()),sha256=>binary:encode_hex(crypto:hash(sha256,audio())),
                    media_cid=><<"QmFixtureAudio">>,identity=>Identity},
            %% Include an older source copy to exercise concurrent seed/live conflict resolution.
            Overlap = release(1),
            {ok,#{pin=>recursive,releases=>[Overlap#{title=><<"Earlier snapshot title">>},Release],
                  audio=>#{Id=>Ref}}}
    end.

audio(#{id:=Id}, #{bytes:=Bytes}, Limit, _) ->
    bump({starter_audio,Id}),
    case Bytes =< Limit of
        false -> {error,size_limit};
        true -> case enabled(damaged_starter_audio) of
            true->{error,starter_hash_mismatch};
            false->{ok,audio()}
        end
    end.
fetch_track(#{id := Id}, Opts, Limit) ->
    bump({fetch,Id}),
    case enabled(hold_http) of
        true ->
            %% The production HTTP callback runs in a nested Gun request worker.
            Notify=maps:get(http_progress,Opts),
            spawn_link(fun()->Notify({1024,4096}) end),
            wait_if_enabled(hold_http),
            Notify(done);
        false -> ok
    end,
    wait_if_enabled(hold_fetch),
    case {enabled(slow_fetch),enabled(fetch_offline),byte_size(audio()) =< Limit} of
        {_,true,_} -> {error, archive_offline};
        {_,_,false} -> {error, audio_too_large};
        {true,false,true} -> timer:sleep(80), {ok,audio()};
        {false,false,true} -> {ok,audio()}
    end.
store_track(D, Bin, Dir, Opts) -> erm_dj_media:store_track(D,Bin,Dir,Opts).
remove_track(Dir,Id) -> erm_dj_media:remove_track(Dir,Id).
verify_track(T) -> wait_if_enabled(hold_verify), erm_dj_media:verify_track(T).

put_track(#{id := Id}, _) ->
    bump({put,Id}),
    wait_if_enabled(hold_put),
    case enabled(ipfs_offline) of
        true -> {error, ipfs_offline};
        false -> {ok,<<"QmFixtureAudio">>}
    end.
drop_track(Id, _) ->
    bump({drop,Id}),
    case enabled(drop_offline) of true -> {error,ipfs_offline}; false -> ok end.
put_metadata(#{id := Id}, _) ->
    bump({metadata,Id}),
    case enabled(metadata_offline) of
        true -> {error, ipfs_offline};
        false -> {ok, <<"QmFixtureRelease">>}
    end.
catalog_root(_) -> {ok, <<"QmFixtureCatalog">>}.
music_root(_) -> {ok, <<"QmFixtureMusic">>}.

wait_if_enabled(Key) ->
    case enabled(Key) of
        true -> timer:sleep(10), wait_if_enabled(Key);
        false -> ok
    end.
