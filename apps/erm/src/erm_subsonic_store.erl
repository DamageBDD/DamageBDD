%% Private, single-owner Subsonic annotations. Writes are durable before ack.
-module(erm_subsonic_store).
-include_lib("kernel/include/file.hrl").
-export([load/2, save/2, request/5, decorate/2, persistent/1]).

-define(MAX_STATE, 16777216).

new(User) -> #{version => 1, username => User, playlists => #{}, stars => #{},
               ratings => #{}, plays => #{}, queue => #{}, now => #{}}.

load(Path, User) ->
    case file:read_link_info(Path) of
        {error, enoent} -> {ok, new(User)};
        {ok, #file_info{type = regular, size = N, mode = Mode}}
          when N =< ?MAX_STATE, Mode band 8#077 =:= 0 ->
            try
                {ok, Bin} = file:read_file(Path),
                <<131, Tag, _/binary>> = Bin,
                true = Tag =/= 80,
                {Data, N} = binary_to_term(Bin, [safe, used]),
                #{version := 1, username := User, playlists := Ps, stars := Stars,
                  ratings := Ratings, plays := Plays, queue := Queue} = Data,
                true = lists:all(fun is_map/1, [Ps, Stars, Ratings, Plays, Queue]),
                true = safe(Data, 0),
                true = maps:fold(fun(_, #{count := C, last := T}, OK) ->
                    OK andalso is_integer(C) andalso C >= 0 andalso
                    is_integer(T) andalso T >= 0 andalso T =< 253402300799999
                end, true, Plays),
                {ok, Data#{now => #{}}}
            catch _:_ -> {error, invalid_subsonic_state} end;
        {ok, _} -> {error, unsafe_subsonic_state};
        {error, _} -> {error, unreadable_subsonic_state}
    end.

persistent(Data) -> maps:remove(now, Data).

save(Path, Data) ->
    try
        Bin = term_to_binary(persistent(Data), [deterministic]),
        true = byte_size(Bin) =< ?MAX_STATE,
        ok = filelib:ensure_dir(Path),
        Stage = Path ++ "." ++ integer_to_list(erlang:unique_integer([positive, monotonic])) ++ ".tmp",
        {ok, Fd} = file:open(Stage, [write, binary, raw, exclusive]),
        try
            ok = file:change_mode(Stage, 8#600),
            ok = file:write(Fd, Bin),
            ok = file:sync(Fd),
            ok = file:close(Fd),
            ok = file:rename(Stage, Path)
        after file:close(Fd), file:delete(Stage) end,
        ok
    catch _:_ -> {error, state_write_failed} end.

safe(_, Depth) when Depth > 14 -> false;
safe(V, _) when is_binary(V) -> byte_size(V) =< 8192;
safe(V, _) when is_integer(V) -> V >= 0 andalso V =< 16#7fffffffffffffff;
safe(V, _) when is_atom(V) -> lists:member(V, [version, username, playlists, stars,
    ratings, plays, queue, now, count, last, id, name, comment, public, songs,
    created, changed, current, position, changed_by, true, false]);
safe(V, D) when is_map(V), map_size(V) =< 100000 ->
    maps:fold(fun(K, X, Acc) -> Acc andalso safe(K, D + 1) andalso safe(X, D + 1) end, true, V);
safe(V, D) when is_list(V), length(V) =< 10000 -> lists:all(fun(X) -> safe(X, D + 1) end, V);
safe(_, _) -> false.

request(Action, P, L, Data, User) ->
    try dispatch(Action, P, L, Data, User)
    catch throw:{subsonic, Code, Message} -> {{error, Code, Message}, Data};
          _:_ -> {{error, 0, <<"Unable to process library annotation">>}, Data}
    end.

dispatch(<<"getPlaylists">>, P, L, D, User) ->
    self_user(P, User),
    Ps = [playlist_view(V, L, User, false) || {_, V} <- lists:sort(maps:to_list(maps:get(playlists, D)))],
    {{ok, #{<<"playlists">> => #{<<"playlist">> => Ps}}}, D};
dispatch(<<"getPlaylist">>, P, L, D, User) ->
    V = playlist(required(<<"id">>, P), D),
    {{ok, #{<<"playlist">> => playlist_view(V, L, User, true)}}, D};
dispatch(<<"createPlaylist">>, P, L, D, User) ->
    Existing = one(<<"playlistId">>, P, undefined),
    Ps = maps:get(playlists, D),
    Ts = checked_songs(values(<<"songId">>, P), L),
    Now = timestamp(),
    V = case Existing of
        undefined ->
            check(map_size(Ps) < 1000, 0, <<"Playlist limit reached">>),
            Name = text(required(<<"name">>, P), 512),
            #{id => <<"p-", (hex(crypto:strong_rand_bytes(16)))/binary>>, name => Name,
              comment => <<>>, public => false, songs => Ts, created => Now, changed => Now};
        Id -> (playlist(Id, D))#{songs => Ts, changed => Now}
    end,
    Id1 = maps:get(id, V),
    {{ok, #{<<"playlist">> => playlist_view(V, L, User, true)}}, D#{playlists => Ps#{Id1 => V}}};
dispatch(<<"updatePlaylist">>, P, L, D, _User) ->
    Id = required(<<"playlistId">>, P), V = playlist(Id, D),
    OldSongs = maps:get(songs, V),
    Remove = [integer(X, 0, max(0, length(OldSongs) - 1)) || X <- values(<<"songIndexToRemove">>, P)],
    check(OldSongs =/= [] orelse Remove =:= [], 10, <<"Invalid song index">>),
    Added = checked_songs(values(<<"songIdToAdd">>, P), L),
    Remaining = [T || {N, T} <- lists:zip(lists:seq(0, length(OldSongs) - 1), OldSongs),
                       not lists:member(N, Remove)],
    check(length(Remaining) + length(Added) =< 10000, 10, <<"Playlist too large">>),
    V1 = V#{songs => Remaining ++ Added, changed => timestamp(),
            name => text(one(<<"name">>, P, maps:get(name, V)), 512),
            comment => text(one(<<"comment">>, P, maps:get(comment, V)), 4096),
            public => boolean(one(<<"public">>, P, maps:get(public, V)))},
    {{ok, #{}}, D#{playlists => (maps:get(playlists, D))#{Id => V1}}};
dispatch(<<"deletePlaylist">>, P, _L, D, _User) ->
    Id = required(<<"id">>, P), _ = playlist(Id, D),
    {{ok, #{}}, D#{playlists => maps:remove(Id, maps:get(playlists, D))}};
dispatch(Action, P, L, D, _User) when Action =:= <<"star">>; Action =:= <<"unstar">> ->
    Ids = values(<<"id">>, P) ++ values(<<"albumId">>, P) ++ values(<<"artistId">>, P),
    check(Ids =/= [], 10, <<"An item ID is required">>),
    lists:foreach(fun(Id) -> known_item(Id, L) end, Ids),
    Old = maps:get(stars, D), Now = timestamp(),
    New = lists:foldl(fun(Id, Acc) -> case Action of
        <<"star">> -> Acc#{Id => maps:get(Id, Acc, Now)};
        <<"unstar">> -> maps:remove(Id, Acc)
    end end, Old, Ids),
    {{ok, #{}}, D#{stars => New}};
dispatch(Action, _P, L, D, _User) when Action =:= <<"getStarred">>; Action =:= <<"getStarred2">> ->
    E = erm_subsonic_library:entries(L), Stars = maps:get(stars, D),
    Pick = fun(Key) -> [decorate(T, D) || T <- maps:get(Key, E), is_map_key(maps:get(<<"id">>, T), Stars)] end,
    Albums = case Action of <<"getStarred">> -> [legacy_album(A) || A <- Pick(albums)]; _ -> Pick(albums) end,
    Container = case Action of <<"getStarred">> -> <<"starred">>; _ -> <<"starred2">> end,
    {{ok, #{Container => #{<<"artist">> => Pick(artists), <<"album">> => Albums, <<"song">> => Pick(songs)}}}, D};
dispatch(<<"setRating">>, P, L, D, _User) ->
    Id = required(<<"id">>, P), known_item(Id, L),
    Rating = integer(required(<<"rating">>, P), 0, 5), Old = maps:get(ratings, D),
    New = case Rating of 0 -> maps:remove(Id, Old); _ -> Old#{Id => Rating} end,
    {{ok, #{}}, D#{ratings => New}};
dispatch(<<"scrobble">>, P, L, D, _User) ->
    Ids = checked_songs(values(<<"id">>, P), L),
    check(Ids =/= [], 10, <<"A song ID is required">>),
    TimeValues = values(<<"time">>, P),
    Times = case TimeValues of
        [] -> lists:duplicate(length(Ids), erlang:system_time(millisecond));
        _ -> check(length(TimeValues) =:= length(Ids), 10, <<"Mismatched scrobble times">>),
             [integer(T, 0, 253402300799999) || T <- TimeValues]
    end,
    Submission = boolean(one(<<"submission">>, P, true)),
    Client = one(<<"c">>, P, <<"unknown">>),
    D1 = case Submission of
        true ->
            Plays = lists:foldl(fun({Id, Time}, Acc) ->
                Old = maps:get(Id, Acc, #{count => 0, last => 0}),
                Acc#{Id => #{count => maps:get(count, Old) + 1, last => max(Time, maps:get(last, Old))}}
            end, maps:get(plays, D), lists:zip(Ids, Times)),
            D#{plays => Plays, now => maps:remove(Client, maps:get(now, D))};
        false ->
            Recent = maps:filter(fun(_, #{last := T}) -> T > erlang:system_time(millisecond) - 600000 end,
                                 maps:get(now, D)),
            check(map_size(Recent) < 64 orelse is_map_key(Client, Recent), 0, <<"Too many playback clients">>),
            D#{now => Recent#{Client => #{id => lists:last(Ids), last => erlang:system_time(millisecond)}}}
    end,
    {{ok, #{}}, D1};
dispatch(<<"getNowPlaying">>, _P, L, D, User) ->
    Now = erlang:system_time(millisecond),
    Entries = [T#{<<"username">> => User, <<"minutesAgo">> => max(0, (Now - Time) div 60000),
                   <<"playerId">> => erlang:phash2(Client), <<"playerName">> => Client}
        || {Client, #{id := Id, last := Time}} <- maps:to_list(maps:get(now, D)), Time > Now - 600000,
           {ok, T} <- [erm_subsonic_library:song(Id, L)]],
    {{ok, #{<<"nowPlaying">> => #{<<"entry">> => Entries}}}, D};
dispatch(<<"savePlayQueue">>, P, L, D, _User) ->
    Songs = checked_songs(values(<<"id">>, P), L),
    Current = one(<<"current">>, P, case Songs of [] -> <<>>; [First | _] -> First end),
    check(Current =:= <<>> orelse lists:member(Current, Songs), 10, <<"Current song is not in the queue">>),
    Position = integer(one(<<"position">>, P, <<"0">>), 0, 16#7fffffffffffffff),
    Q = #{songs => Songs, current => Current, position => Position,
          changed => timestamp(), changed_by => one(<<"c">>, P, <<"unknown">>)},
    {{ok, #{}}, D#{queue => Q}};
dispatch(<<"getPlayQueue">>, _P, L, D, User) ->
    Q = maps:get(queue, D),
    View = case map_size(Q) of
        0 -> #{<<"entry">> => []};
        _ ->
            Base = #{<<"entry">> => song_views(maps:get(songs, Q), L), <<"username">> => User,
              <<"position">> => maps:get(position, Q), <<"changed">> => maps:get(changed, Q),
              <<"changedBy">> => maps:get(changed_by, Q)},
            case maps:get(current, Q) of <<>> -> Base; C -> Base#{<<"current">> => C} end
    end,
    {{ok, #{<<"playQueue">> => View}}, D};
dispatch(Action, P, L, D, _User) when Action =:= <<"getAlbumList">>; Action =:= <<"getAlbumList2">> ->
    Type = one(<<"type">>, P, <<>>),
    case lists:member(Type, [<<"starred">>, <<"frequent">>, <<"recent">>, <<"highest">>]) of
        true ->
            E = erm_subsonic_library:entries(L),
            Ranked = [{album_score(Type, A, L, D), A} || A <- maps:get(albums, E)],
            Ordered = [decorate(A, D) || {Score, A} <- lists:reverse(lists:sort(Ranked)), Score > 0],
            Size = integer(one(<<"size">>, P, <<"10">>), 0, 500),
            Offset = integer(one(<<"offset">>, P, <<"0">>), 0, 1000000),
            Page = lists:sublist(drop(Offset, Ordered), Size),
            {Key, Albums} = case Action of
                <<"getAlbumList">> -> {<<"albumList">>, [legacy_album(A) || A <- Page]};
                _ -> {<<"albumList2">>, Page}
            end,
            {{ok, #{Key => #{<<"album">> => Albums}}}, D};
        false -> {unhandled, D}
    end;
dispatch(_, _, _, D, _) -> {unhandled, D}.

album_score(<<"starred">>, A, _E, D) ->
    case maps:find(maps:get(<<"id">>, A), maps:get(stars, D)) of {ok, _} -> 1; error -> 0 end;
album_score(<<"highest">>, A, _E, D) -> maps:get(maps:get(<<"id">>, A), maps:get(ratings, D), 0);
album_score(Type, A, L, D) ->
    Id = maps:get(<<"id">>, A),
    Values = [maps:get(SongId, maps:get(plays, D), #{count => 0, last => 0})
              || SongId <- maps:get(Id, maps:get(album_songs, L), [])],
    case Type of
        <<"frequent">> -> lists:sum([maps:get(count, V) || V <- Values]);
        <<"recent">> -> lists:max([0 | [maps:get(last, V) || V <- Values]])
    end.

decorate(M, D) when is_map(M) ->
    Nested = maps:map(fun(_, V) -> decorate(V, D) end, M),
    case maps:find(<<"id">>, M) of
        error -> Nested;
        {ok, Id} ->
            A = case maps:find(Id, maps:get(stars, D)) of
                {ok, When} -> Nested#{<<"starred">> => When}; error -> Nested end,
            B = case maps:find(Id, maps:get(ratings, D)) of
                {ok, Rating} -> A#{<<"userRating">> => Rating}; error -> A end,
            case maps:find(Id, maps:get(plays, D)) of
                {ok, #{count := Count, last := Last}} ->
                    B#{<<"playCount">> => Count, <<"played">> => time_iso(Last)};
                error -> B
            end
    end;
decorate(L, D) when is_list(L) -> [decorate(V, D) || V <- L];
decorate(V, _) -> V.

playlist(Id, D) ->
    case maps:find(Id, maps:get(playlists, D)) of {ok, V} -> V; error -> fail(70, <<"Playlist not found">>) end.

playlist_view(V, L, User, Full) ->
    Songs = song_views(maps:get(songs, V), L),
    Base = #{<<"id">> => maps:get(id, V), <<"name">> => maps:get(name, V),
      <<"comment">> => maps:get(comment, V), <<"owner">> => User, <<"public">> => maps:get(public, V),
      <<"songCount">> => length(Songs), <<"duration">> => lists:sum([maps:get(<<"duration">>, S, 0) || S <- Songs]),
      <<"created">> => maps:get(created, V), <<"changed">> => maps:get(changed, V)},
    WithCover = case Songs of [] -> Base; [First | _] -> Base#{<<"coverArt">> => maps:get(<<"id">>, First)} end,
    case Full of true -> WithCover#{<<"entry">> => Songs}; false -> WithCover end.

song_views(Ids, L) -> [T || Id <- Ids, {ok, T} <- [erm_subsonic_library:song(Id, L)]].
checked_songs(Ids, L) ->
    check(length(Ids) =< 10000, 10, <<"Too many songs">>),
    lists:foreach(fun(Id) -> case erm_subsonic_library:song(Id, L) of
        {ok, _} -> ok; _ -> fail(70, <<"Song not found">>) end end, Ids), Ids.
known_item(Id, L) ->
    check(lists:any(fun(Key) -> maps:is_key(Id, maps:get(Key, L)) end, [songs, albums, artists]),
          70, <<"Library item not found">>).
self_user(P, User) -> check(one(<<"username">>, P, User) =:= User, 50, <<"User not authorized">>).
legacy_album(A) -> A#{<<"isDir">> => true, <<"title">> => maps:get(<<"name">>, A),
                       <<"parent">> => maps:get(<<"artistId">>, A, <<"1">>)}.
drop(0, L) -> L;
drop(_, []) -> [];
drop(N, [_ | T]) -> drop(N - 1, T).
values(K, P) -> [V || {Key, V} <- P, Key =:= K].
one(K, P, Default) -> case values(K, P) of [] -> Default; [V] -> V; _ -> fail(10, <<"Duplicate scalar parameter">>) end.
required(K, P) -> case one(K, P, undefined) of
    undefined -> fail(10, <<"Missing parameter: ", K/binary>>);
    <<>> -> fail(10, <<"Empty parameter: ", K/binary>>);
    V -> V
end.
text(V, Max) when is_binary(V), byte_size(V) =< Max -> V;
text(_, _) -> fail(10, <<"Text value too long">>).
integer(V, Min, Max) ->
    try binary_to_integer(V) of N when N >= Min, N =< Max -> N; _ -> fail(10, <<"Invalid number">>)
    catch error:_ -> fail(10, <<"Invalid number">>) end.
boolean(true) -> true;
boolean(false) -> false;
boolean(<<"true">>) -> true;
boolean(<<"false">>) -> false;
boolean(_) -> fail(10, <<"Invalid boolean">>).
timestamp() -> time_iso(erlang:system_time(millisecond)).
time_iso(Millis) when is_integer(Millis), Millis >= 0, Millis =< 253402300799999 ->
    list_to_binary(calendar:system_time_to_rfc3339(Millis, [{unit, millisecond}, {offset, "Z"}]));
time_iso(_) -> <<"1970-01-01T00:00:00.000Z">>.
hex(B) -> binary:encode_hex(B, lowercase).
check(true, _, _) -> ok;
check(false, C, M) -> fail(C, M).
fail(C, M) -> throw({subsonic, C, M}).
