%% Constrain the local music catalogue before asking ECAI to rank it.
%% No model output becomes a path, URL, executable or fabricated recording.
-module(erm_dj_match).
-include("erm_playlist.hrl").
-export([recommend/3, recommend/4, prepare/1, play/1, stage/4, started/1,
         validate_local/1,
         candidates/0, diagnostics/0, matches/2, parse_bpm/1,
         from_playlist/1, constrain/3,index_tracks/2]).

recommend(Context, Recent, Limit) ->
    recommend(Context, Recent, Limit, fun(_) -> ok end).

recommend(Context, Recent, Limit, Progress) when is_map(Context), is_list(Recent),
        is_integer(Limit), Limit > 0, Limit =< 100, is_function(Progress,1) ->
    guarded(fun() ->
        Progress(case Context of #{source:=ektoplazm} -> catalog; _ -> scanning end),
        recommend_from(candidates(Context, available), Context, Recent, Limit, Progress)
    end);
recommend(_, _, _, _) -> {error, invalid_music_request}.

recommend_from({State,Tracks}, Context, Recent, Limit, Progress)
  when State =:= ok; State =:= local_pending ->
    Progress(matching),
    Result = rank_matches(constrain(Tracks,Context,Recent), Context, Recent, Limit),
    case State =:= local_pending andalso needs_local(Result,Recent) of
        true ->
            %% A catalog-only attempt can miss a local artist, policy-approved
            %% tracks or an alternative to the recording already playing.
            Progress(scanning),
            recommend_from(candidates(Context, wait),Context,Recent,Limit,Progress);
        false when Result =:= no_match ->
            All = diagnostic_candidates(Tracks, Context),
            Kind = case All of [] -> empty_library; _ -> no_matching_tracks end,
            {error, {Kind, match_diagnostics(All,Context)}};
        false -> Result
    end;
recommend_from(Error, _, _, _, _) -> Error.

needs_local(no_match, _) -> true;
needs_local({ok,[]}, _) -> true;
needs_local({ok,[#{id:=Current}]}, [Current|_]) -> true;
needs_local(_, _) -> false.

rank_matches([], _, _, _) -> no_match;
rank_matches(Allowed, Context, Recent, Limit) ->
    %% The local index bounds scoring after its constraints and history filters.
    %% Mixed catalogs rank in batches.
    Input = case lists:any(fun(T) -> maps:get(source,T) =:= ektoplazm_catalog end, Allowed) of
        true -> Allowed;
        false -> lists:sublist(Allowed,10000)
    end,
    rank(Input, rank_context(Context, Recent), Limit).

%% Source lookups already return every eligible row for this source. An
%% unrelated filesystem scan cannot explain an empty result.
diagnostic_candidates(Tracks, #{source:=ektoplazm}) -> Tracks;
diagnostic_candidates(Tracks, #{cached_only:=true}) -> Tracks;
diagnostic_candidates(Tracks, _) ->
    case candidates() of {ok,Ts}->Ts; _->Tracks end.

candidates() -> candidates(#{}, wait).

candidates(Context, Mode) -> guarded(fun() ->
    %% Cached-only selection can reopen an existing local index without
    %% starting its crawler, including when the query has no matches.
    Start = case maps:get(cached_only,Context,false) of
        true -> erm_dj:start_cached();
        _ -> erm_dj:start()
    end,
    case Start of
        {ok, _} when map_get(source, Context) =:= ektoplazm -> ektoplazm_candidates(Context);
        {ok, _} ->
            Remote = erm_dj:catalog_tracks(),
            LocalMode = case Remote of [] -> wait; _ -> Mode end,
            case local_candidates(Context, LocalMode) of
                %% A cold index can still be scanning user folders while
                %% the independent manual cache already has usable rows.
                {local_pending,[]} -> {local_pending,combine(manual_tracks(),Remote)};
                {local_pending,Local} -> {local_pending,combine(Local,Remote)};
                {ok,Local} -> first_candidates(combine(Local,Remote),Context);
                _ when Remote =/= [] -> {ok,Remote};
                Error -> Error
            end;
        Error -> Error
    end
end).

%% The Ektoplazm catalog and previously downloaded Ektoplazm releases are
%% independent of the user's media directories. Keep legacy cache entries
%% behind the same file and licence checks as normal mixed-library requests.
manual_tracks() ->
    case erm_dj:tracks() of {ok,Rows} -> index_tracks([],Rows); _ -> [] end.

ektoplazm_candidates(Context) ->
    Cached = manual_tracks(),
    case whereis(erm_dj_catalog) of
        undefined when Cached =/= []; map_get(cached_only,Context) =:= true -> {ok,Cached};
        undefined ->
            case erm_dj_catalog:status() of
                #{state:=disabled} -> {error,catalog_disabled};
                #{state:=Reason} -> {error,{catalog_index,Reason}};
                Error -> Error
            end;
        _ ->
            case erm_dj_catalog:candidates() of
                {ok,Remote} ->
                    first_candidates(combine(Cached,Remote),Context);
                _ when Cached =/= [] -> {ok,Cached};
                Error -> Error
            end
    end.

%% Manual ZIP and managed recordings have different identities and licence
%% evidence. Preserve the managed authority on an unexpected ID collision.
combine(Local,[]) -> Local;
combine([],Remote) -> Remote;
combine(Local,Remote) ->
    Ids = maps:from_keys([maps:get(id,T) || T <- Remote],true),
    [T || T <- Local, not is_map_key(maps:get(id,T),Ids)] ++ Remote.

%% Local search keeps its existing revision-based postings. The independent
%% Ektoplazm catalog supplies metadata even without a running playlist.
local_candidates(Context, Mode) ->
    case {whereis(playlist),whereis(erm_dj_catalog)} of
        {undefined,Pid} when is_pid(Pid) -> {ok,[]};
        _ ->
            case index_start() of
                {ok,_} -> erm_music_index:select(Context, Mode);
                {error,music_index_not_started} -> legacy_candidates(Mode);
                Error -> Error
            end
    end.

index_start() ->
    case code:ensure_loaded(erm_music_index) of
        {module,erm_music_index} -> erm_music_index:start();
        _ -> {error,music_index_not_started}
    end.

%% Manually started, unsupervised media clients retain their existing API.
%% Normal ERM media sessions own erm_music_index under erm_sup.
legacy_candidates(available) ->
    case erm_dj:tracks() of
        {ok,Cached} -> {local_pending,available_tracks(Cached)};
        Error -> Error
    end;
legacy_candidates(wait) ->
    case erm_dj:tracks() of
        {ok,Cached} ->
            case playlist:ensure_scanned() of
                {ok,_} -> {ok,available_tracks(Cached)};
                {error,{no_media_dirs_available,_}} -> {ok,available_tracks(Cached)};
                Error -> Error
            end;
        Error -> Error
    end.

%% With an empty local library, a first request can arrive while the new
%% catalog is reading the starter or its first page. Wait in the matching worker;
%% diagnostics and matches with any existing candidates return immediately.
first_candidates(Tracks,#{cached_only:=true}) -> {ok,Tracks};
first_candidates([],_) ->
    case whereis(erm_dj_catalog) of
        undefined -> {ok,[]};
        _ -> await_first_page(erlang:monotonic_time(millisecond) + 15000)
    end;
first_candidates(Tracks,_) -> {ok,Tracks}.

await_first_page(Deadline) ->
    case erm_dj_catalog:status() of
        #{candidates:=N} when N > 0 -> {ok,erm_dj:catalog_tracks()};
        #{starter:=#{state:=State}} when State=:=pending; State=:=loading ->
            wait_for_candidates(Deadline);
        #{last_error:=#{crawl:=Reason}} -> {error,{catalog_index,Reason}};
        #{crawl_state:=indexing} -> wait_for_candidates(Deadline);
        _ -> {ok,[]}
    end.

wait_for_candidates(Deadline) ->
    case erlang:monotonic_time(millisecond) < Deadline of
        true -> timer:sleep(200),await_first_page(Deadline);
        false -> {error,catalog_indexing}
    end.

available_tracks(Cached) ->
    Rows = case whereis(playlist) of undefined -> []; _ -> playlist:all() end,
    index_tracks([T || {_,T} <- Rows],Cached).

%% Called only by the background index builder. Resolve filesystem and licence
%% eligibility once per catalogue revision; playback revalidates the selection.
%% A malformed metadata row must not prevent other music being discovered.
index_tracks(Rows,Cached) ->
    Opts = application:get_env(erm, dj, #{}),
    CacheRoots = cache_roots(Opts),
    %% Never route cached audio around its manifest/licence checks.
    CachePaths = maps:from_list([{text(maps:get(local_path,T,<<>>)),true} || T <- Cached]),
    Local = lists:filtermap(fun(T) ->
        try
            #track{path=P}=T,
            case local_audio(P) andalso not maps:is_key(text(P),CachePaths) andalso
                 not in_cache_roots(P,CacheRoots) of
                true->{true,from_playlist(T)}; false->false
            end
        catch _:_ -> false end
    end,Rows),
    Trusted = lists:filtermap(fun(T) ->
        try case local_audio(maps:get(local_path,T)) andalso
                 erm_dj_media:permitted(T,Opts) =:= ok of
            true->{true,cached(T)}; false->false end
        catch _:_ -> false end
    end,Cached),
    Trusted ++ Local.

%% Read-only inspection: never start the DJ, trigger a scan or change playback.
diagnostics() -> guarded(fun() ->
    Cached = case whereis(erm_dj) of
        undefined -> [];
        _ -> case erm_dj:tracks() of {ok,Ts} -> Ts; _ -> [] end
    end,
    catalogue_diagnostics(available_tracks(Cached) ++ erm_dj:catalog_tracks())
end).

catalogue_diagnostics(Tracks) ->
    #{audio_tracks => length(Tracks),
      local_audio_tracks => length([T || T <- Tracks, maps:get(source,T) =:= playlist]),
      catalog_tracks => length([T || T <- Tracks, maps:get(source,T) =:= ektoplazm_catalog]),
      genre_tagged => length([T || T <- Tracks, maps:get(tags,T,[]) =/= []]),
      bpm_tagged => length([T || T <- Tracks, maps:is_key(bpm,T)]),
      scan => case whereis(playlist) of undefined -> #{}; _ -> playlist:scan_status() end}.

match_diagnostics(Tracks, Context) ->
    BeforeTempo = [T || T <- Tracks, matches(T,maps:remove(tempo,Context))],
    BeforeGenre = [T || T <- Tracks, matches(T,maps:remove(tags,Context))],
    (catalogue_diagnostics(Tracks))#{request => maps:with([source,cached_only,artist,title,album,tags,tempo,mood,preferred_tags],Context),
        before_tempo => length(BeforeTempo),
        before_genre => length(BeforeGenre),
        bpm_tagged_before_tempo => length([T || T <- BeforeTempo,maps:is_key(bpm,T)]),
        genre_tagged_before_genre => length([T || T <- BeforeGenre,maps:get(tags,T,[]) =/= []])}.

from_playlist(#track{id=Id,path=P,title=Title,artist=Artist,album=Album,
                     genre=Genre,bpm=Bpm,mtime=Mtime}) ->
    Fallback = filename:rootname(filename:basename(P)),
    T = #{id => <<"local:",(integer_to_binary(Id))/binary>>, source => playlist,
          playlist_id => Id, path => text(P), title => fallback(Title, Fallback),
          artist => fallback(Artist, <<"Unknown artist">>),
          album => fallback(Album, <<>>),mtime=>Mtime,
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
    case erm_dj:recommend_indexed(Input, Context, Limit) of
        {ok, Ranked} -> {ok,[maps:merge(T,maps:get(maps:get(id,T),ById)) || T <- Ranked]};
        Error -> Error
    end.

%% A scalar BPM request allows a small musical neighbourhood. Explicit ranges
%% are inclusive and exact. Unknown BPM never satisfies a tempo constraint.
matches(T, C) ->
    available(T,C) andalso
    source_matches(maps:get(source,T,undefined),maps:get(source,C,undefined)) andalso
    field_matches(artist,T,C) andalso field_matches(title,T,C) andalso
    field_matches(album,T,C) andalso
    tags_match(maps:get(tags,T,[]),maps:get(tags,C,[])) andalso
    tempo_matches(maps:get(bpm,T,undefined),maps:get(tempo,C,undefined)).

available(#{source:=ektoplazm_catalog}=T,#{cached_only:=true}) -> maps:get(cached,T,false) =:= true;
available(#{source:=S},#{cached_only:=true}) -> S =:= playlist orelse S =:= ecdj;
available(_,#{cached_only:=true}) -> false;
available(_,_) -> true.

constrain(Tracks, Context, Recent) ->
    Mode = maps:with([cached_only],Context),
    Matching = [maps:merge(T,Mode) || T <- Tracks, matches(T,Context)],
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

source_matches(_,undefined) -> true;
source_matches(ektoplazm_catalog,ektoplazm) -> true;
source_matches(ecdj,ektoplazm) -> true;
source_matches(_,_) -> false.

field_matches(Key,T,C) ->
    case maps:get(Key,C,undefined) of
        undefined -> true;
        Value -> fold(maps:get(Key,T,<<>>)) =:= fold(Value)
    end.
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
    Base = (maps:without([source,artist,title,album,tempo],C))#{
        cache_first => true, recent_ids => lists:sublist(Recent,100)},
    case maps:get(tempo,C,undefined) of
        #{min:=Min,max:=Max} -> Base#{target_bpm => round((Min+Max)/2)};
        B when is_number(B) -> Base#{target_bpm => round(B)};
        _ -> Base
    end.

prepare(#{source:=ektoplazm_catalog,id:=Id,score:=Score}=Track) ->
    Result = case maps:get(cached_only,Track,false) of
        true -> erm_dj_catalog:prepare_cached(Id,Score);
        _ -> erm_dj_catalog:prepare(Id,Score)
    end,
    case Result of
        {ok,Media} -> {ok,Track#{media=>Media,path=>text(maps:get(local_path,Media))}};
        Error -> Error
    end;
prepare(Track) -> {ok,Track}.

%% Reuse the same live identity, symlink and cache-boundary checks for remote
%% streaming, without changing playlist position or starting the local player.
validate_local(#{source:=playlist,playlist_id:=Id,path:=Path}) ->
    guarded(fun() -> checked_playlist(Id,text(Path)) end);
validate_local(_) -> {error,invalid_local_track}.

play(#{source:=ektoplazm_catalog,id:=Id,media:=Media}=Track) -> guarded(fun() ->
    Opts=application:get_env(erm,dj,#{}),
    case erm_dj_media:permitted(Media,Opts) of
        ok -> case erm_dj_media:play_managed(Media) of
            ok ->
                _=erm_dj:record_play(Id),
                {ok,catalog_playback_track(Track,Media)};
            Error -> Error
        end;
        Error -> Error
    end
end);
play(#{source:=ecdj,id:=Id,cached_only:=true}) ->
    %% erm_dj:play/1 can fall back to a download if a manual row vanished.
    case erm_dj:cached_track(Id) of
        {ok,T} -> case permitted_job() of
            false -> {error,cancelled};
            true -> case erm_dj_media:play(T) of
                ok -> record_started(Id,(cached(T))#{cached_only=>true});
                Error -> Error
            end
        end;
        Error -> Error
    end;
play(#{source:=ecdj,id:=Id}) ->
    case permitted_job() of
        false -> {error,cancelled};
        true -> case erm_dj:play(Id) of
            {ok,T} -> {ok,cached(T)};
            Error -> Error
        end
    end;
play(#{source:=playlist,playlist_id:=Id,path:=Path}=Track) -> guarded(fun() ->
    case checked_playlist(Id,Path) of
        ok -> case permitted_job() of
            true -> case erm_mpv_proc:command(load_file,[Path],3000) of
                ok -> played(Id,Track);
                {ok,_} -> played(Id,Track);
                Error -> Error
            end;
            false -> {error,track_changed}
        end;
        Error -> Error
    end
end);
play(_) -> {error, invalid_track}.

%% Append only after resolving a trusted local source. MPV checks the session
%% reference and anchor at dispatch so an obsolete worker cannot append to a new mix.
stage(Track,Player,AnchorId,Ref) when is_reference(Ref) -> guarded(fun() ->
    case stage_source(Track) of
        {ok,Resolved,Format} ->
            Previous = put(erm_dj_job_ref,Ref),
            try Player:command(stage_file,[AnchorId,maps:get(path,Resolved),Format],3000) of
                {ok,EntryId} when is_integer(EntryId), EntryId >= 0 -> {ok,Resolved,EntryId};
                {error,_}=Error -> Error;
                _ -> {error,invalid_player_entry}
            after
                case Previous of undefined -> erase(erm_dj_job_ref); _ -> put(erm_dj_job_ref,Previous) end
            end;
        Error -> Error
    end
end);
stage(_,_,_,_) -> {error,invalid_job}.

stage_source(#{source:=playlist,playlist_id:=Id,path:=Path}=Track) ->
    case checked_playlist(Id,Path) of ok -> {ok,Track,local}; Error -> Error end;
stage_source(#{source:=ektoplazm_catalog,id:=Id,media:=#{id:=Id}=Media}=Track) ->
    case erm_dj_media:permitted(Media,application:get_env(erm,dj,#{})) of
        ok -> case erm_dj_media:verify_managed(Media) of
            ok -> {ok,catalog_playback_track(Track,Media),maps:get(media_format,Media)};
            Error -> Error
        end;
        Error -> Error
    end;
stage_source(#{source:=ecdj,id:=Id}=Track) ->
    case whereis(playlist) of
        undefined -> {error,playlist_not_started};
        _ -> case erm_dj:cached_track(Id) of
            {ok,Media} -> case erm_dj_media:verify_track(Media) of
                ok -> {ok,maps:merge(cached(Media),maps:with([cached_only],Track)),maps:get(media_format,Media)};
                Error -> Error
            end;
            Error -> Error
        end
    end;
stage_source(_) -> {error,invalid_track}.

catalog_playback_track(Track,Media) ->
    (maps:remove(media,Track))#{path=>text(maps:get(local_path,Media)),ipfs_cid=>maps:get(ipfs_cid,Media)}.

%% Persist the cursor and play count only when MPV starts this exact entry.
started(#{source:=playlist,playlist_id:=Id,path:=Path}=Track) -> guarded(fun() ->
    case checked_playlist(Id,Path) of ok -> played(Id,Track); Error -> Error end
end);
started(#{source:=ektoplazm_catalog,id:=Id}=Track) ->
    guarded(fun() -> record_started(Id,Track) end);
started(#{source:=ecdj,id:=Id,path:=Path}=Track) -> guarded(fun() ->
    case playlist:add_files([Path]) of
        {ok,_} -> case playlist:sync_current_path(Path) of
            {ok,_} -> record_started(Id,Track);
            Error -> Error
        end;
        Error -> Error
    end
end);
started(_) -> {error,invalid_track}.

record_started(Id,Track) ->
    case erm_dj:record_play(Id) of ok -> {ok,Track}; Error -> Error end.

checked_playlist(Id,Path) ->
    %% Re-resolve against the playlist; do not trust a stale/model-supplied path.
    Rows = [T || {_,T=#track{id=I}} <- playlist:all(), I =:= Id],
    case Rows of
        [#track{path=P}] ->
            case text(P) =:= Path andalso local_audio(P) andalso
                 not in_cache(P,application:get_env(erm,dj,#{})) of
                true -> ok;
                false -> {error,track_changed}
            end;
        _ -> {error,track_not_in_library}
    end.

played(Id, Track) ->
    case playlist:set_current(Id) of
        ok -> erm_dj:player_changed(), {ok,Track};
        Error -> Error
    end.

local_audio(P) ->
    Ext = string:lowercase(filename:extension(unicode:characters_to_list(P))),
    lists:member(Ext,[".mp3",".flac",".wav",".ogg",".oga",".opus",".m4a",
                      ".aac",".aiff",".aif",".alac",".ape",".wv",".wma"]) andalso
    filename:pathtype(P) =:= absolute andalso filelib:is_regular(P).

in_cache(P, Opts) -> in_cache_roots(P,cache_roots(Opts)).

cache_roots(Opts) ->
    Data = case os:getenv("XDG_DATA_HOME") of
        false -> filename:join(env("HOME","."),".local/share");
        "" -> filename:join(env("HOME","."),".local/share");
        D -> D
    end,
    Configured = filename:join(maps:get(data_dir,Opts,filename:join(Data,"erm/ecdj")),"audio"),
    %% A runtime configuration edit does not move an already running DJ's
    %% private cache. Protect both roots until that catalogue is restarted.
    Active = case whereis(erm_dj) of
        undefined -> [];
        _ -> case erm_dj:cache_root() of {ok,Root}->[Root]; _->[] end
    end,
    lists:usort([Configured|Active]).

in_cache_roots(P, Roots) ->
    case resolved_path(P) of
        {ok,Path} -> lists:any(fun(Root) ->
            case resolved_path(Root) of
                {ok,R} -> lists:prefix(filename:split(R),filename:split(Path));
                _ -> true
            end
        end,Roots);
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
