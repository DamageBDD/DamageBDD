%% Resolve authenticated catalogue identities without changing desktop playback.
-module(erm_subsonic_media).
-include_lib("kernel/include/file.hrl").
-export([resolve/1, cover/1]).

resolve(#{source := ektoplazm_catalog, id := Id}) ->
    case prepare(Id) of
        {ok, Media} -> managed(Media);
        Error -> Error
    end;
resolve(#{source := ecdj, id := Id}) ->
    case erm_dj:cached_track(Id) of
        {ok, Media} -> verified(Media, fun() -> ok end, false);
        Error -> Error
    end;
resolve(#{source := playlist, path := Path} = Track) ->
    try
        ok = erm_dj_match:validate_local(Track),
        absolute = filename:pathtype(Path),
        %% Managed recordings must pass their manifest and catalogue checks.
        false = erm_dj_media:is_managed_path(Path),
        {ok, #file_info{type = regular}} = file:read_link_info(Path),
        {ok, Path, mime(Path)}
    catch _:_ -> {error, track_changed} end;
resolve(_) -> {error, invalid_track}.

%% Artwork requests never download an uncached recording.
cover(#{source := ektoplazm_catalog, id := Id}) ->
    case erm_dj_catalog:cached_track(Id) of
        {ok, Media} -> artwork(managed(Media));
        _ -> none
    end;
cover(Track) -> artwork(resolve(Track)).

artwork({ok, Path, _, Cleanup}) ->
    try erm_dj_artwork:resolve(Path) after Cleanup() end;
artwork({ok, Path, _}) -> erm_dj_artwork:resolve(Path);
artwork(_) -> none.

managed(Media) ->
    case erm_dj_catalog:acquire_stream(Media) of
        {ok, Lease} -> verified(Media, fun() -> erm_dj_catalog:release_stream(Lease) end, true);
        Error -> Error
    end.

verified(Media, Cleanup, Managed) ->
    Result = try
        ok = erm_dj_media:permitted(Media, application:get_env(erm, dj, #{})),
        ok = case Managed of
            true -> erm_dj_media:verify_managed(Media);
            false -> erm_dj_media:verify_track(Media)
        end,
        Path = maps:get(local_path, Media),
        {ok, Path, mime(Path), Cleanup}
    catch _:_ -> {error, media_verification_failed} end,
    case Result of {ok, _, _, _} -> Result; _ -> Cleanup(), Result end.

%% The catalogue's prepare call deliberately waits for admission. Bound only
%% this caller and cancel its monitored fetch if the phone disconnects.
prepare(Id) ->
    Parent = self(), Ref = make_ref(),
    {Pid, Mon} = spawn_opt(fun() ->
        Result = try erm_dj_catalog:prepare(Id, 0)
                 catch _:_ -> {error, prepare_failed} end,
        Parent ! {Ref, Result}
    end, [link, monitor]),
    receive
        {Ref, Result} -> unlink(Pid), erlang:demonitor(Mon, [flush]), Result;
        {'DOWN', Mon, process, Pid, _} -> unlink(Pid), {error, prepare_failed}
    after 180000 ->
        unlink(Pid), exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, _} -> ok end,
        receive {Ref, _} -> ok after 0 -> ok end,
        {error, prepare_timeout}
    end.

mime(Path) ->
    case string:lowercase(filename:extension(unicode:characters_to_binary(Path))) of
        <<".mp3">> -> <<"audio/mpeg">>;
        <<".flac">> -> <<"audio/flac">>;
        <<".wav">> -> <<"audio/wav">>;
        <<".m4a">> -> <<"audio/mp4">>;
        <<".alac">> -> <<"audio/mp4">>;
        <<".aac">> -> <<"audio/aac">>;
        <<".ogg">> -> <<"audio/ogg">>;
        <<".oga">> -> <<"audio/ogg">>;
        <<".opus">> -> <<"audio/ogg">>;
        <<".aif">> -> <<"audio/aiff">>;
        <<".aiff">> -> <<"audio/aiff">>;
        <<".wma">> -> <<"audio/x-ms-wma">>;
        _ -> <<"application/octet-stream">>
    end.
