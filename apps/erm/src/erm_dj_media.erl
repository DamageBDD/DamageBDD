%% Private ECDJ media cache. Only release-licensed audio reaches the ERM player.
%% ZIP parsing deliberately supports a small, bounded subset: stored/deflated
%% files, single disk, no ZIP64, encryption, links, or archive-directed paths.
-module(erm_dj_media).
-include_lib("kernel/include/file.hrl").
-export([prepare_release/3, prepare_archive/4, fetch_track/3, track_from_archive/4, store_track/4,
         remove_track/2, play/1, play_managed/1, permitted/2, verify_track/1, verify_managed/1,
         is_managed_path/1]).

-ifdef(TEST).
-export([prepare_release/4]).
-endif.

-define(MIB, 1048576).
-define(TRACK_ROOT, "ecdj-tracks-v1").

prepare_release(Release, CacheDir, Opts) ->
    prepare_release(Release, CacheDir, Opts, fun erm_dj_http:get/2).

prepare_release(Release, CacheDir, Opts, Get) ->
    guarded(fun() ->
        ok = allowed(Release, Opts),
        Limits = limits(Opts),
        Downloads = maps:get(downloads, Release, []),
        URLs = [U || #{url := U, format := zip} <- Downloads],
        URL = case URLs of [First | _] -> First; [] -> fail(no_archive_download) end,
        Safe = require(erm_dj_ektoplazm:media_url(URL,zip)),
        Root = cache_dir(CacheDir),
        %% Only completed provider downloads create this index. Imported
        %% archives alone cannot attest that these bytes came from this URL.
        Identity = term_to_binary({Release,Safe,Limits},[deterministic]),
        Key = hex(crypto:hash(sha256,Identity)),
        Ref = filename:join(Root,"download-" ++ binary_to_list(Key)),
        case downloaded_release(Ref,Root,Release) of
            miss ->
                Archive = require(Get(Safe, #{max_bytes => maps:get(archive, Limits),
                                              timeout => 30000})),
                {ok,[Track|_]} = Ready = prepare(Release, Archive, CacheDir, Opts),
                Target = filename:dirname(maps:get(local_path,Track)),
                remember_download(Ref,maps:get(archive_hash,marker(Target))),
                Ready;
            Hit -> Hit
        end
    end).

%% The reference contains a digest, never a filename. Reconstruct the same
%% content-addressed directory as prepare/4 and revalidate every recording.
downloaded_release(Ref,Root,Release) ->
    case file:read_link_info(Ref) of
        {error,enoent} -> miss;
        {ok,#file_info{type=regular,size=64}} ->
            AH=require(file:read_file(Ref)),
            check(is_hex(binary_to_list(AH)),invalid_cache_manifest),
            RH=release_hash(Release),
            Target=release_target(Root,RH,AH),
            case file:read_link_info(Target) of
                {error,enoent} -> miss;
                {ok,#file_info{type=directory}} ->
                    {ok,Tracks}=load_cache(Target,Root,RH,AH),
                    Rights=maps:with([source_url,license,license_evidence],Release),
                    Id=maps:get(id,Release),
                    check(Tracks=/=[] andalso lists:all(fun(T) ->
                        maps:get(release_id,T)=:=Id andalso
                        maps:with([source_url,license,license_evidence],T)=:=Rights
                    end,Tracks),cache_manifest_mismatch),
                    {ok,Tracks};
                _ -> fail(unsafe_cache_entry)
            end;
        _ -> fail(unsafe_cache_entry)
    end.

remember_download(Ref,Hash) ->
    Temp=Ref++".part-"++binary_to_list(hex(crypto:strong_rand_bytes(12))),
    require(file:write_file(Temp,Hash,[binary,exclusive,sync])),
    try require(file:rename(Temp,Ref)) after file:delete(Temp) end.

%% Public for offline import/testing. Release is metadata from a trusted source
%% adapter, never an NFT payload. Neither archive paths nor executable content
%% are installed. Licence and all extraction limits are checked here as well.
prepare_archive(Release, Archive, CacheDir, Opts) ->
    guarded(fun() -> prepare(Release, Archive, CacheDir, Opts) end).

%% Audio stays in a bounded worker until admission has succeeded. Archive
%% downloads are bounded independently of the selected recording's disk budget.
fetch_track(Track, Opts, LimitBytes) when is_integer(LimitBytes), LimitBytes > 0 ->
    guarded(fun() ->
        {URL, Format} = track_source(Track, Opts),
        Limits = limits(Opts),
        Max = min(LimitBytes, maps:get(audio, Limits)),
        HTTP = maps:with([http_progress], Opts),
        case maps:get(media_kind, Track) of
            full ->
                Archive = require(erm_dj_http:get(URL, HTTP#{max_bytes => maps:get(archive, Limits),
                                                         timeout => 120000})),
                extract_selected_track(Track, Archive, Limits, Max);
            preview ->
                Data = require(erm_dj_http:get(URL, HTTP#{max_bytes => Max, timeout => 60000})),
                check(valid_audio(Format, Data), invalid_audio_signature),
                {ok, Data}
        end
    end);
fetch_track(_, _, _) -> {error, invalid_byte_limit}.

track_source(Track, Opts) ->
    ok = allowed(Track, Opts),
    case maps:get(media_kind, Track, undefined) of
        full ->
            URL = require(erm_dj_ektoplazm:media_url(maps:get(archive_url, Track, <<>>), zip)),
            {URL, <<"mp3">>};
        preview ->
            URL = require(erm_dj_ektoplazm:media_url(maps:get(media_url, Track, <<>>), audio)),
            #{path := Path} = uri_string:parse(URL),
            {URL, audio_format(Path)};
        _ -> fail(missing_recording)
    end.

%% Offline equivalent of the full recording fetch, including licence checks.
track_from_archive(#{media_kind := full} = Track, Archive, Opts, LimitBytes)
  when is_binary(Archive), is_integer(LimitBytes), LimitBytes > 0 ->
    guarded(fun() ->
        _ = track_source(Track, Opts),
        Limits = limits(Opts),
        extract_selected_track(Track, Archive, Limits, min(LimitBytes, maps:get(audio,Limits)))
    end);
track_from_archive(_, _, _, _) -> {error, invalid_media_input}.

extract_selected_track(Track, Archive, Limits, Max) ->
    check(byte_size(Archive) =< maps:get(archive,Limits), archive_too_large),
    Entries = directory(Archive, Limits),
    Number = maps:get(track_number, Track, undefined),
    Title = normalized(maps:get(title, Track, <<>>)),
    Artist = normalized(maps:get(artist, Track, <<>>)),
    check(is_integer(Number) andalso Number > 0 andalso Title =/= <<>>, invalid_archive_descriptor),
    Names = [Title, string:trim(<<Artist/binary," ",Title/binary>>)],
    Matches = [E || E <- Entries, archive_track_matches(maps:get(name,E), Number, Names)],
    case Matches of
        [Entry] ->
            check(maps:get(size,Entry) =< Max, audio_too_large),
            Data = extract_entry(Entry, Archive, Limits),
            check(valid_audio(<<"mp3">>,Data), invalid_audio_signature),
            %% A stored ZIP member can be a sub-binary of the entire album.
            {ok, case binary:referenced_byte_size(Data) > byte_size(Data) of
                     true -> binary:copy(Data);
                     false -> Data
                 end};
        [] -> fail(archive_track_not_found);
        _ -> fail(ambiguous_archive_track)
    end.

archive_track_matches(Name, Number, Names) ->
    Leaf = filename:basename(Name),
    case string:lowercase(filename:extension(Leaf)) of
        <<".mp3">> ->
            Stem = filename:rootname(Leaf),
            case re:run(Stem, <<"^([0-9]{1,4})[ ._-]+(.+)$">>, [{capture,[1,2],binary}]) of
                {match,[Digits,Text]} ->
                    binary_to_integer(Digits) =:= Number andalso lists:member(normalized(Text),Names);
                _ -> false
            end;
        _ -> false
    end.

normalized(Binary) when is_binary(Binary) ->
    case unicode:characters_to_nfkc_binary(Binary) of
        Text when is_binary(Text) ->
            Folded = string:casefold(Text),
            string:trim(re:replace(Folded, <<"[^\\p{L}\\p{N}]+">>, <<" ">>,
                                   [global,unicode,{return,binary}]));
        _ -> <<>>
    end;
normalized(_) -> <<>>.

store_track(Track, Data, CacheDir, Opts) when is_binary(Data) ->
    guarded(fun() ->
        {_URL, Format} = track_source(Track, Opts),
        check(byte_size(Data) =< maps:get(audio, limits(Opts)), audio_too_large),
        check(valid_audio(Format, Data), invalid_audio_signature),
        Id = track_key(maps:get(id, Track)),
        Root = track_root(CacheDir),
        ensure_components(filename:split(Root), ""),
        Target = filename:join(Root, Id),
        File = "audio." ++ binary_to_list(Format),
        Metadata = maps:with([id, title, artist, album, tags, bpm, track_number, release_id,
                              source_url, license, license_evidence, media_kind, media_url, archive_url], Track),
        ManifestTrack = Metadata#{source => ektoplazm,
            bytes => byte_size(Data), sha256 => hex(crypto:hash(sha256,Data)),
            local_path => filename:join(Target, File), cache_root => Root, media_format => Format},
        case file:read_link_info(Target) of
            {error, enoent} -> write_track(Target, File, ManifestTrack, Data);
            {ok, #file_info{type = directory}} -> ok;
            {ok, _} -> fail(unsafe_cache_entry);
            {error, Reason} -> fail({cache_directory, Reason})
        end,
        %% This also detects an older descriptor with the same identity.
        case verify_track(ManifestTrack) of
            {error,unregistered_cache_track} -> fail(cache_manifest_mismatch);
            Result -> require(Result)
        end,
        {ok, ManifestTrack}
    end);
store_track(_, _, _, _) -> {error, invalid_media_input}.

track_root(CacheDir) ->
    Root = filename:join(filename:absname(path(CacheDir)), ?TRACK_ROOT),
    check(not lists:member("..", filename:split(Root)), unsafe_cache_path),
    Root.

%% MPV can outlive ERM. Recognize our per-recording filenames even when the
%% catalog is stopped or its data directory has changed since playback began.
is_managed_path(P) ->
    case unicode:characters_to_list(P) of
        S when is_list(S) ->
            case lists:reverse(filename:split(S)) of
                ["audio." ++ _,Key,?TRACK_ROOT|_] ->
                    is_hex(Key) andalso catalog_marker(S,list_to_binary(Key));
                _ -> false
            end;
        _ -> false
    end.

catalog_marker(Path,Id) ->
    Target = filename:dirname(Path), Root = filename:dirname(Target),
    case guarded(fun() -> marker(Target) end) of
        #{tracks:=[#{local_path:=Path,id:=Id,cache_root:=Root}]} -> true;
        _ -> false
    end.

track_key(Id) when is_binary(Id), byte_size(Id) =:= 64 ->
    Filename = binary_to_list(Id),
    check(is_hex(Filename), invalid_track_id),
    Filename;
track_key(_) -> fail(invalid_track_id).

write_track(Target, File, Track, Data) ->
    %% The catalog serializes writers and journals this id before storing it.
    %% A stable staging name lets restart cleanup reclaim a killed worker.
    Stage = Target ++ ".part",
    require(file:make_dir(Stage)),
    try
        require(file:change_mode(Stage, 8#700)),
        require(file:write_file(filename:join(Stage,File),Data,[binary,exclusive,sync])),
        Marker = term_to_binary(#{version => 1, tracks => [Track]}),
        require(file:write_file(filename:join(Stage,"manifest.term"),Marker,[binary,exclusive,sync])),
        require(file:rename(Stage,Target))
    after cleanup(Stage) end.

%% Only generated names below the supplied private cache may be unlinked.
%% Keep an unfamiliar entry intact, even in an otherwise managed directory.
remove_track(CacheDir, Id) ->
    guarded(fun() ->
        Root = track_root(CacheDir),
        Target = filename:join(Root, track_key(Id)),
        ensure_components(filename:split(Root), ""),
        remove_track_dir(Target ++ ".part"),
        remove_track_dir(Target)
    end).

remove_track_dir(Dir) ->
    case file:read_link_info(Dir) of
        {error, enoent} -> ok;
        {ok, #file_info{type = directory}} ->
            Names = require(file:list_dir(Dir)),
            lists:foreach(fun(Name) ->
                check(lists:member(Name, ["audio.mp3","audio.flac","audio.ogg","audio.wav",
                                          "manifest.term"]), unsafe_cache_entry),
                case file:read_link_info(filename:join(Dir,Name)) of
                    {ok,#file_info{type = regular}} -> ok;
                    _ -> fail(unsafe_cache_entry)
                end
            end, Names),
            lists:foreach(fun(Name) -> require(file:delete(filename:join(Dir,Name))) end, Names),
            require(file:del_dir(Dir));
        {ok, _} -> fail(unsafe_cache_entry);
        {error, Reason} -> fail({cache_directory,Reason})
    end.

permitted(Release, Opts) -> guarded(fun() -> allowed(Release, Opts) end).

allowed(#{license := #{url := URL}, source_url := Source,
          license_evidence := #{page_url := Source, html_sha256 := EvidenceHash}}, Opts)
  when is_binary(URL), is_binary(Source), is_map(Opts) ->
    _ = require(erm_dj_http:validate_url(Source)),
    check(is_binary(EvidenceHash) andalso is_hex(binary_to_list(EvidenceHash)), missing_licence_evidence),
    case re:run(URL, <<"^https?://creativecommons\\.org/licenses/(by|by-sa|by-nd|by-nc|by-nc-sa|by-nc-nd)/(1\\.0|2\\.0|2\\.5|3\\.0|4\\.0)/?$">>,
                [{capture, [1], binary}]) of
        {match, [Kind]} ->
            Commercial = maps:get(commercial, Opts, false),
            case is_boolean(Commercial) of true -> ok; false -> fail(invalid_commercial_option) end,
            case Commercial andalso binary:match(Kind, <<"nc">>) =/= nomatch of
                true -> fail(noncommercial_licence); false -> ok
            end;
        _ -> fail(unknown_licence)
    end;
allowed(_, _) -> fail(missing_licence).

prepare(Release, Archive, CacheDir0, Opts) when is_binary(Archive), is_map(Opts) ->
    ok = allowed(Release, Opts),
    Limits = limits(Opts),
    check(byte_size(Archive) =< maps:get(archive, Limits), archive_too_large),
    Entries = directory(Archive, Limits),
    Audio = [E || E <- Entries, is_audio(maps:get(name, E))],
    check(Audio =/= [], no_audio_files),
    Root = cache_dir(CacheDir0),
    %% A changed source assertion, attribution or descriptor set must never
    %% revive a cache manifest carrying stale metadata for identical bytes.
    ReleaseHash = release_hash(Release),
    ArchiveHash = hex(crypto:hash(sha256, Archive)),
    Target = release_target(Root,ReleaseHash,ArchiveHash),
    case file:read_link_info(Target) of
        {ok, #file_info{type = directory}} ->
            load_cache(Target, Root, ReleaseHash, ArchiveHash);
        {error, enoent} ->
            Stage = Target ++ ".part-" ++ integer_to_list(erlang:unique_integer([positive, monotonic])),
            require(file:make_dir(Stage)), require(file:change_mode(Stage, 8#700)),
            try
                Tracks = extract_audio(Audio, Archive, Release, Stage, Target, Root, Limits, []),
                Marker = #{version => 1, release_hash => ReleaseHash,
                           archive_hash => ArchiveHash, tracks => Tracks},
                MarkerBinary = term_to_binary(Marker),
                require(file:write_file(filename:join(Stage, "manifest.term"), MarkerBinary,
                                        [binary, exclusive, sync])),
                case file:rename(Stage, Target) of
                    ok -> ok;
                    {error, eexist} -> cleanup(Stage);
                    {error, enotempty} -> cleanup(Stage);
                    {error, Reason} -> fail({cache_commit, Reason})
                end,
                load_cache(Target, Root, ReleaseHash, ArchiveHash)
            after cleanup(Stage) end;
        {ok, _} -> fail(unsafe_cache_entry);
        {error, Reason} -> fail({cache_directory, Reason})
    end;
prepare(_, _, _, _) -> fail(invalid_media_input).

release_hash(Release) ->
    hex(crypto:hash(sha256,term_to_binary(maps:with(
        [id,source_url,license,license_evidence,title,artist,tags],Release)))).

release_target(Root,ReleaseHash,ArchiveHash) ->
    Key=hex(crypto:hash(sha256,<<ReleaseHash/binary,ArchiveHash/binary>>)),
    filename:join(Root,binary_to_list(Key)).

limits(Opts) when is_map(Opts) ->
    #{archive => bounded(max_archive_bytes, Opts, 256*?MIB, 256*?MIB),
      audio => bounded(max_audio_bytes, Opts, 64*?MIB, 128*?MIB),
      total => bounded(max_total_bytes, Opts, 256*?MIB, 512*?MIB),
      entries => bounded(max_entries, Opts, 512, 2048),
      ratio => bounded(max_ratio, Opts, 20, 100)};
limits(_) -> fail(invalid_options).
bounded(Key, Opts, Default, Max) ->
    case maps:get(Key, Opts, Default) of
        N when is_integer(N), N > 0, N =< Max -> N;
        _ -> fail({invalid_limit, Key})
    end.

%% Reject malformed directories before inflating anything. Every entry counts
%% towards the limits, including artwork/text that will never be extracted.
directory(Bin, Limits) ->
    Size = byte_size(Bin),
    Start = max(0, Size - 65557),
    Tail = binary:part(Bin, Start, Size - Start),
    Matches = binary:matches(Tail, <<16#50,16#4b,5,6>>),
    Pos = case Matches of [] -> fail(not_zip); _ -> Start + element(1, lists:last(Matches)) end,
    EOCD = binary:part(Bin, Pos, Size-Pos),
    case EOCD of
        <<16#06054b50:32/little, 0:16, 0:16, N:16/little, N:16/little,
          CDSz:32/little, CDOff:32/little, CommentSz:16/little, Comment/binary>>
          when N < 65535, CDSz < 16#ffffffff, CDOff < 16#ffffffff,
               byte_size(Comment) =:= CommentSz, CDOff + CDSz =:= Pos ->
            check(N =< maps:get(entries, Limits), too_many_archive_entries),
            CD = binary:part(Bin, CDOff, CDSz),
            Entries = central(CD, N, CDOff, []),
            Names = [maps:get(name,E) || E <- Entries],
            check(length(Names) =:= length(lists:usort(Names)), duplicate_archive_name),
            Total = lists:sum([maps:get(size,E) || E <- Entries]),
            check(Total =< maps:get(total,Limits), archive_expansion_limit),
            lists:foreach(fun(E) -> validate_entry(E, Limits) end, Entries),
            Entries;
        _ -> fail(unsupported_zip_directory)
    end.

central(<<>>, 0, _CDOff, Acc) -> lists:reverse(Acc);
central(<<16#02014b50:32/little, _Made:16/little, _Need:16/little,
          Flags:16/little, Method:16/little, _Time:16/little, _Date:16/little,
          CRC:32/little, Comp:32/little, Size:32/little, NSz:16/little,
          ESz:16/little, CSz:16/little, Disk:16/little, _IA:16/little,
          Attr:32/little, Offset:32/little, Rest/binary>>, N, CDOff, Acc) when N > 0 ->
    case Rest of
        <<Name:NSz/binary, _Extra:ESz/binary, _Comment:CSz/binary, More/binary>> ->
            check(Disk =:= 0 andalso Comp < 16#ffffffff andalso Size < 16#ffffffff
                  andalso Offset < CDOff, unsupported_zip_entry),
            Entry = #{name=>Name, flags=>Flags, method=>Method, crc=>CRC,
                      compressed=>Comp, size=>Size, offset=>Offset, attr=>Attr,
                      cd_offset=>CDOff},
            central(More, N-1, CDOff, [Entry|Acc]);
        _ -> fail(truncated_zip_directory)
    end;
central(_, _, _, _) -> fail(malformed_zip_directory).

validate_entry(E, Limits) ->
    Name = maps:get(name,E), Size = maps:get(size,E), Comp = maps:get(compressed,E),
    ModeType = (maps:get(attr,E) bsr 16) band 8#170000,
    check(ModeType =:= 0 orelse ModeType =:= 8#100000 orelse ModeType =:= 8#040000,
          archive_link_or_special_file),
    check(valid_name(Name), unsafe_archive_path),
    check((maps:get(flags,E) band 1) =:= 0, encrypted_archive),
    check(lists:member(maps:get(method,E), [0,8]), unsupported_zip_method),
    check(Size =< maps:get(audio,Limits), archive_file_too_large),
    check(Size =< max(1,Comp) * maps:get(ratio,Limits), archive_compression_ratio).

valid_name(Name) when is_binary(Name), byte_size(Name)>0, byte_size(Name)=<1024 ->
    Parts = binary:split(Name, <<"/">>, [global]),
    NoDot = lists:all(fun(P)-> P=/= <<"..">> andalso P=/= <<".">> end,Parts),
    NoControl = not lists:any(fun(C)->C<32 orelse C=:=127 end,binary_to_list(Name)),
    NoDot andalso NoControl andalso binary:first(Name)=/=$/ andalso
      binary:match(Name, <<"\\">>)=:=nomatch andalso binary:match(Name, <<":">>)=:=nomatch;
valid_name(_) -> false.

is_audio(Name) -> lists:member(string:lowercase(filename:extension(binary_to_list(Name))),
                             [".mp3",".flac",".ogg",".opus",".wav",".m4a"]).

%% Conservative container signatures only, not a codec validator/sandbox. In
%% particular, a licence-page HTML response or M3U named .mp3 is not audio.
audio_format(Name) ->
    case string:lowercase(filename:extension(binary_to_list(Name))) of
        ".mp3" -> <<"mp3">>;
        ".flac" -> <<"flac">>;
        ".ogg" -> <<"ogg">>;
        ".opus" -> <<"ogg">>;
        ".wav" -> <<"wav">>;
        ".m4a" -> <<"mov">>
    end.
valid_audio(<<"mp3">>, <<"ID3",V,_Rev,Flags,A,B,C,D,Rest/binary>>) when V>=2,V=<4 ->
    case ((A bor B bor C bor D) band 128)=:=0 of
        true ->
            TagSize=(A bsl 21)+(B bsl 14)+(C bsl 7)+D,
            Footer=case V=:=4 andalso (Flags band 16)=/=0 of true->10;false->0 end,
            Skip=TagSize+Footer,
            case Rest of <<_:Skip/binary,Frames/binary>> -> mp3_frame(Frames); _ -> false end;
        false -> false
    end;
valid_audio(<<"mp3">>, B) -> mp3_frame(B);
valid_audio(<<"flac">>, <<"fLaC",_:32,_/binary>>) -> true;
valid_audio(<<"ogg">>, <<"OggS",0,_/binary>>) -> true;
valid_audio(<<"wav">>, <<"RIFF",Sz:32/little,"WAVE",Tail/binary>>) -> Sz>=4 andalso Sz=<4+byte_size(Tail);
valid_audio(<<"mov">>, <<Sz:32/big,"ftyp",_:8/binary,Tail/binary>>) -> Sz>=16 andalso Sz=<16+byte_size(Tail);
valid_audio(_,_) -> false.
mp3_frame(<<255,B,C,_D,_/binary>>) ->
    (B band 16#e0)=:=16#e0 andalso ((B bsr 3) band 3)=/=1 andalso
    ((B bsr 1) band 3)=/=0 andalso ((C bsr 4) band 15)>0 andalso
    ((C bsr 4) band 15)<15 andalso ((C bsr 2) band 3)=/=3;
mp3_frame(_) -> false.

extract_audio([], _Archive, _Release, _Stage, _Target, _Root, _Limits, Acc) -> lists:reverse(Acc);
extract_audio([E|Rest], Archive, Release, Stage, Target, Root, Limits, Acc) ->
    Data = extract_entry(E, Archive, Limits),
    Format = audio_format(maps:get(name,E)),
    check(valid_audio(Format,Data), invalid_audio_signature),
    Digest = hex(crypto:hash(sha256,Data)),
    Name = maps:get(name,E),
    %% Generated names ensure even Unicode oddities in archive names never
    %% become installation paths. Preserve original name only as metadata.
    Id = hex(crypto:hash(sha256, <<(maps:get(id,Release))/binary, Name/binary, Digest/binary>>)),
    File = binary_to_list(Id) ++ string:lowercase(filename:extension(binary_to_list(Name))),
    require(file:write_file(filename:join(Stage,File),Data,[binary,exclusive,sync])),
    require(file:change_mode(filename:join(Stage,File),8#600)),
    Track = #{id=>Id, title=>unicode:characters_to_binary(filename:rootname(filename:basename(binary_to_list(Name)))),
              artist=>maps:get(artist,Release,<<"Unknown artist">>),
              album=>maps:get(title,Release,<<>>), archive_name=>Name,
              source=>ektoplazm, source_url=>maps:get(source_url,Release),
              license=>maps:get(license,Release),
              license_evidence=>maps:get(license_evidence,Release,#{}),
              tags=>maps:get(tags,Release,[]), release_id=>maps:get(id,Release),
              sha256=>Digest, bytes=>byte_size(Data), media_format=>Format, cache_root=>Root,
              local_path=>filename:join(Target,File)},
    extract_audio(Rest,Archive,Release,Stage,Target,Root,Limits,[Track|Acc]).

extract_entry(E, Bin, Limits) ->
    Offset = maps:get(offset,E),
    Local = binary:part(Bin,Offset,byte_size(Bin)-Offset),
    case Local of
        <<16#04034b50:32/little, _Need:16/little, Flags:16/little,
          Method:16/little, _Time:16/little, _Date:16/little,
          _CRC:32/little, _Comp:32/little, _Size:32/little,
          NSz:16/little, ESz:16/little, Rest/binary>> ->
            check(Flags=:=maps:get(flags,E) andalso Method=:=maps:get(method,E), zip_header_mismatch),
            Comp = maps:get(compressed,E),
            check(Offset+30+NSz+ESz+Comp =< maps:get(cd_offset,E), overlapping_zip_entry),
            case Rest of
                <<Name:NSz/binary, _Extra:ESz/binary, Compressed:Comp/binary, _/binary>> ->
                    check(Name=:=maps:get(name,E), zip_name_mismatch),
                    Cap = min(maps:get(size,E),maps:get(audio,Limits)),
                    Data = case Method of 0 -> Compressed; 8 -> inflate(Compressed,Cap) end,
                    check(byte_size(Data)=:=maps:get(size,E), zip_size_mismatch),
                    check(erlang:crc32(Data)=:=maps:get(crc,E), zip_crc_mismatch),
                    Data;
                _ -> fail(truncated_zip_file)
            end;
        _ -> fail(malformed_zip_header)
    end.

inflate(Data, Cap) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z,-15),
        Parts = inflate_loop(Z,zlib:safeInflate(Z,Data),Cap,0,[]),
        ok = zlib:inflateEnd(Z),
        iolist_to_binary(lists:reverse(Parts))
    after zlib:close(Z) end.
inflate_loop(Z,{Status,Output},Cap,N,Acc) when Status=:=continue; Status=:=finished ->
    N1 = N+iolist_size(Output), check(N1=<Cap, inflated_audio_limit),
    case Status of
        continue -> inflate_loop(Z,zlib:safeInflate(Z,[]),Cap,N1,[Output|Acc]);
        finished -> [Output|Acc]
    end;
inflate_loop(_,_,_,_,_) -> fail(invalid_deflate_stream).

cache_dir(Dir0) ->
    Dir = filename:join(filename:absname(path(Dir0)), "ecdj-media-v1"),
    check(not lists:any(fun(P)->P=:= ".." orelse P=:= "." end,filename:split(Dir)), unsafe_cache_path),
    ensure_components(filename:split(Dir), ""),
    require(file:change_mode(Dir,8#700)),
    Dir.
ensure_components([],_) -> ok;
ensure_components([Part|Rest],Parent) ->
    Current = case Parent of ""->Part; _->filename:join(Parent,Part) end,
    case file:read_link_info(Current) of
        {ok,#file_info{type=directory}} -> ok;
        {error,enoent} -> require(file:make_dir(Current)), require(file:change_mode(Current,8#700));
        _ -> fail(unsafe_cache_path)
    end,
    ensure_components(Rest,Current).

load_cache(Target, Root, RH, AH) ->
    Marker = marker(Target),
    check(maps:get(release_hash,Marker)=:=RH andalso maps:get(archive_hash,Marker)=:=AH, cache_manifest_mismatch),
    Tracks = maps:get(tracks,Marker),
    check(is_list(Tracks) andalso length(Tracks)=<2048, invalid_cache_manifest),
    lists:foreach(fun(T)-> check(maps:get(cache_root,T)=:=Root, cache_manifest_mismatch),
                             verify_cached(T,Target) end,Tracks),
    {ok,Tracks}.
marker(Target) ->
    Path = filename:join(Target,"manifest.term"),
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular,size=Size}} when Size=<2*?MIB -> ok;
        _ -> fail(invalid_cache_manifest)
    end,
    Bin = require(file:read_file(Path)),
    check(not is_compressed_term(Bin), invalid_cache_manifest),
    case binary_to_term(Bin,[safe]) of
        M=#{version:=1,tracks:=_} -> M;
        _ -> fail(invalid_cache_manifest)
    end.

verify_track(Track) -> guarded(fun()->
    Root = path(maps:get(cache_root,Track)), Path = path(maps:get(local_path,Track)),
    Target = filename:dirname(Path),
    check(filename:dirname(Target)=:=Root, outside_media_cache),
    check(is_hex(filename:basename(Target)), invalid_cache_key),
    ensure_existing_directory(Root), ensure_existing_directory(Target),
    M = marker(Target),
    check(lists:any(fun(Cached) -> maps:with(maps:keys(Cached),Track)=:=Cached end,
                    maps:get(tracks,M)), unregistered_cache_track),
    verify_cached(Track,Target)
end).
verify_cached(T,Target) ->
    P = path(maps:get(local_path,T)),
    check(filename:dirname(P)=:=Target andalso is_audio(unicode:characters_to_binary(P)), outside_media_cache),
    case file:read_link_info(P) of
        {ok,#file_info{type=regular,size=Size}} when Size=<128*?MIB ->
            check(Size=:=maps:get(bytes,T), cached_file_changed);
        _ -> fail(unsafe_cached_file)
    end,
    Fd = require(file:open(P,[read,binary,raw])),
    Digest = try hash_audio(Fd, crypto:hash_init(sha256), maps:get(bytes,T))
             after file:close(Fd) end,
    check(hex(Digest) =:= maps:get(sha256,T), cached_file_changed), ok.

hash_audio(Fd, Hash, Remaining) ->
    case file:read(Fd, 65536) of
        {ok, Chunk} when byte_size(Chunk) =< Remaining ->
            hash_audio(Fd, crypto:hash_update(Hash,Chunk), Remaining-byte_size(Chunk));
        eof when Remaining =:= 0 -> crypto:hash_final(Hash);
        {error, Reason} -> fail(Reason);
        _ -> fail(cached_file_changed)
    end.
ensure_existing_directory(P) ->
    %% Check all ancestors, not only the final directory; do not follow links.
    lists:foldl(fun(Part,Parent)->
        Current = case Parent of ""->Part; _->filename:join(Parent,Part) end,
        case file:read_link_info(Current) of {ok,#file_info{type=directory}}->ok; _->fail(unsafe_cache_path) end,
        Current end,"",filename:split(P)), ok.
is_compressed_term(<<131,80,_/binary>>) -> true;
is_compressed_term(_) -> false.
is_hex(S) -> length(S)=:=64 andalso lists:all(fun(C)->(C>=$0 andalso C=<$9) orelse (C>=$A andalso C=<$F) orelse (C>=$a andalso C=<$f) end,S).

play(Track) ->
    case verify_track(Track) of
        ok -> guarded(fun()->
            Path = maps:get(local_path,Track),
            case whereis(playlist) of undefined->fail(playlist_not_started); _->ok end,
            _ = require(playlist:add_files([Path])),
            load_verified_audio(Track),
            _ = require(playlist:sync_current_path(Path)), ok
        end);
        Error -> Error
    end.

%% The DJ session owns the queue for quota-managed recordings. A durable
%% playlist row would reference a missing file after an authorized eviction.
play_managed(Track) ->
    case verify_managed(Track) of
        ok -> guarded(fun() -> load_verified_audio(Track) end);
        Error -> Error
    end.

verify_managed(Track) ->
    guarded(fun() ->
        require(verify_track(Track)),
        require(erm_dj_catalog:authorize(Track))
    end).

load_verified_audio(Track) ->
    %% Recheck cancellation after manifest verification/playlist probing.
    case get(erm_dj_job_ref) of
        undefined -> ok;
        JobRef -> check(erm_dj_session:permit(JobRef), cancelled)
    end,
    case erm_mpv_proc:command(load_cached_audio,
                              [maps:get(local_path,Track),maps:get(media_format,Track)]) of
        ok -> ok;
        {ok,_} -> ok;
        {error,R} -> fail({playback,R});
        Other -> fail({playback,Other})
    end.

cleanup(Dir) ->
    case file:list_dir(Dir) of
        {ok,Names} -> lists:foreach(fun(Name)-> file:delete(filename:join(Dir,Name)) end,Names), file:del_dir(Dir),ok;
        _ -> ok
    end.
path(B) when is_binary(B) -> unicode:characters_to_list(B);
path(L) when is_list(L), L=/=[] -> L;
path(_) -> fail(invalid_path).
hex(B) -> binary:encode_hex(B).
require(ok) -> ok;
require({ok,V}) -> V;
require({error,R}) -> fail(R);
require(Other) -> fail({unexpected_result,Other}).
check(true,_) -> ok;
check(false,R) -> fail(R).
fail(R) -> throw({dj_media,R}).
guarded(Fun) ->
    try Fun() catch
        throw:{dj_media,R} -> {error,R};
        error:Reason -> {error,{invalid_media,Reason}};
        exit:Reason -> {error,{media_unavailable,Reason}}
    end.
