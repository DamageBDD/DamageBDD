%% Constrain the local music catalogue before asking ECAI to rank it.
%% No model output becomes a path, URL, executable or fabricated recording.
-module(erm_dj_match).
-include("erm_playlist.hrl").
-export([recommend/3, recommend/4, play/1, candidates/0, diagnostics/0, matches/2, parse_bpm/1,
         from_playlist/1, constrain/3]).

recommend(Context, Recent, Limit) ->
    recommend(Context, Recent, Limit, fun(_) -> ok end).

recommend(Context, Recent, Limit, Progress) when is_map(Context), is_list(Recent),
        is_integer(Limit), Limit > 0, Limit =< 100, is_function(Progress,1) ->
    guarded(fun() ->
        Progress(scanning),
        case candidates() of
            {ok, Tracks} ->
                Progress(matching),
                case constrain(Tracks, Context, Recent) of
                    [] ->
                        Kind = case Tracks of [] -> empty_library; _ -> no_matching_tracks end,
                        {error, {Kind, match_diagnostics(Tracks,Context)}};
                    Allowed ->
                        C = rank_context(Context, Recent),
                        rank(Allowed, C, Limit)
                end;
            Error -> Error
        end
    end);
recommend(_, _, _, _) -> {error, invalid_music_request}.

candidates() -> guarded(fun() ->
    case erm_dj:start() of
        {ok, _} ->
            case erm_dj:tracks() of
                {ok, Cached} ->
                    %% A restored queue is not proof of a current music index.
                    %% Coalesce with the background scan and wait for metadata.
                    %% Offline roots must not prevent usable explicit/cache rows
                    %% from playing; scan_status retains the failure details.
                    case playlist:ensure_scanned() of
                        {ok,_} -> {ok, available_tracks(Cached)};
                        {error,{no_media_dirs_available,_}} -> {ok, available_tracks(Cached)};
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end
end).

available_tracks(Cached) ->
    Opts = application:get_env(erm, dj, #{}),
    %% Never route cached audio around its manifest/licence checks.
    CachePaths = [text(maps:get(local_path,T,<<>>)) || T <- Cached],
    Local = [from_playlist(T) || {_,T=#track{path=P}} <- playlist:all(),
        local_audio(P), not lists:member(text(P), CachePaths), not in_cache(P, Opts)],
    Trusted = [cached(T) || T <- Cached, erm_dj_media:permitted(T, Opts) =:= ok],
    lists:sublist(Trusted ++ Local, 10000).

%% Read-only inspection: never start the DJ, trigger a scan or change playback.
diagnostics() -> guarded(fun() ->
    Cached = case whereis(erm_dj) of
        undefined -> [];
        _ -> case erm_dj:tracks() of {ok,Ts} -> Ts; _ -> [] end
    end,
    catalogue_diagnostics(available_tracks(Cached))
end).

catalogue_diagnostics(Tracks) ->
    #{audio_tracks => length(Tracks),
      local_audio_tracks => length([T || T <- Tracks, maps:get(source,T) =:= playlist]),
      genre_tagged => length([T || T <- Tracks, maps:get(tags,T,[]) =/= []]),
      bpm_tagged => length([T || T <- Tracks, maps:is_key(bpm,T)]),
      scan => playlist:scan_status()}.

match_diagnostics(Tracks, Context) ->
    BeforeTempo = [T || T <- Tracks, matches(T,maps:remove(tempo,Context))],
    BeforeGenre = [T || T <- Tracks, matches(T,maps:remove(tags,Context))],
    (catalogue_diagnostics(Tracks))#{request => maps:with([artist,tags,tempo],Context),
        before_tempo => length(BeforeTempo),
        before_genre => length(BeforeGenre),
        bpm_tagged_before_tempo => length([T || T <- BeforeTempo,maps:is_key(bpm,T)]),
        genre_tagged_before_genre => length([T || T <- BeforeGenre,maps:get(tags,T,[]) =/= []])}.

from_playlist(#track{id=Id,path=P,title=Title,artist=Artist,genre=Genre,bpm=Bpm}) ->
    Fallback = filename:rootname(filename:basename(P)),
    T = #{id => <<"local:",(integer_to_binary(Id))/binary>>, source => playlist,
          playlist_id => Id, path => text(P), title => fallback(Title, Fallback),
          artist => fallback(Artist, <<"Unknown artist">>),
          tags => genre_tags(Genre)},
    with_bpm(T, Bpm).

cached(T) ->
    Clean = maps:remove(bpm,T),
    with_bpm(Clean#{source => ecdj, path => text(maps:get(local_path,T)),
                   artist => fallback(maps:get(artist,T,undefined), <<"Unknown artist">>)},
             maps:get(bpm,T,undefined)).

with_bpm(T, Value) ->
    case parse_bpm(Value) of undefined -> T; B -> T#{bpm => B} end.

rank(Tracks, Context, Limit) ->
    %% The current ECAI baseline scores integer BPM. Preserve tag precision in
    %% the hard filter and returned track; round only its scoring input.
    Input = [case maps:find(bpm,T) of
                 {ok,B} -> T#{bpm => round(B)}; error -> T end || T <- Tracks],
    ById = maps:from_list([{maps:get(id,T),T} || T <- Tracks]),
    case erm_dj:recommend_tracks(Input, Context, Limit) of
        {ok, Ranked} -> {ok,[maps:merge(T,maps:get(maps:get(id,T),ById)) || T <- Ranked]};
        Error -> Error
    end.

%% A scalar BPM request allows a small musical neighbourhood. Explicit ranges
%% are inclusive and exact. Unknown BPM never satisfies a tempo constraint.
matches(T, C) ->
    artist_matches(T,maps:get(artist,C,undefined)) andalso
    tags_match(maps:get(tags,T,[]),maps:get(tags,C,[])) andalso
    tempo_matches(maps:get(bpm,T,undefined),maps:get(tempo,C,undefined)).

constrain(Tracks, Context, Recent) ->
    Matching = [T || T <- Tracks, matches(T,Context)],
    Fresh = [T || T <- Matching, not lists:member(maps:get(id,T),Recent)],
    case Fresh of
        [] ->
            %% Rotate a small catalogue after exhausting unseen tracks, still
            %% avoid immediately repeating the current track when possible.
            Current = case Recent of [Id|_] -> Id; [] -> undefined end,
            Others = [T || T <- Matching, maps:get(id,T) =/= Current],
            case Others of [] -> Matching; _ -> Others end;
        _ -> Fresh
    end.

artist_matches(_, undefined) -> true;
artist_matches(T, Artist) -> fold(maps:get(artist,T,<<>>)) =:= fold(Artist).
tags_match(_, []) -> true;
tags_match(Tags, Requested) when is_list(Requested) ->
    lists:all(fun(R) -> lists:any(fun(T) -> genre_match(T,R) end,Tags) end, Requested);
tags_match(_, _) -> false.
genre_match(T, R) ->
    %% 'house' includes 'deep house', but 'rock' does not include 'rockabilly'.
    Needle = words(R), Haystack = words(T),
    Needle =/= [] andalso lists:all(fun(W)->lists:member(W,Haystack) end, Needle).
words(V) -> re:split(fold(V), <<"[\\s_/-]+">>, [{return,binary},trim]).
tempo_matches(_, undefined) -> true;
tempo_matches(B, #{min:=Min,max:=Max}) when is_number(B),is_number(Min),is_number(Max) ->
    B >= Min andalso B =< Max;
tempo_matches(B, Target) when is_number(B),is_number(Target) -> abs(B-Target) =< 5;
tempo_matches(_, _) -> false.

rank_context(C, Recent) ->
    Base = (maps:without([artist,tempo],C))#{recent_ids => lists:sublist(Recent,100)},
    case maps:get(tempo,C,undefined) of
        #{min:=Min,max:=Max} -> Base#{target_bpm => round((Min+Max)/2)};
        B when is_number(B) -> Base#{target_bpm => round(B)};
        _ -> Base
    end.

play(#{source:=ecdj,id:=Id}) ->
    case permitted_job() of
        false -> {error,cancelled};
        true -> case erm_dj:play(Id) of
            {ok,T} -> {ok,cached(T)};
            Error -> Error
        end
    end;
play(#{source:=playlist,playlist_id:=Id,path:=Path}=Track) -> guarded(fun() ->
    %% Re-resolve against the playlist; do not trust a stale/model-supplied path.
    Rows = [T || {_,T=#track{id=I}} <- playlist:all(), I =:= Id],
    case Rows of
        [#track{path=P}] ->
            case permitted_job() andalso text(P) =:= Path andalso local_audio(P) andalso
                 not in_cache(P,application:get_env(erm,dj,#{})) of
                true ->
                    case erm_mpv_proc:command(load_file,[Path],3000) of
                        ok -> played(Id,Track);
                        {ok,_} -> played(Id,Track);
                        Error -> Error
                    end;
                false -> {error, track_changed}
            end;
        _ -> {error, track_not_in_library}
    end
end);
play(_) -> {error, invalid_track}.

played(Id, Track) ->
    case playlist:set_current(Id) of ok -> {ok,Track}; Error -> Error end.

local_audio(P) ->
    Ext = string:lowercase(filename:extension(unicode:characters_to_list(P))),
    lists:member(Ext,[".mp3",".flac",".wav",".ogg",".oga",".opus",".m4a",
                      ".aac",".aiff",".aif",".alac",".ape",".wv",".wma"]) andalso
    filename:pathtype(P) =:= absolute andalso filelib:is_regular(P).

in_cache(P, Opts) ->
    Data = case os:getenv("XDG_DATA_HOME") of
        false -> filename:join(env("HOME","."),".local/share");
        "" -> filename:join(env("HOME","."),".local/share");
        D -> D
    end,
    Root = filename:join(maps:get(data_dir,Opts,filename:join(Data,"erm/ecdj")),"audio"),
    case {resolved_path(Root),resolved_path(P)} of
        {{ok,R},{ok,Path}} -> lists:prefix(filename:split(R),filename:split(Path));
        _ -> true
    end.

%% Resolve aliases before classifying cache paths; a symlink in a normal
%% music directory must not turn cached licensed media into an unchecked row.
resolved_path(P) ->
    resolve_parts(filename:split(filename:absname(unicode:characters_to_list(P))),"",32).
resolve_parts(_,_,0) -> {error,symlink_limit};
resolve_parts([],Acc,_) -> {ok,Acc};
resolve_parts(["."|Rest],Acc,N) -> resolve_parts(Rest,Acc,N);
resolve_parts([".."|Rest],Acc,N) -> resolve_parts(Rest,filename:dirname(Acc),N);
resolve_parts([Part|Rest],Acc,N) ->
    Current = case Acc of "" -> Part; _ -> filename:join(Acc,Part) end,
    case file:read_link(Current) of
        {ok,Link} ->
            Target = filename:absname(Link,filename:dirname(Current)),
            resolve_parts(filename:split(Target)++Rest,"",N-1);
        {error,einval} -> resolve_parts(Rest,Current,N);
        {error,enoent} -> resolve_parts(Rest,Current,N);
        {error,enotdir} -> resolve_parts(Rest,Current,N);
        Error -> Error
    end.
env(K,D) -> case os:getenv(K) of false -> D; "" -> D; V -> V end.

permitted_job() ->
    case get(erm_dj_job_ref) of
        undefined -> true;
        Ref -> erm_dj_session:permit(Ref)
    end.

genre_tags(undefined) -> [];
genre_tags(G) ->
    lists:sublist([T || V <- re:split(text(G), <<"[;,/]">>, [{return,binary},trim]),
                       T <- [fold(V)], T =/= <<>>, byte_size(T) =< 128],64).

parse_bpm(B) when is_number(B),B >= 20,B =< 400 -> B;
parse_bpm(B) when is_binary(B); is_list(B) ->
    try
        S = string:trim(unicode:characters_to_list(B)),
        case string:to_float(S) of
            {F,[]} -> parse_bpm(F);
            _ -> case string:to_integer(S) of {N,[]} -> parse_bpm(N); _ -> undefined end
        end
    catch _:_ -> undefined end;
parse_bpm(_) -> undefined.

fallback(undefined,D) -> text(D);
fallback(<<>>,D) -> text(D);
fallback([],D) -> text(D);
fallback(V,_) -> text(V).
text(undefined) -> <<>>;
text(V) -> unicode:characters_to_binary(V).
fold(V) -> unicode:characters_to_binary(string:casefold(string:trim(unicode:characters_to_list(text(V))))).
guarded(F) ->
    try F() catch
        error:undef -> {error, music_backend_unavailable};
        exit:{noproc,_} -> {error, music_library_unavailable};
        exit:{timeout,_} -> {error, music_backend_timeout};
        _:_ -> {error, invalid_music_library}
    end.
