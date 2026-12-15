%% Retain ECDJ objects with references in Kubo's Mutable File System (MFS).
%% A track has a private, deterministic name under this catalogue's namespace.
%% Removing that reference never changes another application's pins. Shared,
%% unreachable blocks are reclaimed by the daemon's normal garbage collection.
-module(erm_dj_ipfs).
-export([put_metadata/2, catalog_root/1, music_root/1, put_track/2, drop_track/2, charge/1, plan/5]).

-export([snapshot_pin/2, snapshot_ls/3, snapshot_cat/3, valid_cid/1, api/1, http_profile/0]).

-define(CHUNK, 65536).
-define(MIB, 1048576).

%% Read immutable snapshot objects from the local Kubo API. An unpinned root
%% can still be available locally or through peers. These calls never pin it.
snapshot_pin(Cid, Opts) ->
    run(fun() ->
        Name = cid_arg(Cid),
        try snapshot_read("pin/ls", Name, [{"type","recursive"}], 8192, 8000, Opts) of
            B ->
                case jsx:decode(B, [return_maps]) of
                    #{<<"Keys">> := #{Cid := #{<<"Type">> := <<"recursive">>}}} -> recursive;
                    _ -> fail(invalid_pin_response)
                end
        catch throw:{dj_ipfs, {ipfs_rpc_status, 500, Message}} ->
            case Message =:= <<"path '",Cid/binary,"' is not pinned">> of
                true -> unpin;
                false -> fail({ipfs_rpc_status, 500, Message})
            end
        end
    end).

snapshot_ls(Cid, MaxLinks, Opts) when is_integer(MaxLinks), MaxLinks > 0, MaxLinks =< 4096 ->
    run(fun() ->
        B = snapshot_read("ls", cid_arg(Cid), [{"resolve-type","true"},{"size","true"}],
                          1024 + 1024 * MaxLinks, 8000, Opts),
        case jsx:decode(B, [return_maps]) of
            #{<<"Objects">> := [#{<<"Hash">> := Cid, <<"Links">> := Links}]}
                    when is_list(Links), length(Links) =< MaxLinks ->
                Rows = [snapshot_link(Link) || Link <- Links],
                Names = [N || #{name := N} <- Rows],
                case length(lists:usort(Names)) =:= length(Names) of
                    true -> Rows;
                    false -> fail(duplicate_snapshot_entry)
                end;
            _ -> fail(invalid_snapshot_listing)
        end
    end);
snapshot_ls(_, _, _) -> {error, invalid_snapshot_limit}.

snapshot_link(#{<<"Name">> := Name, <<"Hash">> := Hash, <<"Type">> := Type,
                <<"Size">> := Bytes}) when is_binary(Name), byte_size(Name)>0,
                byte_size(Name)=<255, is_integer(Bytes), Bytes>=0 ->
    case valid_cid(Hash) andalso Name=/= <<".">> andalso Name=/= <<"..">> andalso
         re:run(Name, <<"[\\x00-\\x1f\\x7f/\\\\]">>, [{capture, none}]) =:= nomatch of
        true ->
            Kind = case Type of 1 -> directory; 2 -> file; _ -> fail(invalid_snapshot_link) end,
            #{name => Name, cid => Hash, type => Kind, bytes => Bytes};
        false -> fail(invalid_snapshot_link)
    end;
snapshot_link(_) -> fail(invalid_snapshot_link).

snapshot_cat(Cid, Max, Opts) when is_integer(Max), Max>0, Max=<128*?MIB ->
    run(fun() ->
        %% length is enforced by Kubo. Probe one extra byte to distinguish an
        %% exact-size file from a truncated larger file, including chunked RPC.
        B = snapshot_read("cat", cid_arg(Cid), [{"length",integer_to_list(Max+1)}],
                          Max+1, 30000, Opts),
        case byte_size(B)=<Max of true -> B; false -> fail(snapshot_too_large) end
    end);
snapshot_cat(_, _, _) -> {error, invalid_snapshot_limit}.

valid_cid(Cid) when is_binary(Cid),byte_size(Cid)=<121 ->
    re:run(Cid, <<"\\A(?:Qm[1-9A-HJ-NP-Za-km-z]{44}|b[a-z2-7]{20,120})\\z">>,
           [{capture, none}])=:=match;
valid_cid(_) -> false.

cid_arg(Cid) ->
    case valid_cid(Cid) of true->binary_to_list(Cid); false->fail(invalid_ipfs_cid) end.

snapshot_read(Command, Cid, Extra, Max, DefaultTimeout, Opts) ->
    Now = erlang:monotonic_time(millisecond),
    Timeout = min(DefaultTimeout, maps:get(starter_deadline_ms, Opts, Now+DefaultTimeout)-Now),
    case Timeout>0 of false -> fail(snapshot_timeout); true -> ok end,
    Query = [{"arg",Cid},{"timeout",integer_to_list(Timeout)++"ms"} | Extra],
    request(Command, Query, [], "", <<>>, Opts, Timeout, Max).

put_metadata(Release, Opts) ->
    run(fun() ->
        Path = filename:join([catalog(Opts), hex_id(maps:get(id, Release)) ++ ".json"]),
        Public = maps:with([id, source, source_url, title, artist, display_title,
                            album, tags, description, released, release_date, published_at, license_status], Release),
        Tracks = [public_track(T) || T <- maps:get(tracks, Release, [])],
        Downloads = [maps:with([url, format, encoding], D) || D <- maps:get(downloads, Release, [])],
        write_json(Path, (with_license(Public, Release))#{
            version => 1, tracks => Tracks, downloads => Downloads}, Opts)
    end).

catalog_root(Opts) -> directory_cid(catalog, Opts).
music_root(Opts) -> directory_cid(root, Opts).

directory_cid(Which, Opts) ->
    run(fun() ->
        %% Publish a clean, enumerable catalogue even before the first release.
        Path = case Which of catalog -> catalog(Opts); root -> root(Opts) end,
        _ = request("files/mkdir", [{"arg", Path}, {"parents", "true"}], [], "", <<>>, Opts),
        stat(Path, directory, undefined, Opts)
    end).

put_track(T, Opts) ->
    run(fun() ->
        ok = require(erm_dj_media:permitted(T, Opts)),
        ok = require(erm_dj_media:verify_track(T)),
        Dir = track_dir(maps:get(id, T), Opts),
        Path = filename:join(Dir, "media"),
        Bytes = maps:get(bytes, T),
        Local = maps:get(local_path, T),
        %% Non-raw IO device: the inets request handler reads one bounded chunk
        %% per body callback, while its lifetime remains tied to this worker.
        Fd = require(file:open(Local, [read, binary])),
        Digest = binary:decode_hex(maps:get(sha256, T)),
        Cid = try write(Path, {file, Fd, Digest}, Bytes, Opts) after file:close(Fd) end,
        _ = write_json(filename:join(Dir, "attribution.json"),
            (public_track(T))#{version => 1, bytes => Bytes, sha256 => maps:get(sha256, T),
                               media_cid => Cid}, Opts),
        Cid
    end).

drop_track(Id, Opts) ->
    case run(fun() ->
        Dir = track_dir(Id, Opts),
        lists:foreach(fun(Name) ->
            Path = filename:join(Dir, Name),
            remove_file(staging(Path, Opts), Opts),
            remove_file(Path, Opts)
        end, ["media", "attribution.json"]),
        remove_directory(Dir, Opts)
    end) of
        {ok, ok} -> ok;
        E -> E
    end.

remove_directory(Path, Opts) ->
    %% Kubo requires recursive=true even for an empty directory. An unexpected
    %% entry prevents removal of the directory and is reported to the caller.
    try request("files/ls", [{"arg", Path}], [], "", <<>>, Opts) of
        B ->
            case maps:get(<<"Entries">>, decode(B)) of
                Empty when Empty =:= []; Empty =:= null ->
                    _ = request("files/rm", [{"arg", Path}, {"recursive", "true"}], [], "", <<>>, Opts),
                    %% Some Kubo versions report per-path rm errors with HTTP 200.
                    %% Require absence before releasing this track's quota charge.
                    try request("files/stat", [{"arg", Path}], [], "", <<>>, Opts) of
                        _ -> fail(ipfs_remove_failed)
                    catch throw:{mfs_missing, _} -> ok end;
                _ -> fail(unexpected_mfs_entries)
            end
    catch throw:{mfs_missing, _} -> ok end.

remove_file(Path, Opts) ->
    try request("files/rm", [{"arg", Path}], [], "", <<>>, Opts)
    catch throw:{mfs_missing, _} -> ok end.

%% Account for the local playback copy, Kubo content and a conservative
%% allowance for manifests, directory entries and UnixFS chunk overhead.
%% This measures this DJ's retained audio; unreferenced/shared Kubo blocks
%% and the independently retained public metadata catalogue are separate.
charge(N) when is_integer(N), N >= 0 ->
    2 * N + 32768 + 8192 * ((N + 262143) div 262144).

%% A decision is atomic: never delete half a set of victims then discover
%% the remaining budget is locked by a queued or higher-priority track.
plan(Inventory, Protected, Incoming, Score, Quota)
  when is_map(Inventory), is_integer(Incoming), Incoming >= 0,
       (is_number(Score) orelse Score =:= infinity), is_integer(Quota), Quota >= 0 ->
    try
        Locks = case Protected of
            M when is_map(M) -> M;
            L when is_list(L) -> maps:from_keys(L, true)
        end,
        {Used, Evictable} = maps:fold(fun(Id, Row, {N, Acc}) ->
            #{bytes := Bytes, score := Rank} = Row,
            true = is_integer(Bytes) andalso Bytes >= 0 andalso is_number(Rank),
            Time = maps:get(last_used, Row, 0),
            true = is_integer(Time),
            case (Score =:= infinity orelse Rank =< Score) andalso not maps:is_key(Id, Locks) of
                true -> {N + Bytes, [{Rank, Time, Id, Bytes} | Acc]};
                false -> {N + Bytes, Acc}
            end
        end, {0, []}, Inventory),
        victims(Used + Incoming - Quota, lists:sort(Evictable), [])
    catch error:_ -> {error, invalid_quota_inventory} end;
plan(_, _, _, _, _) -> {error, invalid_quota}.

victims(N, _, Acc) when N =< 0 -> {ok, lists:reverse(Acc)};
victims(N, [{_, _, Id, Bytes}|Rest], Acc) -> victims(N - Bytes, Rest, [Id | Acc]);
victims(_, [], _) -> {error, quota_exhausted}.

public_track(T) ->
    with_license(maps:with([id, release_id, source, source_url, title, artist, album,
                            tags, track_number, duration, duration_ms, bpm, media_kind,
                            media_url, archive_url, archive_name, media_format, license_status], T), T).

with_license(Map, Source) ->
    lists:foldl(fun({Key, Keys}, Acc) ->
        case maps:find(Key, Source) of
            {ok, Value} when is_map(Value) -> Acc#{Key => maps:with(Keys, Value)};
            _ -> Acc
        end
    end, Map, [{license, [id, url, version, nc, nd, sa]},
               {license_evidence, [page_url, html_sha256, kind, license_url]}]).

catalog(Opts) -> filename:join(root(Opts), "catalog").
track_dir(Id, Opts) -> filename:join([root(Opts), "audio", hex_id(Id)]).
root(Opts) ->
    Dir = filename:absname(maps:get(data_dir, Opts)),
    Scope = string:lowercase(binary:encode_hex(crypto:hash(sha256, unicode:characters_to_binary(Dir)))),
    filename:join("/erm-ecdj-v1", binary_to_list(Scope)).

hex_id(Id) when is_binary(Id), byte_size(Id) =:= 64 ->
    case re:run(Id, <<"\\A[0-9A-Fa-f]{64}\\z">>, [{capture, none}]) of
        match -> binary_to_list(Id);
        _ -> fail(invalid_catalog_id)
    end;
hex_id(_) -> fail(invalid_catalog_id).

write_json(Path, Value, Opts) ->
    Bin = iolist_to_binary(jsx:encode(Value)),
    case byte_size(Bin) =< 2 * ?MIB of
        true -> write(Path, {binary, Bin}, byte_size(Bin), Opts);
        false -> fail(metadata_too_large)
    end.

write(Path, Source, Bytes, Opts) ->
    Boundary = binary:encode_hex(crypto:strong_rand_bytes(16)),
    Prefix = <<"--", Boundary/binary, "\r\nContent-Disposition: form-data; name=\"file\"; ",
               "filename=\"content\"\r\nContent-Type: application/octet-stream\r\n\r\n">>,
    Suffix = <<"\r\n--", Boundary/binary, "--\r\n">>,
    Length = byte_size(Prefix) + Bytes + byte_size(Suffix),
    Type = "multipart/form-data; boundary=" ++ binary_to_list(Boundary),
    Headers = [{"content-length", integer_to_list(Length)}],
    Body = case Source of
        {binary, Data} -> [Prefix, Data, Suffix];
        {file, Fd, Digest} ->
            State = {Fd, Bytes, Suffix, crypto:hash_init(sha256), Digest},
            {fun multipart/1, {prefix, Prefix, State}}
    end,
    %% /files/write uses MFS's incremental DAG modifier, which can produce
    %% different child boundaries for identical large files. The UnixFS add
    %% importer below fixes the encoding across clients and repeated imports.
    Temp = staging(Path, Opts),
    _ = request("files/mkdir", [{"arg", filename:dirname(Temp)}, {"parents", "true"}], [], "", <<>>, Opts),
    remove_file(Temp, Opts),
    Query = [{"pin", "false"}, {"to-files", Temp}, {"cid-version", "1"},
             {"chunker", "size-262144"}, {"raw-leaves", "true"}, {"hash", "sha2-256"},
             {"max-file-links", "174"}, {"trickle", "false"}, {"wrap-with-directory", "false"}],
    try
        #{<<"Hash">> := Cid} = decode(request("add", Query, Headers, Type, Body, Opts)),
        %% The staged MFS reference protects the complete DAG from GC until
        %% replacement. Verify it because add can report late errors in trailers.
        Cid = stat(Temp, file, Bytes, Opts),
        _ = request("files/cp", [{"arg", Temp}, {"arg", Path}, {"parents", "true"}, {"force", "true"}],
                    [], "", <<>>, Opts),
        Cid = stat(Path, file, Bytes, Opts)
    after remove_file(Temp, Opts) end.

%% Keep incomplete imports outside the tree whose CID is shared publicly.
%% A deterministic slot per path lets a retry clear an interrupted add.
staging(Path, Opts) ->
    Key = binary:encode_hex(crypto:hash(sha256, unicode:characters_to_binary(Path))),
    filename:join(root(Opts) ++ "-pending", binary_to_list(Key)).

multipart({prefix, Prefix, State}) -> {ok, Prefix, State};
multipart({_Fd, 0, Suffix, Hash, Digest}) ->
    %% Complete the multipart message only when the bytes sent match the
    %% verified local manifest, including if the file changed during upload.
    Digest = crypto:hash_final(Hash),
    {ok, Suffix, done};
multipart({Fd, N, Suffix, Hash, Digest}) when N > 0 ->
    {ok, Chunk} = file:read(Fd, min(N, ?CHUNK)),
    {ok, Chunk, {Fd, N - byte_size(Chunk), Suffix, crypto:hash_update(Hash, Chunk), Digest}};
multipart(done) -> eof.

stat(Path, Type, Bytes, Opts) ->
    Query = [{"arg", Path}],
    Info = decode(request("files/stat", Query, [], "", <<>>, Opts)),
    Wanted = atom_to_binary(Type, utf8),
    case Info of
        #{<<"Type">> := Wanted, <<"Hash">> := Cid, <<"Size">> := Size}
          when is_binary(Cid), (Bytes =:= undefined orelse Bytes =:= Size) ->
            %% Paths are always built from local IDs, never these remote replies.
            case valid_cid(Cid) of true -> Cid; false -> fail(invalid_ipfs_cid) end;
        _ -> fail(ipfs_stat_mismatch)
    end.

request(Command, Query, Headers, Type, Body, Opts) ->
    request(Command, Query, Headers, Type, Body, Opts, 60000, ?MIB).

request(Command, Query, Headers, Type, Body, Opts, Timeout, Limit) ->
    Endpoint = api(Opts),
    URL = Endpoint ++ "/api/v0/" ++ Command ++ "?" ++ uri_string:compose_query(Query),
    Profile = http_profile(),
    HttpOpts = [{autoredirect, false}, {timeout, Timeout}, {connect_timeout, min(3000, Timeout)}],
    %% A nonempty per-request socket_opts makes httpc use a fresh connection.
    %% A reused handler can retain a previous RPC's smaller or larger body cap.
    BodyOpts = [{body_format, binary}, {socket_opts,[{nodelay,true}]},
                {max_body_size, Limit}, {max_header_size, 16384}],
    case httpc:request(post, {URL, Headers, Type, Body}, HttpOpts, BodyOpts, Profile) of
        {ok, {{_, 200, _}, RespHeaders, B}} when byte_size(B) =< Limit ->
            case proplists:get_value("x-stream-error", RespHeaders) of
                undefined -> B;
                _ when Command =:= "files/rm" ->
                    %% Kubo 0.38 returns 200 + trailer for a missing MFS path.
                    %% A removal is idempotent only for that specific error.
                    case binary:match(B, <<": file does not exist">>) of
                        nomatch -> fail(ipfs_remove_failed);
                        _ -> throw({mfs_missing, missing_file})
                    end;
                _ -> fail(incomplete_ipfs_stream)
            end;
        {ok, {{_, 200, _}, _, _}} -> fail(ipfs_reply_too_large);
        {ok, {{_, Status, _}, _, B}} -> kubo_error(Status, B);
        {error, R} -> fail({ipfs_rpc, R})
    end.

%% The default HTTP profile may use a corporate proxy. Kubo only uses loopback.
http_profile() ->
    _ = require(application:ensure_all_started(inets)),
    case inets:start(httpc, [{profile, erm_dj_ipfs}]) of
        {ok, _} -> erm_dj_ipfs;
        {error, {already_started, _}} -> erm_dj_ipfs;
        {error, Reason} -> fail({ipfs_rpc, Reason})
    end.

%% Kubo's control API is privileged. Never follow redirects or let release
%% metadata select the endpoint. This adapter supports a local daemon only.
api(Opts) ->
    Default = "http://127.0.0.1:5001",
    URL = unicode:characters_to_list(maps:get(ipfs_api, Opts, Default)),
    P = uri_string:parse(URL),
    Safe = is_map(P) andalso maps:get(scheme, P, "") =:= "http" andalso
        lists:member(maps:get(host, P, ""), ["127.0.0.1", "::1", "localhost"]) andalso
        lists:member(maps:get(path, P, ""), ["", "/"]) andalso
        maps:without([scheme, host, port, path], P) =:= #{},
    case Safe of true -> uri_string:recompose(P#{path => ""}); false -> fail(invalid_ipfs_api) end.

kubo_error(Status, Body) ->
    Error = try maps:get(<<"Message">>, decode(Body), <<>>) catch _:_ -> <<>> end,
    Message = binary:part(Error, 0, min(byte_size(Error), 256)),
    case Status =:= 500 andalso re:run(Message, <<"file does not exist|file not found|no such file">>,
                                       [caseless, {capture, none}]) =:= match of
        true -> throw({mfs_missing, Message});
        false -> fail({ipfs_rpc_status, Status, Message})
    end.

decode(B) when byte_size(B) =< 65536 -> jsx:decode(B, [return_maps]);
decode(_) -> fail(ipfs_reply_too_large).

require({ok, V}) -> V;
require(ok) -> ok;
require({error, R}) -> fail(R).
fail(R) -> throw({dj_ipfs, R}).
run(F) ->
    try {ok, F()} catch
        throw:{dj_ipfs, R} -> {error, R};
        throw:{mfs_missing, _} -> {error, missing_ipfs_object};
        C:R -> {error, {ipfs_storage, C, R}}
    end.
