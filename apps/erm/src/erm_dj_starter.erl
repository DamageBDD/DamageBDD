%% Read version 1 of the public ERM music snapshot by immutable UnixFS links.
%% A catalog load reads release documents and attribution only. The media CID
%% is opened separately for the selected track after checking current rights.
-module(erm_dj_starter).
-export([root/0, load/2, audio/4]).

-define(MAX_RELEASES, 4096).
-define(MAX_AUDIO, 1024).
-define(MAX_TRACKS, 50000).
-define(MAX_DOC, 524288).
-define(MAX_CATALOG_BYTES, 33554432).
-define(MAX_ATTR, 16384).

root() -> <<"QmPZ4o2JpbEeEkvX2g9KZ9Pu6eauXS9EYjpeaTcCPZzxGg">>.

load(Root0, Opts) -> guarded(fun() ->
    Root = trusted_root(Root0,Opts),
    IP = maps:get(ipfs_module,Opts,erm_dj_ipfs),
    Deadline = erlang:monotonic_time(millisecond) + 300000,
    ReadOpts = Opts#{starter_deadline_ms=>Deadline},
    Ctx = {IP,ReadOpts,Deadline},
    Pin = case IP:snapshot_pin(Root,ReadOpts) of
        {ok,P} -> P;
        _ -> unknown
    end,
    RootLinks = links(Root,8,Ctx),
    Catalog = child(<<"catalog">>,directory,RootLinks),
    Files = links(maps:get(cid,Catalog),?MAX_RELEASES,Ctx),
    true = Files =/= [] andalso lists:sum([maps:get(bytes,L) || L <- Files]) =< ?MAX_CATALOG_BYTES,
    P0 = #{releases=>0,total_releases=>length(Files),tracks=>0,recordings=>0},
    progress(P0,Opts),
    {Rs,Tracks,P1} = lists:foldl(fun(Link,{Acc,ById,P}) ->
        #{type:=file,name:= <<Id:64/binary,".json">>} = Link,
        R = release(document(Link,?MAX_DOC,Ctx),Id),
        Updated = lists:foldl(fun(T,A) ->
            Tid = maps:get(id,T),
            false = maps:is_key(Tid,A),
            A#{Tid=>T#{release_id=>Id}}
        end,ById,maps:get(tracks,R)),
        N = map_size(Updated),
        true = N =< ?MAX_TRACKS,
        Progress = P#{releases=>maps:get(releases,P)+1,tracks=>N},
        progress(Progress,Opts),
        {[R|Acc],Updated,Progress}
    end,{[],#{},P0},Files),
    Audio = case [L || #{name:= <<"audio">>}=L <- RootLinks] of
        [] -> #{};
        [#{type:=directory,cid:=AudioDir}] ->
            lists:foldl(fun(#{name:=Tid,type:=directory,cid:=Dir},A) ->
                T = maps:get(Tid,Tracks),
                Ref = recording(Root,Dir,T,Ctx),
                progress(P1#{recordings=>map_size(A)+1},Opts),
                A#{Tid=>Ref}
            end,#{},links(AudioDir,?MAX_AUDIO,Ctx))
    end,
    #{releases=>lists:reverse(Rs),audio=>Audio,pin=>Pin}
end).

audio(D,Ref,Limit,Opts) -> guarded(fun() ->
    #{root:=Root,identity:=Identity,bytes:=Bytes,sha256:=Digest,media_cid:=Cid} = Ref,
    Root = trusted_root(Root,Opts),
    case identity(D) =:= Identity of
        true -> ok;
        false -> fail(starter_recording_changed)
    end,
    ok = result(erm_dj_media:permitted(D,Opts)),
    case is_integer(Limit) andalso Bytes>0 andalso Bytes=<Limit of
        false -> fail(starter_audio_too_large); true -> ok
    end,
    IP = maps:get(ipfs_module,Opts,erm_dj_ipfs),
    Bin = result(IP:snapshot_cat(Cid,Bytes,Opts)),
    case byte_size(Bin)=:=Bytes andalso binary:encode_hex(crypto:hash(sha256,Bin))=:=Digest of
        true -> Bin;
        false -> fail(starter_recording_corrupt)
    end
end).

trusted_root(Root,Opts) ->
    Expected = maps:get(starter_root,Opts,root()),
    case Expected of false -> fail(starter_disabled); _ -> ok end,
    CID = unicode:characters_to_binary(Expected),
    case CID =:= unicode:characters_to_binary(Root) andalso erm_dj_ipfs:valid_cid(CID) of
        true -> CID; false -> fail(invalid_starter_root)
    end.

links(Cid,Limit,{IP,Opts,Deadline}) ->
    check_deadline(Deadline),
    Ls = result(IP:snapshot_ls(Cid,Limit,Opts)),
    true = is_list(Ls) andalso length(Ls)=<Limit,
    Names = [maps:get(name,L) || L <- Ls],
    true = length(lists:usort(Names))=:=length(Names),
    Ls.

child(Name,Type,Ls) ->
    [L] = [L || L=#{name:=N,type:=T} <- Ls,N=:=Name,T=:=Type], L.

document(#{cid:=Cid,type:=file,bytes:=N},Max,{IP,O,Deadline}) ->
    check_deadline(Deadline),
    true = is_integer(N) andalso N>0 andalso N=<Max,
    Json = result(IP:snapshot_cat(Cid,N,O)),
    true = byte_size(Json)=:=N,
    jsx:decode(Json,[return_maps]).

check_deadline(D) ->
    case erlang:monotonic_time(millisecond) < D of true->ok; false->fail(starter_timeout) end.

progress(P,Opts) ->
    case maps:find(starter_progress,Opts) of {ok,Fun} when is_function(Fun,1) -> Fun(P); _ -> ok end.

%% Converting a finite list of known keys also keeps local paths, queue state
%% and unknown JSON fields out of the private catalog.
fields(Keys,M) -> maps:from_list([{K,V} || K<-Keys,{ok,V}<-[maps:find(atom_to_binary(K,utf8),M)]]).

release(#{<<"version">>:=1,<<"source">>:= <<"ektoplazm">>,<<"id">>:=Id,
          <<"source_url">>:=Url,<<"title">>:=Title,<<"artist">>:=Artist,
          <<"tracks">>:=Tracks,<<"downloads">>:=DL}=J,Id) ->
    {ok,Url} = erm_dj_ektoplazm:release_url(Url),
    Id = id(Url),
    text(Title), text(Artist),
    Tags = tags(J), Rights = rights(J,Url),
    true = is_list(Tracks) andalso length(Tracks)=<2048,
    true = is_list(DL) andalso length(DL)=<32,
    Optional = fields([display_title,album],J),
    lists:foreach(fun text/1,maps:values(Optional)),
    R = maps:merge(Optional,Rights#{source=>ektoplazm,id=>Id,source_url=>Url,title=>Title,artist=>Artist,tags=>Tags}),
    R#{tracks=>[track(T,R,Rights) || T<-Tracks],downloads=>[download(D) || D<-DL]}.

download(#{<<"url">>:=U,<<"format">>:= <<"zip">>,<<"encoding">>:=E}) ->
    {ok,U} = erm_dj_ektoplazm:media_url(U,zip),
    #{url=>U,format=>zip,encoding=>enum(E,[mp3,flac,unknown])}.

rights(#{<<"license">>:=L,<<"license_evidence">>:=E},Url) ->
    #{<<"url">>:=LicenseUrl} = L,
    {ok,License} = erm_dj_ektoplazm:parse_license(LicenseUrl),
    License = fields([id,url,version,nc,nd,sa],L),
    #{page_url:=Url,license_url:=LicenseUrl,html_sha256:=H,kind:=K} =
        Evidence = fields([page_url,license_url,html_sha256,kind],E),
    hex_digest(H),
    Kind = enum(K,[release_page_assertion,catalog_release_license_paragraphs]),
    #{license=>License,license_evidence=>Evidence#{kind=>Kind}};
rights(#{<<"license_status">>:=S}=J,_) when not is_map_key(<<"license">>,J),
                                            not is_map_key(<<"license_evidence">>,J) ->
    #{license_status=>enum(S,[missing_release_license,ambiguous_release_license,unsupported_release_license])}.

track(#{<<"id">>:=Id,<<"source">>:= <<"ektoplazm">>,<<"source_url">>:=Url,
        <<"title">>:=Title,<<"artist">>:=Artist,<<"album">>:=Album,<<"media_kind">>:=K,
        <<"track_number">>:=Number}=J,#{source_url:=Url,title:=Album},Rights) ->
    text(Title), text(Artist),
    true = is_integer(Number) andalso Number>0 andalso Number=<2048,
    Rights = rights(J,Url),
    Kind = enum(K,[metadata,preview]),
    T = Rights#{id=>Id,source=>ektoplazm,source_url=>Url,title=>Title,artist=>Artist,
                album=>Album,track_number=>Number,tags=>tags(J),media_kind=>Kind},
    T1 = case maps:find(<<"media_url">>,J) of
        {ok,U} ->
            preview = Kind, {ok,U}=erm_dj_ektoplazm:media_url(U,audio),
            Id=id(<<Url/binary,"#",U/binary>>), T#{media_url=>U};
        error ->
            metadata = Kind, Id=id(<<Url/binary,"#track:",(integer_to_binary(Number))/binary>>), T
    end,
    T2 = case maps:find(<<"archive_url">>,J) of
        {ok,A} -> {ok,A}=erm_dj_ektoplazm:media_url(A,zip), T1#{archive_url=>A};
        error -> T1
    end,
    case maps:find(<<"bpm">>,J) of
        {ok,B} when is_integer(B), B>0, B=<400 -> T2#{bpm=>B};
        error -> T2
    end.

recording(Root,Dir,T,Ctx) ->
    Children = links(Dir,2,Ctx),
    #{cid:=Media,bytes:=N}=child(<<"media">>,file,Children),
    true=is_integer(N) andalso N>0 andalso N=<128 bsl 20,
    J=document(child(<<"attribution.json">>,file,Children),?MAX_ATTR,Ctx),
    #{<<"version">>:=1,<<"media_cid">>:=Media,<<"sha256">>:=H,<<"bytes">>:=N,
      <<"source">>:= <<"ektoplazm">>,<<"media_kind">>:=K}=J,
    Kind=enum(K,[full,preview]), Url=maps:get(source_url,T),
    A=fields(identity_keys(),J),
    %% A full receipt is paired with the archive URL; its catalog row can
    %% additionally describe a preview of the same track.
    Descriptor=T#{media_kind=>Kind},
    SourceKey=case Kind of full->archive_url; preview->media_url end,
    true=maps:is_key(SourceKey,T),
    Ident=identity(Descriptor),
    Receipted=maps:merge(A#{media_kind=>Kind},rights(J,Url)),
    true=identity(Receipted)=:=Ident,
    #{root=>Root,identity=>Ident,media_cid=>Media,sha256=>hex_digest(H),bytes=>N}.

identity_keys() -> [id,release_id,source_url,artist,title,album,track_number,media_kind,
                    archive_url,media_url,license,license_evidence].
identity(T) ->
    Ignore=case maps:get(media_kind,T) of full->media_url; preview->archive_url end,
    maps:remove(Ignore,maps:with(identity_keys(),T)).

hex_digest(B) when is_binary(B),byte_size(B)=:=64 -> binary:encode_hex(binary:decode_hex(B)).
id(B) -> string:lowercase(binary:encode_hex(crypto:hash(sha256,B))).
text(B) when is_binary(B),byte_size(B)>0,byte_size(B)=<1024 -> B.
tags(#{<<"tags">>:=Tags}) when is_list(Tags),length(Tags)=<64 ->
    [begin true=byte_size(Tag)=<128,text(Tag) end || Tag<-Tags].
enum(B,Allowed) -> [A]=[Atom || Atom<-Allowed,atom_to_binary(Atom,utf8)=:=B], A.

fail(R) -> throw({starter,R}).
result({ok,V}) -> V;
result(ok) -> ok;
result({error,R}) -> fail(R).
guarded(F) ->
    try {ok,F()} catch
        throw:{starter,R} -> {error,R};
        error:_ -> {error,invalid_starter_snapshot}
    end.
