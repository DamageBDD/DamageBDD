%% Loadable, private ECAI music metadata postings. Audio is never embedded.
%% This OTP-only representation also works in an ERM user VM without ECAI/NIFs.
-module(erm_music_index_data).
-include_lib("kernel/include/file.hrl").
-export([build/1, query/2, records/1, digest/1, stats/1, save/2, load/1]).

-define(SCHEMA, <<"ecai-music-metadata-index/v1">>).
-define(MAX_ROWS, 100000).
-define(MAX_BYTES, 134217728).

build(Tracks) when is_list(Tracks), length(Tracks) =< ?MAX_ROWS ->
    try
        {Rows, Rejected, _} = lists:foldl(fun collect/2, {#{}, 0, 0}, Tracks),
        {Artists, Genres, Bpms} = maps:fold(fun index_record/3, {#{}, #{}, #{}}, Rows),
        Data = #{schema => ?SCHEMA, records => Rows, ids => lists:sort(maps:keys(Rows)),
                 artists => Artists, genres => Genres, bpms => Bpms, rejected => Rejected},
        {ok, Data#{digest => hash(Data)}}
    catch throw:Reason -> {error, Reason} end;
build(_) -> {error, invalid_music_metadata}.

collect(Track, {Rows, Rejected, Bytes}) ->
    case normalize(Track) of
        {ok, T = #{id := Id}} ->
            case maps:find(Id, Rows) of
                error ->
                    Total = Bytes + erlang:external_size(T),
                    case Total =< ?MAX_BYTES div 3 of
                        true -> {Rows#{Id => T}, Rejected, Total};
                        false -> throw(index_metadata_too_large)
                    end;
                {ok, T} -> {Rows, Rejected, Bytes};
                {ok, _} -> throw({duplicate_music_id, Id})
            end;
        error -> {Rows, Rejected + 1, Bytes}
    end.

%% Unknown fields cannot smuggle executable Erlang terms into the snapshot.
normalize(T) when is_map(T) ->
    try
        Clean = maps:with(track_keys(), T),
        true = safe_value(Clean, 0),
        Id = text(maps:get(id, Clean), 256),
        true = byte_size(Id) > 0,
        Title = text(maps:get(title, Clean), 1024),
        Artist = text(maps:get(artist, Clean, <<"Unknown artist">>), 1024),
        Tags0 = maps:get(tags, Clean, []),
        true = is_list(Tags0) andalso length(Tags0) =< 64,
        Tags = [text(Tag, 128) || Tag <- Tags0],
        case maps:find(bpm, Clean) of
            error -> ok;
            {ok, B} -> true = is_number(B) andalso B >= 20 andalso B =< 400
        end,
        {ok, Clean#{id => Id, title => Title, artist => Artist, tags => Tags}}
    catch _:_ -> error end;
normalize(_) -> error.

track_keys() ->
    [id, title, artist, album, mtime, tags, bpm, path, source, playlist_id, local_path,
     sha256, license, license_evidence, release_id, source_url, archive_name,
     bytes, media_format, cache_root, media_kind, media_url, track_number].

safe_value(_, Depth) when Depth > 12 -> false;
safe_value(V, _) when is_binary(V) -> byte_size(V) =< 16384;
safe_value(V, _) when is_integer(V) -> V >= -9223372036854775808 andalso V =< 9223372036854775807;
safe_value(V, _) when is_float(V) -> V >= -1.0e15 andalso V =< 1.0e15;
safe_value(V, _) when is_atom(V) -> lists:member(V, atom_vocabulary());
safe_value(V, D) when is_list(V), length(V) =< 4096 ->
    lists:all(fun(E) -> safe_value(E, D + 1) end, V);
safe_value(V, D) when is_map(V), map_size(V) =< 64 ->
    maps:fold(fun(K, E, Acc) -> Acc andalso safe_key(K) andalso safe_value(E, D + 1) end, true, V);
safe_value(_, _) -> false.

safe_key(K) when is_binary(K) -> byte_size(K) =< 256;
safe_key(K) when is_atom(K) -> lists:member(K, atom_vocabulary());
safe_key(_) -> false.

atom_vocabulary() ->
    track_keys() ++ [true, false, undefined, playlist, ecdj, ektoplazm, preview,
                    audio, flac, mp3, wav, ogg, opus, m4a, zip, url, version,
                    nc, nd, sa, page_url, html_sha256, kind, license_url,
                    release_page_assertion].

text(V, Bound) when is_binary(V); is_list(V) ->
    B = unicode:characters_to_binary(V),
    true = is_binary(B) andalso byte_size(B) =< Bound,
    B.

index_record(Id, Track, {Artists, Genres, Bpms}) ->
    A = posting(fold(maps:get(artist, Track)), Id, Artists),
    Tokens = lists:usort(lists:append([words(T) || T <- maps:get(tags, Track)])),
    G = lists:foldl(fun(Token, Acc) -> posting(Token, Id, Acc) end, Genres, Tokens),
    B = case maps:find(bpm, Track) of
        {ok, Tempo} -> posting(floor(Tempo), Id, Bpms);
        error -> Bpms
    end,
    {A, G, B}.

posting(Key, Id, Map) ->
    Set = maps:get(Key, Map, #{}),
    Map#{Key => Set#{Id => true}}.

%% Intersect the smallest postings first. Exact post-filtering preserves
%% multiword genre semantics and fractional tempo boundaries.
query(Index, Context) when is_map(Context) ->
    try
        Sets = candidate_sets(Index, Context),
        Ids = case lists:sort(fun(A, B) -> map_size(A) =< map_size(B) end, Sets) of
            [] -> maps:get(ids, Index);
            [First | Rest] ->
                lists:sort([Id || Id <- maps:keys(First),
                    lists:all(fun(Set) -> maps:is_key(Id, Set) end, Rest)])
        end,
        Rows = maps:get(records, Index),
        [Track || Id <- Ids, Track <- [maps:get(Id, Rows)], matches(Track, Context)]
    catch _:_ -> [] end;
query(_, _) -> [].

candidate_sets(Index, C) ->
    A = case maps:get(artist, C, undefined) of
        undefined -> [];
        Artist -> [maps:get(fold(Artist), maps:get(artists, Index), #{})]
    end,
    G = case maps:get(tags, C, []) of
        Tags when is_list(Tags), length(Tags) =< 64 ->
            Tokens = lists:usort(lists:append([words(T) || T <- Tags])),
            [maps:get(Token, maps:get(genres, Index), #{}) || Token <- Tokens];
        _ -> [#{}]
    end,
    B = case maps:get(tempo, C, undefined) of
        undefined -> [];
        #{min := Min, max := Max} when is_number(Min), is_number(Max) ->
            [tempo_set(Min, Max, maps:get(bpms, Index))];
        Target when is_number(Target) ->
            [tempo_set(Target - 5, Target + 5, maps:get(bpms, Index))];
        _ -> [#{}]
    end,
    A ++ G ++ B.

tempo_set(Min, Max, Bpms) when Min =< Max, Min =< 400, Max >= 20 ->
    lists:foldl(fun(Bucket, Acc) -> maps:merge(Acc, maps:get(Bucket, Bpms, #{})) end,
                #{}, lists:seq(floor(max(20, Min)), floor(min(400, Max))));
tempo_set(_, _, _) -> #{}.

matches(T, C) ->
    artist_matches(T, maps:get(artist, C, undefined)) andalso
    tags_match(maps:get(tags, T), maps:get(tags, C, [])) andalso
    tempo_matches(maps:get(bpm, T, undefined), maps:get(tempo, C, undefined)).
artist_matches(_, undefined) -> true;
artist_matches(T, Artist) -> fold(maps:get(artist, T)) =:= fold(Artist).
tags_match(_, []) -> true;
tags_match(Tags, Requested) when is_list(Requested) ->
    lists:all(fun(R) ->
        Needle = words(R),
        Needle =/= [] andalso lists:any(fun(T) ->
            Haystack = words(T),
            lists:all(fun(W) -> lists:member(W, Haystack) end, Needle)
        end, Tags)
    end, Requested);
tags_match(_, _) -> false.
tempo_matches(_, undefined) -> true;
tempo_matches(B, #{min := Min, max := Max}) when is_number(B), is_number(Min), is_number(Max) ->
    B >= Min andalso B =< Max;
tempo_matches(B, Target) when is_number(B), is_number(Target) -> abs(B - Target) =< 5;
tempo_matches(_, _) -> false.

fold(V) ->
    unicode:characters_to_binary(string:casefold(string:trim(unicode:characters_to_list(V)))).
words(V) -> re:split(fold(V), <<"[\\s_/-]+">>, [{return, binary}, trim]).

records(Index) ->
    Rows = maps:get(records, Index),
    [maps:get(Id, Rows) || Id <- maps:get(ids, Index)].
digest(Index) -> maps:get(digest, Index).
stats(Index) ->
    #{tracks => map_size(maps:get(records, Index)),
      artists => map_size(maps:get(artists, Index)),
      genre_tokens => map_size(maps:get(genres, Index)),
      bpm_buckets => map_size(maps:get(bpms, Index)),
      rejected => maps:get(rejected, Index), schema => ?SCHEMA}.

hash(Data) -> crypto:hash(sha256, term_to_binary(Data, [deterministic])).

save(Index, Path) ->
    try
        ok = validate(Index),
        Bin = term_to_binary({ecai_music_metadata_index, 1, Index}, [deterministic]),
        true = byte_size(Bin) =< ?MAX_BYTES,
        atomic_write(Path, Bin)
    catch _:_ -> {error, invalid_music_index} end.

atomic_write(Path0, Bin) ->
    Path = filename:absname(Path0),
    case filelib:ensure_dir(Path) of
        ok ->
            Tmp = Path ++ ".tmp-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
            case file:open(Tmp, [write, binary, raw, exclusive]) of
                {ok, F} ->
                    Result = try
                        ok = file:change_mode(Tmp, 8#600),
                        ok = file:write(F, Bin), ok = file:sync(F), ok = file:close(F),
                        file:rename(Tmp, Path)
                    catch C:R -> {error, {index_write_failed, C, R}}
                    after file:close(F) end,
                    case Result of ok -> ok; _ -> file:delete(Tmp), Result end;
                Error -> Error
            end;
        Error -> Error
    end.

load(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, size = Size}} when Size =< ?MAX_BYTES ->
            case file:read_file(Path) of
                {ok, <<131, 80, _/binary>>} -> {error, compressed_index_not_supported};
                {ok, Bin} when byte_size(Bin) =< ?MAX_BYTES -> decode(Bin);
                {ok, _} -> {error, index_too_large};
                Error -> Error
            end;
        {ok, #file_info{size = Size}} when Size > ?MAX_BYTES -> {error, index_too_large};
        {ok, _} -> {error, invalid_index_file};
        Error -> Error
    end.

decode(Bin) ->
    try
        {{ecai_music_metadata_index, 1, Index}, Used} = binary_to_term(Bin, [safe, used]),
        true = Used =:= byte_size(Bin),
        ok = validate(Index),
        {ok, Index}
    catch _:_ -> {error, invalid_music_index} end.

validate(Index) ->
    #{schema := ?SCHEMA, records := Rows, ids := Ids, artists := Artists,
      genres := Genres, bpms := Bpms, rejected := Rejected, digest := Digest} = Index,
    true = map_size(Index) =:= 8,
    true = is_map(Rows) andalso map_size(Rows) =< ?MAX_ROWS,
    true = is_integer(Rejected) andalso Rejected >= 0 andalso Rejected =< ?MAX_ROWS,
    true = is_binary(Digest) andalso byte_size(Digest) =:= 32,
    true = is_list(Ids) andalso length(Ids) =:= map_size(Rows),
    true = Ids =:= lists:sort(maps:keys(Rows)),
    true = is_map(Artists) andalso map_size(Artists) =< ?MAX_ROWS,
    true = is_map(Genres) andalso map_size(Genres) =< ?MAX_ROWS * 64 * 64,
    true = is_map(Bpms) andalso map_size(Bpms) =< 381,
    maps:foreach(fun(Id, T) -> {ok, T} = normalize(T), Id = maps:get(id, T) end, Rows),
    validate_postings(Artists, Rows, artist),
    validate_postings(Genres, Rows, genre),
    validate_postings(Bpms, Rows, bpm),
    %% Coverage checks prevent a well-formed but incomplete postings table from
    %% silently hiding a track. No media reads or external extraction occur.
    maps:foreach(fun(Id, T) ->
        true = maps:is_key(Id, maps:get(fold(maps:get(artist, T)), Artists)),
        lists:foreach(fun(Token) -> true = maps:is_key(Id, maps:get(Token, Genres)) end,
            lists:usort(lists:append([words(Tag) || Tag <- maps:get(tags, T)]))),
        case maps:find(bpm, T) of
            error -> ok;
            {ok, Tempo} -> true = maps:is_key(Id, maps:get(floor(Tempo), Bpms))
        end
    end, Rows),
    Digest = hash(maps:remove(digest, Index)),
    ok.

validate_postings(Postings, Rows, Kind) ->
    maps:foreach(fun(Key, Set) ->
        true = is_map(Set) andalso map_size(Set) > 0 andalso map_size(Set) =< ?MAX_ROWS,
        maps:foreach(fun(Id, true) ->
            T = maps:get(Id, Rows),
            true = posting_matches(Kind, Key, T)
        end, Set)
    end, Postings).
posting_matches(artist, Key, T) -> Key =:= fold(maps:get(artist, T));
posting_matches(genre, Key, T) ->
    lists:any(fun(Tag) -> lists:member(Key, words(Tag)) end, maps:get(tags, T));
posting_matches(bpm, Key, T) ->
    is_integer(Key) andalso Key >= 20 andalso Key =< 400 andalso
    case maps:find(bpm, T) of {ok, Tempo} -> Key =:= floor(Tempo); error -> false end.
