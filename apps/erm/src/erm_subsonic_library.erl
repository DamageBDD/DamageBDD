%% Read-only Subsonic views of ERM's existing music catalogue.
%%
%% Original records stay private for the streaming resolver. A request can
%% select only a generated ID; no filename, source URL or IPFS RPC address is
%% exposed by the metadata API. Building a snapshot performs no audio fetch.
-module(erm_subsonic_library).
-export([load/0, build/1, request/3, lookup/2, song/2, entries/1, count/1]).

-define(MAX_TRACKS, 100000).
-define(MAX_METADATA_BYTES, 134217728).
-define(MAX_PAGE, 500).
-define(FOLDER, <<"1">>).

load() ->
    try erm_dj_match:candidates() of
        {ok, Tracks} -> {ok, build(Tracks)};
        {local_pending, Tracks} -> {ok, build(Tracks)};
        {error, _} = Error -> Error;
        _ -> {error, invalid_library_result}
    catch Class:Reason -> {error, {library_load_failed, Class, Reason}} end.

build(Tracks) when is_list(Tracks), length(Tracks) =< ?MAX_TRACKS ->
    case erlang:external_size(Tracks) =< ?MAX_METADATA_BYTES of
        true -> build_bounded(Tracks);
        false -> error(library_too_large)
    end;
build(Tracks) when is_list(Tracks) -> error(library_too_large);
build(_) -> error(invalid_library).

build_bounded(Tracks) ->
    {Original, Rejected} = lists:foldl(fun collect/2, {#{}, 0}, Tracks),
    Rows = [project(T) || {_, T} <- lists:sort(maps:to_list(Original))],
    Groups = lists:foldl(fun(R, Acc) ->
        Id = maps:get(album_id, R),
        Acc#{Id => [R | maps:get(Id, Acc, [])]}
    end, #{}, Rows),
    AlbumData = maps:map(fun album/2, Groups),
    Albums = maps:map(fun(_, A) -> maps:get(public, A) end, AlbumData),
    Songs = maps:from_list([{maps:get(id, R), maps:get(public, R)} || R <- Rows]),
    Originals = maps:from_list([{maps:get(id, R), maps:get(original, R)} || R <- Rows]),
    {Artists, ArtistAlbums} = artists(Rows, AlbumData),
    {Genres, GenreSongs, GenreAlbums} = genres(Rows),
    SongOrder = sort_ids(Songs, fun song_order/1),
    AlbumOrder = sort_ids(Albums, fun album_order/1),
    ArtistOrder = sort_ids(Artists, fun artist_order/1),
    Public = #{songs => [maps:get(I, Songs) || I <- SongOrder],
               albums => [maps:get(I, Albums) || I <- AlbumOrder],
               artists => [maps:get(I, Artists) || I <- ArtistOrder]},
    Revision = hex(crypto:hash(sha256, term_to_binary({Public, Genres}, [deterministic]))),
    #{songs => Songs, albums => Albums, artists => Artists, originals => Originals,
      song_order => SongOrder, album_order => AlbumOrder, artist_order => ArtistOrder,
      album_songs => maps:map(fun(_, A) -> maps:get(songs, A) end, AlbumData),
      artist_albums => ArtistAlbums, genres => Genres, genre_songs => GenreSongs,
      genre_albums => GenreAlbums, revision => Revision, rejected => Rejected,
      last_modified => lists:foldl(fun(R, M) -> max(M, maps:get(mtime, R) * 1000) end, 0, Rows)}.

collect(T, {Rows, Rejected}) when is_map(T) ->
    case text(maps:get(id, T, undefined), <<>>, 256) of
        <<>> -> {Rows, Rejected + 1};
        Id ->
            Record = T#{id => Id},
            Chosen = case maps:find(Id, Rows) of
                error -> Record;
                {ok, Existing} -> prefer(Record, Existing)
            end,
            {Rows#{Id => Chosen}, Rejected}
    end;
collect(_, {Rows, Rejected}) -> {Rows, Rejected + 1}.

%% Managed catalogue rows must win over legacy cached copies: only that
%% source has the current licence, CID and cache-admission checks.
prefer(A, B) ->
    KA = {source_priority(A), term_to_binary(A, [deterministic])},
    KB = {source_priority(B), term_to_binary(B, [deterministic])},
    case KA >= KB of true -> A; false -> B end.

source_priority(#{source := ektoplazm_catalog}) -> 3;
source_priority(#{source := ecdj}) -> 2;
source_priority(#{source := playlist}) -> 1;
source_priority(_) -> 0.

project(T) ->
    Id = opaque(<<"s">>, maps:get(id, T)),
    Artist = text(maps:get(artist, T, undefined), <<"Unknown artist">>, 1024),
    AlbumArtist = text(maps:get(album_artist, T, Artist), Artist, 1024),
    ArtistId = opaque(<<"a">>, fold(Artist)),
    AlbumName = text(maps:get(album, T, undefined), <<"Unknown album">>, 1024),
    AlbumKey = case text(maps:get(release_id, T, undefined), <<>>, 256) of
        <<>> -> {local_album, fold(AlbumArtist), fold(AlbumName)};
        ReleaseId -> {release, ReleaseId}
    end,
    AlbumId = opaque(<<"r">>, AlbumKey),
    Tags = tags(T),
    Mtime = bounded(maps:get(mtime, T, 0), 0, 253402300799, 0),
    Base = #{<<"id">> => Id, <<"parent">> => AlbumId, <<"isDir">> => false,
             <<"title">> => text(maps:get(title, T, undefined), <<"Untitled">>, 1024),
             <<"artist">> => Artist, <<"album">> => AlbumName,
             <<"artistId">> => ArtistId, <<"albumId">> => AlbumId,
             <<"isVideo">> => false, <<"type">> => <<"music">>,
             <<"mediaType">> => <<"song">>, <<"coverArt">> => Id,
             <<"duration">> => duration(maps:get(duration, T, 0)),
             <<"created">> => timestamp(Mtime)},
    Fields = [{<<"track">>, maps:get(track_number, T, undefined), 1, 100000},
              {<<"discNumber">>, maps:get(disc_number, T, undefined), 1, 10000},
              {<<"year">>, maps:get(year, T, undefined), 1, 9999},
              {<<"size">>, maps:get(bytes, T, undefined), 0, 16#7fffffffffffffff}],
    Public0 = lists:foldl(fun({Key, V, Min, Max}, Acc) ->
        case is_integer(V) andalso V >= Min andalso V =< Max of
            true -> Acc#{Key => V};
            false -> Acc
        end
    end, Base, Fields),
    Public1 = case Tags of [Genre | _] -> Public0#{<<"genre">> => Genre}; [] -> Public0 end,
    Public = maps:merge(Public1, format(T)),
    #{id => Id, original => T, public => Public, artist => Artist,
      artist_id => ArtistId, album_id => AlbumId, album => AlbumName,
      album_artist => AlbumArtist, tags => Tags, mtime => Mtime}.

album(Id, Rows0) ->
    Rows = lists:sort(fun(A, B) -> track_order(A) < track_order(B) end, Rows0),
    [First | _] = Rows,
    Names = lists:usort([maps:get(album, R) || R <- Rows]),
    OwnerNames = lists:usort([maps:get(album_artist, R) || R <- Rows]),
    Owner = case lists:usort([fold(N) || N <- OwnerNames]) of
        [_] -> hd(OwnerNames);
        _ -> <<"Various Artists">>
    end,
    OwnerId = opaque(<<"a">>, fold(Owner)),
    Mtime = lists:max([maps:get(mtime, R) || R <- Rows]),
    Length = lists:sum([maps:get(<<"duration">>, maps:get(public, R)) || R <- Rows]),
    Base = #{<<"id">> => Id, <<"name">> => hd(Names), <<"artist">> => Owner,
             <<"artistId">> => OwnerId, <<"songCount">> => length(Rows),
             <<"duration">> => Length, <<"created">> => timestamp(Mtime),
             <<"coverArt">> => maps:get(id, First)},
    Public = lists:foldl(fun(Key, Acc) ->
        Values = lists:usort([V || R <- Rows, {ok, V} <- [maps:find(Key, maps:get(public, R))]]),
        case Values of [V | _] -> Acc#{Key => V}; [] -> Acc end
    end, Base, [<<"year">>, <<"genre">>]),
    #{public => Public, songs => [maps:get(id, R) || R <- Rows],
      owner => Owner, owner_id => OwnerId}.

artists(Rows, Albums) ->
    FromSongs = lists:foldl(fun(R, Acc) ->
        add_artist(maps:get(artist_id, R), maps:get(artist, R),
                   maps:get(album_id, R), maps:get(id, R), Acc)
    end, #{}, Rows),
    All = maps:fold(fun(Id, A, Acc) ->
        add_artist(maps:get(owner_id, A), maps:get(owner, A),
                   Id, hd(maps:get(songs, A)), Acc)
    end, FromSongs, Albums),
    Public = maps:map(fun(Id, A) ->
        #{<<"id">> => Id, <<"name">> => maps:get(name, A),
          <<"albumCount">> => map_size(maps:get(albums, A)),
          <<"coverArt">> => maps:get(cover, A)}
    end, All),
    ByArtist = maps:map(fun(_, A) ->
        lists:sort(fun(AId, BId) ->
            album_order(maps:get(public, maps:get(AId, Albums))) <
            album_order(maps:get(public, maps:get(BId, Albums)))
        end, maps:keys(maps:get(albums, A)))
    end, All),
    {Public, ByArtist}.

add_artist(Id, Name, AlbumId, SongId, Acc) ->
    case maps:find(Id, Acc) of
        error -> Acc#{Id => #{name => Name, albums => #{AlbumId => true}, cover => SongId}};
        {ok, A} ->
            AlbumSet = maps:get(albums, A),
            Acc#{Id => A#{name => min(Name, maps:get(name, A)),
                          albums => AlbumSet#{AlbumId => true},
                          cover => min(SongId, maps:get(cover, A))}}
    end.

genres(Rows) ->
    Groups = lists:foldl(fun(R, Acc) ->
        lists:foldl(fun(Name, G) ->
            Key = fold(Name), Id = maps:get(id, R), AlbumId = maps:get(album_id, R),
            Old = maps:get(Key, G, #{name => Name, songs => #{}, albums => #{}}),
            SS = maps:get(songs, Old), AS = maps:get(albums, Old),
            G#{Key => Old#{name => min(Name, maps:get(name, Old)),
                           songs => SS#{Id => true}, albums => AS#{AlbumId => true}}}
        end, Acc, maps:get(tags, R))
    end, #{}, Rows),
    Ordered = lists:sort(maps:keys(Groups)),
    Public = [begin
        G = maps:get(K, Groups),
        #{<<"value">> => maps:get(name, G), <<"songCount">> => map_size(maps:get(songs, G)),
          <<"albumCount">> => map_size(maps:get(albums, G))}
    end || K <- Ordered],
    {Public, maps:map(fun(_, G) -> maps:get(songs, G) end, Groups),
             maps:map(fun(_, G) -> maps:get(albums, G) end, Groups)}.

lookup(Id, Snapshot) -> find(Id, maps:get(originals, Snapshot)).
song(Id, Snapshot) -> find(Id, maps:get(songs, Snapshot)).
count(Snapshot) -> map_size(maps:get(songs, Snapshot)).
entries(Snapshot) ->
    #{songs => ordered(songs, song_order, Snapshot),
      albums => ordered(albums, album_order, Snapshot),
      artists => ordered(artists, artist_order, Snapshot)}.

request(Action, Params, Snapshot) when is_binary(Action), is_list(Params), is_map(Snapshot) ->
    try
        check_folder(Action, Params),
        dispatch(Action, Params, Snapshot)
    catch
        throw:{subsonic, Code, Message} -> {error, Code, Message};
        error:_ -> {error, 0, <<"Invalid library request">>}
    end;
request(_, _, _) -> {error, 0, <<"Invalid library request">>}.

dispatch(<<"getMusicFolders">>, _, _) ->
    {ok, #{<<"musicFolders">> => #{<<"musicFolder">> =>
        [#{<<"id">> => 1, <<"name">> => <<"ERM music">>}]}}};
dispatch(<<"getArtists">>, _, S) ->
    {ok, #{<<"artists">> => #{<<"ignoredArticles">> => <<>>, <<"index">> => indices(S)}}};
dispatch(<<"getArtist">>, P, S) ->
    Id = required(<<"id">>, P),
    A = require_find(Id, maps:get(artists, S)),
    Albums = [maps:get(I, maps:get(albums, S)) || I <- maps:get(Id, maps:get(artist_albums, S))],
    {ok, #{<<"artist">> => A#{<<"album">> => Albums}}};
dispatch(<<"getAlbum">>, P, S) ->
    Id = required(<<"id">>, P),
    A = require_find(Id, maps:get(albums, S)),
    {ok, #{<<"album">> => A#{<<"song">> => album_songs(Id, S)}}};
dispatch(<<"getSong">>, P, S) ->
    {ok, #{<<"song">> => require_find(required(<<"id">>, P), maps:get(songs, S))}};
dispatch(<<"getIndexes">>, _, S) ->
    %% Returning the full index is permitted even when ifModifiedSince is
    %% supplied, and avoids skipping catalogue changes with unknown mtimes.
    {ok, #{<<"indexes">> => #{<<"lastModified">> => maps:get(last_modified, S),
        <<"ignoredArticles">> => <<>>, <<"index">> => legacy_indices(S), <<"child">> => []}}};
dispatch(<<"getMusicDirectory">>, P, S) ->
    directory(required(<<"id">>, P), S);
dispatch(<<"search3">>, P, S) -> search(<<"searchResult3">>, P, S, id3);
dispatch(<<"search2">>, P, S) -> search(<<"searchResult2">>, P, S, legacy);
dispatch(<<"getAlbumList2">>, P, S) -> album_list(<<"albumList2">>, P, S, id3);
dispatch(<<"getAlbumList">>, P, S) -> album_list(<<"albumList">>, P, S, legacy);
dispatch(<<"getGenres">>, _, S) -> {ok, #{<<"genres">> => #{<<"genre">> => maps:get(genres, S)}}};
dispatch(<<"getSongsByGenre">>, P, S) ->
    Genre = required(<<"genre">>, P),
    Rows = genre_rows(Genre, ordered(songs, song_order, S), genre_songs, S),
    {ok, #{<<"songsByGenre">> => #{<<"song">> => page(Rows, <<"count">>, 10, P)}}};
dispatch(<<"getRandomSongs">>, P, S) ->
    Rows0 = ordered(songs, song_order, S),
    Rows1 = optional_genre(Rows0, genre_songs, P, S),
    Rows = filter_years(Rows1, P),
    Size = number(<<"size">>, P, 10, 0, ?MAX_PAGE),
    {ok, #{<<"randomSongs">> => #{<<"song">> => lists:sublist(shuffle(Rows), Size)}}};
dispatch(<<"getArtistInfo">>, P, S) ->
    artist_info(<<"artistInfo">>, P, S);
dispatch(<<"getArtistInfo2">>, P, S) ->
    artist_info(<<"artistInfo2">>, P, S);
dispatch(<<"getAlbumInfo">>, P, S) ->
    album_info(<<"albumInfo">>, P, S);
dispatch(<<"getAlbumInfo2">>, P, S) ->
    album_info(<<"albumInfo">>, P, S);
dispatch(_, _, _) -> unhandled.

directory(?FOLDER, S) ->
    {ok, #{<<"directory">> => #{<<"id">> => ?FOLDER, <<"name">> => <<"ERM music">>,
        <<"child">> => [artist_child(A) || A <- ordered(artists, artist_order, S)]}}};
directory(Id, S) ->
    case maps:find(Id, maps:get(artists, S)) of
        {ok, A} ->
            Children = [album_child(maps:get(I, maps:get(albums, S))) ||
                        I <- maps:get(Id, maps:get(artist_albums, S))],
            {ok, #{<<"directory">> => #{<<"id">> => Id, <<"parent">> => ?FOLDER,
                <<"name">> => maps:get(<<"name">>, A), <<"child">> => Children}}};
        error ->
            A = require_find(Id, maps:get(albums, S)),
            {ok, #{<<"directory">> => #{<<"id">> => Id,
                <<"parent">> => maps:get(<<"artistId">>, A),
                <<"name">> => maps:get(<<"name">>, A), <<"child">> => album_songs(Id, S)}}}
    end.

artist_child(A) ->
    #{<<"id">> => maps:get(<<"id">>, A), <<"parent">> => ?FOLDER, <<"isDir">> => true,
      <<"title">> => maps:get(<<"name">>, A), <<"artist">> => maps:get(<<"name">>, A),
      <<"artistId">> => maps:get(<<"id">>, A), <<"coverArt">> => maps:get(<<"coverArt">>, A)}.

album_child(A) ->
    (maps:remove(<<"name">>, A))#{
        <<"isDir">> => true, <<"title">> => maps:get(<<"name">>, A),
        <<"album">> => maps:get(<<"name">>, A), <<"albumId">> => maps:get(<<"id">>, A),
        <<"parent">> => maps:get(<<"artistId">>, A)}.

artist_info(Key, P, S) ->
    _ = require_find(required(<<"id">>, P), maps:get(artists, S)),
    {ok, #{Key => #{<<"similarArtist">> => []}}}.
album_info(Key, P, S) ->
    _ = require_find(required(<<"id">>, P), maps:get(albums, S)),
    {ok, #{Key => #{}}}.

search(Key, P, S, Mode) ->
    Q = required_allow_empty(<<"query">>, P),
    Tokens = [T || T <- re:split(fold(binary:replace(Q, <<"*">>, <<" ">>, [global])),
                                <<"\\s+">>, [unicode, {return, binary}, trim]), T =/= <<>>],
    Rows = fun(Kind, Order, Fields) ->
        [R || R <- ordered(Kind, Order, S), matches_query(R, Fields, Tokens)]
    end,
    Artists0 = Rows(artists, artist_order, [<<"name">>]),
    Albums0 = Rows(albums, album_order, [<<"name">>, <<"artist">>]),
    Songs0 = Rows(songs, song_order, [<<"title">>, <<"artist">>, <<"album">>]),
    Artists = search_page(Artists0, <<"artistCount">>, <<"artistOffset">>, P),
    Albums1 = search_page(Albums0, <<"albumCount">>, <<"albumOffset">>, P),
    Songs = search_page(Songs0, <<"songCount">>, <<"songOffset">>, P),
    Albums = case Mode of id3 -> Albums1; legacy -> [album_child(A) || A <- Albums1] end,
    {ok, #{Key => #{<<"artist">> => Artists, <<"album">> => Albums, <<"song">> => Songs}}}.

matches_query(_, _, []) -> true;
matches_query(R, Fields, Tokens) ->
    Text = fold(iolist_to_binary(lists:join(<<" ">>, [maps:get(K, R, <<>>) || K <- Fields]))),
    lists:all(fun(T) -> binary:match(Text, T) =/= nomatch end, Tokens).

album_list(Key, P, S, Mode) ->
    Type = required(<<"type">>, P),
    All = ordered(albums, album_order, S),
    case album_list_rows(Type, All, P, S) of
        unhandled -> unhandled;
        Rows ->
            Page = page(Rows, <<"size">>, 10, P),
            Albums = case Mode of id3 -> Page; legacy -> [album_child(A) || A <- Page] end,
            {ok, #{Key => #{<<"album">> => Albums}}}
    end.

album_list_rows(<<"alphabeticalByName">>, All, _, _) -> All;
album_list_rows(<<"alphabeticalByArtist">>, All, _, _) ->
    lists:sort(fun(A, B) ->
        {fold(maps:get(<<"artist">>, A)), album_order(A)} <
        {fold(maps:get(<<"artist">>, B)), album_order(B)}
    end, All);
album_list_rows(<<"newest">>, All, _, _) ->
    lists:sort(fun(A, B) ->
        {maps:get(<<"created">>, A), maps:get(<<"id">>, A)} >
        {maps:get(<<"created">>, B), maps:get(<<"id">>, B)}
    end, All);
album_list_rows(<<"random">>, All, _, _) -> shuffle(All);
album_list_rows(<<"byGenre">>, All, P, S) ->
    genre_rows(required(<<"genre">>, P), All, genre_albums, S);
album_list_rows(<<"byYear">>, All, P, _) ->
    From = required_number(<<"fromYear">>, P, 0, 9999),
    To = required_number(<<"toYear">>, P, 0, 9999),
    Filtered = [A || A <- All, {ok, Y} <- [maps:find(<<"year">>, A)],
                                  Y >= min(From, To), Y =< max(From, To)],
    lists:sort(fun(A, B) ->
        KA = {maps:get(<<"year">>, A), album_order(A)},
        KB = {maps:get(<<"year">>, B), album_order(B)},
        case From =< To of true -> KA < KB; false -> KA > KB end
    end, Filtered);
album_list_rows(Type, _, _, _)
  when Type =:= <<"frequent">>; Type =:= <<"recent">>; Type =:= <<"starred">>; Type =:= <<"highest">> ->
    unhandled;
album_list_rows(_, _, _, _) -> fail(0, <<"Unsupported album list type">>).

indices(S) ->
    Groups = lists:foldl(fun(A, M) ->
        Key = initial(maps:get(<<"name">>, A)),
        M#{Key => [A | maps:get(Key, M, [])]}
    end, #{}, ordered(artists, artist_order, S)),
    [#{<<"name">> => K, <<"artist">> => lists:reverse(maps:get(K, Groups))} ||
     K <- lists:sort(maps:keys(Groups))].

legacy_indices(S) ->
    [I#{<<"artist">> => [maps:with([<<"id">>, <<"name">>], A) || A <- maps:get(<<"artist">>, I)]}
     || I <- indices(S)].

initial(Name) ->
    case unicode:characters_to_list(Name) of
        [C | _] ->
            First = unicode:characters_to_binary(string:uppercase([C])),
            case re:run(First, <<"^\\p{L}">>, [unicode, {capture, none}]) of
                match -> First;
                _ -> <<"#">>
            end;
        _ -> <<"#">>
    end.

album_songs(Id, S) ->
    [maps:get(I, maps:get(songs, S)) || I <- maps:get(Id, maps:get(album_songs, S))].
ordered(Kind, Order, S) -> [maps:get(I, maps:get(Kind, S)) || I <- maps:get(Order, S)].
sort_ids(Map, Key) ->
    lists:sort(fun(A, B) -> Key(maps:get(A, Map)) < Key(maps:get(B, Map)) end, maps:keys(Map)).
song_order(S) -> {fold(maps:get(<<"title">>, S)), fold(maps:get(<<"artist">>, S)),
                  maps:get(<<"id">>, S)}.
album_order(A) -> {fold(maps:get(<<"name">>, A)), fold(maps:get(<<"artist">>, A)),
                   maps:get(<<"id">>, A)}.
artist_order(A) -> {fold(maps:get(<<"name">>, A)), maps:get(<<"id">>, A)}.
track_order(R) ->
    S = maps:get(public, R),
    {maps:get(<<"discNumber">>, S, 1), maps:get(<<"track">>, S, 100001), song_order(S)}.

shuffle(Rows) ->
    [Row || {_, Row} <- lists:sort([{rand:uniform(), Row} || Row <- Rows])].

genre_rows(Genre, Rows, Kind, S) ->
    Ids = maps:get(fold(Genre), maps:get(Kind, S), #{}),
    [R || R <- Rows, maps:is_key(maps:get(<<"id">>, R), Ids)].
optional_genre(Rows, Kind, P, S) ->
    case param(<<"genre">>, P, undefined) of
        undefined -> Rows;
        Genre when is_binary(Genre) -> genre_rows(Genre, Rows, Kind, S);
        _ -> fail(0, <<"Invalid genre">>)
    end.
filter_years(Rows, P) ->
    From = number(<<"fromYear">>, P, 0, 0, 9999),
    To = number(<<"toYear">>, P, 9999, 0, 9999),
    case From =:= 0 andalso To =:= 9999 of
        true -> Rows;
        false -> [R || R <- Rows, {ok, Y} <- [maps:find(<<"year">>, R)],
                                  Y >= From, Y =< To]
    end.

page(Rows, CountKey, Default, P) ->
    Size = number(CountKey, P, Default, 0, ?MAX_PAGE),
    Offset = number(<<"offset">>, P, 0, 0, 16#7fffffff),
    slice(Rows, Offset, Size).
search_page(Rows, CountKey, OffsetKey, P) ->
    Size = number(CountKey, P, 20, 0, ?MAX_PAGE),
    Offset = number(OffsetKey, P, 0, 0, 16#7fffffff),
    slice(Rows, Offset, Size).
slice(_, _, 0) -> [];
slice(Rows, Offset, Size) ->
    case Offset >= length(Rows) of
        true -> [];
        false -> lists:sublist(Rows, Offset + 1, Size)
    end.

check_folder(<<"getMusicFolders">>, _) -> ok;
check_folder(_, P) ->
    case param(<<"musicFolderId">>, P, ?FOLDER) of
        ?FOLDER -> ok;
        _ -> fail(70, <<"Music folder not found">>)
    end.

required(Key, P) ->
    case required_allow_empty(Key, P) of
        <<>> -> fail(10, <<"Missing parameter: ", Key/binary>>);
        V -> V
    end.
required_allow_empty(Key, P) ->
    case param(Key, P, undefined) of
        undefined -> fail(10, <<"Missing parameter: ", Key/binary>>);
        V when is_binary(V), byte_size(V) =< 8192 ->
            case unicode:characters_to_binary(V, utf8, utf8) of
                V -> V;
                _ -> fail(0, <<"Invalid parameter: ", Key/binary>>)
            end;
        _ -> fail(0, <<"Invalid parameter: ", Key/binary>>)
    end.
required_number(Key, P, Min, Max) ->
    _ = required(Key, P),
    number(Key, P, 0, Min, Max).
number(Key, P, Default, Min, Max) ->
    case param(Key, P, undefined) of
        undefined -> Default;
        V when is_binary(V), byte_size(V) > 0, byte_size(V) =< 10 ->
            N = try binary_to_integer(V) catch _:_ -> invalid end,
            case is_integer(N) andalso N >= Min andalso N =< Max of
                true -> N;
                false -> fail(0, <<"Invalid parameter: ", Key/binary>>)
            end;
        _ -> fail(0, <<"Invalid parameter: ", Key/binary>>)
    end.
param(Key, P, Default) ->
    case [V || {K, V} <- P, K =:= Key] of
        [] -> Default;
        [V] -> V;
        _ -> fail(0, <<"Duplicate parameter: ", Key/binary>>)
    end.
find(Id, Map) ->
    case maps:find(Id, Map) of
        {ok, _} = Found -> Found;
        error -> {error, 70, <<"Media not found">>}
    end.
require_find(Id, Map) ->
    case find(Id, Map) of
        {ok, V} -> V;
        {error, Code, Message} -> fail(Code, Message)
    end.
fail(Code, Message) -> throw({subsonic, Code, Message}).

tags(T) ->
    Raw = case maps:get(tags, T, []) of
        V when is_list(V), length(V) =< 64 -> V;
        _ -> []
    end,
    Genre = text(maps:get(genre, T, undefined), <<>>, 128),
    Values = [B || V <- [Genre | Raw], B <- [text(V, <<>>, 128)], B =/= <<>>],
    Groups = lists:foldl(fun(B, Acc) ->
        Key = fold(B), Acc#{Key => min(B, maps:get(Key, Acc, B))}
    end, #{}, Values),
    [maps:get(K, Groups) || K <- lists:sort(maps:keys(Groups))].

format(T) ->
    Explicit = maps:get(media_format, T, undefined),
    F0 = case Explicit of
        A when is_atom(A), A =/= undefined -> atom_to_binary(A, utf8);
        _ -> text(Explicit, <<>>, 16)
    end,
    Suffix = case F0 of
        <<>> ->
            Path = text(maps:get(path, T, maps:get(local_path, T, undefined)), <<>>, 16384),
            case filename:extension(Path) of
                <<".", Ext/binary>> -> string:lowercase(Ext);
                _ -> case maps:get(source, T, undefined) of
                    ektoplazm_catalog -> <<"mp3">>;
                    _ -> <<>>
                end
            end;
        _ -> string:lowercase(F0)
    end,
    case mime(Suffix) of
        undefined -> #{<<"contentType">> => <<"application/octet-stream">>};
        MIME -> #{<<"suffix">> => Suffix, <<"contentType">> => MIME}
    end.
mime(<<"mp3">>) -> <<"audio/mpeg">>;
mime(<<"flac">>) -> <<"audio/flac">>;
mime(<<"ogg">>) -> <<"audio/ogg">>;
mime(<<"opus">>) -> <<"audio/ogg">>;
mime(<<"wav">>) -> <<"audio/wav">>;
mime(<<"wave">>) -> <<"audio/wav">>;
mime(<<"m4a">>) -> <<"audio/mp4">>;
mime(<<"mp4">>) -> <<"audio/mp4">>;
mime(<<"aac">>) -> <<"audio/aac">>;
mime(<<"aif">>) -> <<"audio/aiff">>;
mime(<<"aiff">>) -> <<"audio/aiff">>;
mime(<<"wma">>) -> <<"audio/x-ms-wma">>;
mime(<<"mka">>) -> <<"audio/x-matroska">>;
mime(<<"ape">>) -> <<"audio/x-ape">>;
mime(<<"wv">>) -> <<"audio/wavpack">>;
mime(_) -> undefined.

text(V, Default, Max) when is_binary(V); is_list(V) ->
    try unicode:characters_to_nfc_binary(V) of
        B when is_binary(B), byte_size(B) =< Max ->
            Clean = re:replace(B, <<"[\\x{0000}-\\x{0008}\\x{000B}\\x{000C}\\x{000E}-\\x{001F}\\x{FFFE}\\x{FFFF}]">>,
                               <<>>, [unicode, global, {return, binary}]),
            case string:trim(Clean) of <<>> -> Default; Trimmed -> Trimmed end;
        _ -> Default
    catch _:_ -> Default end;
text(_, Default, _) -> Default.
fold(B) -> unicode:characters_to_nfkc_binary(string:casefold(string:trim(B))).
duration(N) when is_number(N), N >= 0, N =< 31536000 -> floor(N);
duration(_) -> 0.
bounded(N, Min, Max, _) when is_integer(N), N >= Min, N =< Max -> N;
bounded(_, _, _, Default) -> Default.
timestamp(Seconds) ->
    list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{unit, second}, {offset, "Z"}])).
opaque(Prefix, Value) ->
    Hash = hex(crypto:hash(sha256, term_to_binary(Value, [deterministic]))),
    <<Prefix/binary, "-", Hash/binary>>.
hex(B) -> binary:encode_hex(B, lowercase).
