%% Cover discovery runs in the Listening view's cancellable worker. Only
%% bounded JPEG thumbnails cross back to the UI; media files stay untouched.
-module(erm_dj_artwork).
-include_lib("kernel/include/file.hrl").
-export([resolve/1, display_file/2]).

-define(MAX_JPEG, 262144).
-define(MAX_SIDECAR, 12582912).

resolve(Path0) when is_list(Path0); is_binary(Path0) ->
    try
        Path = unicode:characters_to_list(Path0),
        absolute = filename:pathtype(Path),
        {ok, #file_info{type = regular}} = file:read_file_info(Path),
        {Index, Album} = probe(Path),
        case Index of
            none -> sidecar(Path, Album);
            _ ->
                case thumbnail(media_args(), Path, "0:" ++ integer_to_list(Index)) of
                    none -> sidecar(Path, Album);
                    Cover -> Cover
                end
        end
    catch _:_ -> none end;
resolve(_) -> none.

%% Only an attached picture may represent embedded art. A normal video
%% stream (including a music video) must not supply an arbitrary frame.
probe(Path) ->
    Args = ["-v","quiet","-max_alloc","33554432","-max_pixels","16777216","-threads","1"] ++ media_args() ++
           ["-select_streams","v","-show_entries",
            "stream=index:stream_disposition=attached_pic:stream_tags=comment,title:format_tags=album",
            "-of","json","-i",Path],
    case media_scan:probe(Args, 16384) of
        {ok, Bytes} ->
            try
                Info = jsx:decode(Bytes, [return_maps]),
                Pics = [Pic || #{<<"index">> := I, <<"disposition">> := #{<<"attached_pic">> := 1}} = Pic
                               <- maps:get(<<"streams">>, Info, []), is_integer(I), I >= 0],
                AlbumTags = maps:get(<<"tags">>, maps:get(<<"format">>, Info, #{}), #{}),
                Album = maps:get(<<"album">>, AlbumTags, maps:get(<<"ALBUM">>, AlbumTags, <<>>)),
                {cover_stream(Pics), Album}
            catch _:_ -> {none, <<>>} end;
        _ -> {none, <<>>}
    end.

cover_stream([]) -> none;
cover_stream([First | _] = Pics) ->
    Front = fun(Pic) ->
        Tags = maps:get(<<"tags">>, Pic, #{}),
        lists:any(fun(Label) ->
            lists:member(string:casefold(Label), [<<"cover (front)">>, <<"front cover">>, <<"front">>])
        end, maps:values(Tags))
    end,
    Pic = case lists:search(Front, Pics) of {value, Found} -> Found; false -> First end,
    maps:get(<<"index">>, Pic).

media_args() ->
    ["-protocol_whitelist","file","-format_whitelist",
     "mp3,flac,mov,ogg,asf,matroska,wav,aiff,ape,wv,tta,aac,mpc,mpc8",
     "-analyzeduration","2000000","-probesize","8388608"].

sidecar(Path, Album) ->
    Dir = filename:dirname(Path),
    FileStem = filename:rootname(filename:basename(Path)),
    %% In a mixed music folder only an exact track-name sidecar is reliable.
    %% An album folder can also use the usual cover.jpg / folder.png layout.
    Stems = case is_binary(Album) andalso byte_size(Album) > 0 andalso
            string:casefold(unicode:characters_to_binary(filename:basename(Dir))) =:=
            string:casefold(string:trim(Album)) of
        true -> [FileStem, "cover","Cover","folder","Folder","front","Front"];
        false -> [FileStem]
    end,
    Paths = [filename:join(Dir, Stem ++ Ext) || Stem <- Stems,
             Ext <- [".jpg",".jpeg",".png",".webp"]],
    case lists:search(fun small_image/1, Paths) of
        {value, Image} -> thumbnail(["-protocol_whitelist","file","-f","image2pipe"], Image, "0:v:0");
        false -> none
    end.

small_image(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, size = N}} -> N > 0 andalso N =< ?MAX_SIDECAR;
        _ -> false
    end.

thumbnail(Input, Path, Stream) ->
    Args = ["-nostdin","-v","quiet","-max_alloc","33554432","-filter_threads","1",
            "-max_pixels","16777216","-threads","1"] ++ Input ++
           ["-i",Path,"-map",Stream,"-frames:v","1","-an","-sn","-dn",
            "-vf","scale='min(256,iw)':'min(256,ih)':force_original_aspect_ratio=decrease,setsar=1",
            "-threads","1","-c:v","mjpeg","-q:v","3","-f","image2pipe","pipe:1"],
    case media_scan:thumbnail(Args, ?MAX_JPEG) of
        {ok, <<16#ff,16#d8,16#ff,_/binary>> = Jpeg} -> {ok, Jpeg};
        _ -> none
    end.

%% Called by the single ERM player after it has verified the track identity.
%% GTK reads a local filename. Alternate two slots, replacing the inactive
%% slot atomically, so a long listening session uses a fixed disk budget.
display_file(<<16#ff,16#d8,16#ff,_/binary>> = Jpeg, Slot)
  when byte_size(Jpeg) =< ?MAX_JPEG, (Slot =:= 0 orelse Slot =:= 1) ->
    try
        Base = case os:getenv("ERM_USER_RUNTIME_DIR") of
            false -> filename:basedir(user_cache, "erm");
            Value -> Value
        end,
        absolute = filename:pathtype(Base),
        Dir = filename:join(Base, "listening-art"),
        ok = filelib:ensure_dir(filename:join(Dir,"cover")),
        {ok, #file_info{type = directory}} = file:read_link_info(Dir),
        ok = file:change_mode(Dir, 8#700),
        Target = filename:join(Dir, "cover-" ++ integer_to_list(Slot) ++ ".jpg"),
        Stage = Target ++ ".part",
        _ = file:delete(Stage),
        try
            ok = file:write_file(Stage, Jpeg, [binary,exclusive]),
            ok = file:change_mode(Stage, 8#600),
            ok = file:rename(Stage, Target),
            {ok, Target}
        after file:delete(Stage) end
    catch _:_ -> none end;
display_file(_, _) -> none.
