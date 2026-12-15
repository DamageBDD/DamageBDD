%% Immutable release manifests. SHA-256 identifies bytes; Ed25519 establishes
%% authorship against an independently configured trust map. Neither is a test.
%% Canonical JSON v1: sorted UTF-8 object keys, integer numbers, no floats/null.
-module(ecai_release_package).
-include_lib("kernel/include/file.hrl").
-export([create/1, sign/3, verify/2, verify_artifact/5, verify_directory/3,
         export/1, import/1, canonical/1, digest_file/1, publish_file/1, example/0]).

-define(SCHEMA, <<"ecai-release-manifest/v1">>).
-define(ENVELOPE, <<"ecai-release-package/v1">>).
-define(MAX_MANIFEST, 1048576).

create(Input) -> guarded(fun() ->
    M = manifest(Input),
    {ok, #{schema => ?ENVELOPE, release_id => hex(crypto:hash(sha256, canonical(M))),
           manifest => M, signatures => []}}
end).

sign(Input, KeyId, PrivateKey) -> guarded(fun() ->
    E = envelope(Input),
    text(KeyId, 200),
    require(maps:get(<<"key_id">>, maps:get(<<"publisher">>, maps:get(manifest,E))) =:= KeyId,
            publisher_key_mismatch),
    require(is_binary(PrivateKey) andalso byte_size(PrivateKey) =:= 32, invalid_ed25519_seed),
    Signature = crypto:sign(eddsa, none, sign_bytes(E,KeyId), [PrivateKey,ed25519]),
    S = #{<<"key_id">> => KeyId, <<"algorithm">> => <<"Ed25519">>,
          <<"signature">> => base64:encode(Signature)},
    {ok, E#{signatures => [S]}}
end).

verify(Input, TrustedKeys) -> guarded(fun() ->
    E = envelope(Input), M = maps:get(manifest,E),
    KeyId = maps:get(<<"key_id">>, maps:get(<<"publisher">>,M)),
    Pub = maps:get(KeyId, TrustedKeys, undefined),
    require(is_binary(Pub) andalso byte_size(Pub) =:= 32, untrusted_publisher),
    Matches = [S || S <- maps:get(signatures,E), maps:get(<<"key_id">>,S) =:= KeyId],
    require(length(Matches) =:= 1, missing_or_duplicate_signature),
    [S] = Matches,
    Sig = base64:decode(maps:get(<<"signature">>,S)),
    require(byte_size(Sig) =:= 64 andalso
            crypto:verify(eddsa, none, sign_bytes(E,KeyId), Sig, [Pub,ed25519]),
            invalid_signature),
    {ok, M}
end).

verify_artifact(Input, Name, Path, TrustedKeys, Runtime) -> guarded(fun() ->
    {ok, M} = unwrap(verify(Input,TrustedKeys)),
    Artifacts = maps:get(<<"artifacts">>,M),
    case [A || A <- Artifacts, maps:get(<<"name">>,A) =:= Name] of
        [A] -> check_runtime(M,A,Runtime), check_file(Path,A), {ok,A};
        _ -> fail(artifact_not_found)
    end
end).

%% Call after copying into a directory writable only by the maintenance agent.
%% Every declared file is checked; at least one must match the target runtime.
%% The installer must separately validate archive entries before extraction.
verify_directory(Dir0, TrustedKeys, Runtime) -> guarded(fun() ->
    Dir = path(Dir0),
    {ok, #file_info{type=directory}} = file:read_link_info(Dir),
    ManifestPath = filename:join(Dir,"release.json"),
    {ok,#file_info{type=regular,size=Size}} = file:read_link_info(ManifestPath),
    require(Size =< ?MAX_MANIFEST, manifest_too_large),
    {ok,Bin} = file:read_file(ManifestPath),
    {ok,E} = unwrap(import(Bin)),
    {ok,M} = unwrap(verify(E,TrustedKeys)),
    Artifacts = maps:get(<<"artifacts">>,M),
    lists:foreach(fun(A) -> check_file(filename:join(Dir,path(maps:get(<<"name">>,A))),A) end, Artifacts),
    check_manual(Dir,maps:get(<<"manual">>,M)),
    Compatible = [A || A <- Artifacts, compatible(M,A,Runtime)],
    require(Compatible =/= [], incompatible_runtime),
    {ok, #{release_id=>maps:get(release_id,E), manifest=>M,
           artifacts=>Compatible, envelope=>E}}
end).

export(Input) -> guarded(fun() ->
    E = envelope(Input), {ok,canonical(json(E))}
end).

import(Bin) when is_binary(Bin), byte_size(Bin) =< ?MAX_MANIFEST ->
    guarded(fun() ->
        %% Duplicate JSON keys are rejected, not silently normalized.
        Decoded = decoded_json(jsx:decode(Bin,[{labels,binary},{return_maps,false}])),
        {ok,envelope(Decoded)}
    end);
import(_) -> {error,manifest_too_large_or_invalid}.

envelope(Input) ->
    E0 = fields(Input,[schema,release_id,manifest,signatures]),
    require(maps:get(<<"schema">>,E0) =:= ?ENVELOPE, unsupported_package_schema),
    M = manifest(maps:get(<<"manifest">>,E0)),
    Id = hash(maps:get(<<"release_id">>,E0)),
    require(Id =:= hex(crypto:hash(sha256,canonical(M))), digest_mismatch),
    Signatures = maps:get(<<"signatures">>,E0),
    require(is_list(Signatures) andalso length(Signatures) =< 8, invalid_signatures),
    Ss = [begin
        S = fields(S0,[key_id,algorithm,signature]),
        text(maps:get(<<"key_id">>,S),200),
        require(maps:get(<<"algorithm">>,S) =:= <<"Ed25519">>,unsupported_signature_algorithm),
        text(maps:get(<<"signature">>,S),128), S
    end || S0 <- Signatures],
    #{schema=>?ENVELOPE,release_id=>Id,manifest=>M,signatures=>Ss}.

manifest(Input) ->
    M = fields(Input,[schema,version,source,publisher,parents,artifacts,build,compatibility,manual]),
    require(maps:get(<<"schema">>,M) =:= ?SCHEMA, unsupported_manifest_schema),
    text(maps:get(<<"version">>,M),200),
    Source = fields(maps:get(<<"source">>,M),[repository,commit,base_commit,patch_sha256,lock_sha256]),
    text(maps:get(<<"repository">>,Source),2048),
    commit(maps:get(<<"commit">>,Source)), commit(maps:get(<<"base_commit">>,Source)),
    hash(maps:get(<<"patch_sha256">>,Source)), hash(maps:get(<<"lock_sha256">>,Source)),
    Publisher = fields(maps:get(<<"publisher">>,M),[key_id]),
    text(maps:get(<<"key_id">>,Publisher),200),
    Parents = maps:get(<<"parents">>,M),
    require(is_list(Parents) andalso length(Parents) =< 16,invalid_parents),
    lists:foreach(fun hash/1,Parents),
    A0 = maps:get(<<"artifacts">>,M),
    require(is_list(A0) andalso A0 =/= [] andalso length(A0) =< 32,invalid_artifacts),
    Artifacts = [artifact(A) || A <- A0],
    Names = [maps:get(<<"name">>,A) || A <- Artifacts],
    require(length(Names) =:= length(lists:usort(Names)),duplicate_artifact_name),
    Build = build(maps:get(<<"build">>,M)),
    Compatibility = fields(maps:get(<<"compatibility">>,M),[data_schema_min,data_schema_max,config_schema]),
    Min = nat(maps:get(<<"data_schema_min">>,Compatibility)),
    Max = nat(maps:get(<<"data_schema_max">>,Compatibility)),
    require(Max >= Min,invalid_schema_range), nat(maps:get(<<"config_schema">>,Compatibility)),
    Manual = fields(maps:get(<<"manual">>,M),[uri,sha256]),
    text(maps:get(<<"uri">>,Manual),2048), hash(maps:get(<<"sha256">>,Manual)),
    Result = M#{<<"source">>=>Source,<<"publisher">>=>Publisher,<<"artifacts">>=>Artifacts,
                 <<"build">>=>Build,<<"compatibility">>=>Compatibility,<<"manual">>=>Manual},
    require(byte_size(canonical(Result)) =< ?MAX_MANIFEST,manifest_too_large), Result.

artifact(Input) ->
    A = fields(Input,[name,format,size,sha256,uri,os,arch,otp,nif_abi]),
    Name = text(maps:get(<<"name">>,A),255),
    require(Name =/= <<"release.json">> andalso safe_basename(Name), unsafe_artifact_name),
    require(lists:member(maps:get(<<"format">>,A),[<<"otp_tar">>,<<"tar.gz">>,<<"deb">>,<<"arch">>]),
            unsupported_artifact_format),
    nat(maps:get(<<"size">>,A)), hash(maps:get(<<"sha256">>,A)),
    lists:foreach(fun(K)->text(maps:get(K,A),2048) end,
                  [<<"uri">>,<<"os">>,<<"arch">>,<<"otp">>,<<"nif_abi">>]), A.

build(Input) ->
    B = fields(Input,[builder,recipe_sha256,toolchain,checks]),
    text(maps:get(<<"builder">>,B),200), hash(maps:get(<<"recipe_sha256">>,B)),
    Toolchain = json(maps:get(<<"toolchain">>,B)),
    require(is_map(Toolchain) andalso map_size(Toolchain) > 0 andalso map_size(Toolchain) =< 32,
            invalid_toolchain),
    maps:foreach(fun(K,V)->text(K,100),text(V,500) end,Toolchain),
    Cs = maps:get(<<"checks">>,B),
    require(is_list(Cs) andalso Cs =/= [] andalso length(Cs) =< 64,invalid_checks),
    Checks = [begin
        C=fields(C0,[name,status,evidence_sha256]), text(maps:get(<<"name">>,C),100),
        require(maps:get(<<"status">>,C) =:= <<"passed">>, checks_not_passed),
        hash(maps:get(<<"evidence_sha256">>,C)), C
    end || C0 <- Cs],
    Names=[maps:get(<<"name">>,C)||C<-Checks],
    require(length(Names)=:=length(lists:usort(Names)),duplicate_check),
    require(lists:member(<<"compile">>,Names) andalso lists:member(<<"eunit">>,Names),missing_required_checks),
    B#{<<"toolchain">>=>Toolchain,<<"checks">>=>Checks}.

check_runtime(M,A,R) ->
    lists:foreach(fun(K)->
        require(maps:get(atom_to_binary(K,utf8),A) =:= maps:get(K,R,undefined), incompatible_runtime)
    end,[os,arch,otp,nif_abi]),
    C=maps:get(<<"compatibility">>,M), D=maps:get(data_schema,R,undefined),
    require(is_integer(D) andalso D>=maps:get(<<"data_schema_min">>,C) andalso
            D=<maps:get(<<"data_schema_max">>,C), incompatible_data_schema),
    require(maps:get(config_schema,R,undefined)=:=maps:get(<<"config_schema">>,C), incompatible_config_schema).
compatible(M,A,R) -> try check_runtime(M,A,R),true catch _:_ -> false end.

check_file(Path,A) ->
    {ok,#file_info{type=regular,size=Size}}=file:read_link_info(Path),
    require(Size=:=maps:get(<<"size">>,A),artifact_size_mismatch),
    {ok,#{sha256:=Hash,size:=Size}}=unwrap(digest_file(Path)),
    require(Hash=:=maps:get(<<"sha256">>,A),artifact_digest_mismatch).

check_manual(Dir,#{<<"uri">>:=<<"local:",Name/binary>>,<<"sha256">>:=Expected}) ->
    require(safe_basename(Name),unsafe_manual_name),
    {ok,#{sha256:=Hash}}=unwrap(digest_file(filename:join(Dir,path(Name)))),
    require(Hash=:=Expected,manual_digest_mismatch);
check_manual(Dir,#{<<"sha256">>:=Expected}) ->
    %% Delivery includes an offline copy even when the signed URI is IPFS.
    File=filename:join(Dir,"release-manual.txt"),
    case file:read_link_info(File) of
        {error,enoent}->ok;
        {ok,#file_info{type=regular}}->
            {ok,#{sha256:=Hash}}=unwrap(digest_file(File)),require(Hash=:=Expected,manual_digest_mismatch);
        _->fail(unsafe_manual_file)
    end.

digest_file(Path) -> guarded(fun() ->
    {ok,#file_info{type=regular}}=file:read_link_info(Path),
    {ok,Io}=file:open(Path,[read,binary,raw]),
    try {Hash,Size}=hash_stream(Io,crypto:hash_init(sha256),0),
        {ok,#{sha256=>hex(Hash),size=>Size}}
    after file:close(Io) end
end).

%% Caller must obtain public-package publication authority first. Reads are
%% streamed through the shared local validating Kubo client, never a gateway.
publish_file(Path) -> guarded(fun() ->
    {ok,#{sha256:=Hash,size:=Size}}=unwrap(digest_file(Path)),
    CID=ipfs_cid(damage_ipfs:add({file,path(Path)})),
    require(damage_ipfs:valid_cid(CID)=:=true,invalid_ipfs_cid),
    {ok,Hash}=damage_ipfs:sha256(CID,[{max_bytes,Size},{timeout,600000}]),
    {ok,#{sha256:=Hash,size:=Size}}=unwrap(digest_file(Path)),
    case damage_ipfs:pin_async(CID) of
        ok->ok;{ok,_}->ok;_ -> fail(ipfs_pin_registration_failed)
    end,
    {ok,CID}
end).
ipfs_cid({ok,V})->ipfs_cid(V);
ipfs_cid([V])->ipfs_cid(V);
ipfs_cid(#{hash:=V})->ipfs_cid(V);
ipfs_cid(#{<<"Hash">>:=V})->ipfs_cid(V);
ipfs_cid(#{<<"hash">>:=V})->ipfs_cid(V);
ipfs_cid(B) when is_binary(B),byte_size(B)>0->B;
ipfs_cid(L) when is_list(L),L=/=[]->unicode:characters_to_binary(string:trim(L));
ipfs_cid(_)->fail(ipfs_publish_failed).
hash_stream(Io,C,N) -> case file:read(Io,1048576) of
    {ok,B}->hash_stream(Io,crypto:hash_update(C,B),N+byte_size(B));
    eof->{crypto:hash_final(C),N}; _->fail(artifact_read_failed)
end.

sign_bytes(E,KeyId) -> canonical(#{<<"domain">>=><<"ecai-release-signature/v1">>,
    <<"schema">>=>?ENVELOPE,<<"release_id">>=>maps:get(release_id,E),<<"key_id">>=>KeyId}).

fields(Input,Allowed) ->
    M=json(Input), require(is_map(M),invalid_map),
    Keys=lists:sort([atom_to_binary(K,utf8)||K<-Allowed]),
    require(lists:sort(maps:keys(M))=:=Keys,unexpected_or_missing_field), M.
json(M) when is_map(M) ->
    lists:foldl(fun({K,V},Acc)->
        Key=case K of A when is_atom(A)->atom_to_binary(A,utf8); B when is_binary(B)->B;
                      _->fail(invalid_key) end,
        require(not maps:is_key(Key,Acc),duplicate_key),Acc#{Key=>json(V)}
    end,#{},maps:to_list(M));
json(L) when is_list(L) -> [json(V)||V<-L];
json(B) when is_binary(B) -> text(B,?MAX_MANIFEST);
json(I) when is_integer(I) -> I;
json(true)->true; json(false)->false;
json(_)->fail(invalid_json_value).

decoded_json([{}])->#{};
decoded_json([{_,_}|_]=Pairs)->lists:foldl(fun({K,V},Acc)->
    require(is_binary(K) andalso not maps:is_key(K,Acc),duplicate_key),
    Acc#{K=>decoded_json(V)}
end,#{},Pairs);
decoded_json(L) when is_list(L)->[decoded_json(V)||V<-L];
decoded_json(V)->V.

canonical(M) when is_map(M) ->
    iolist_to_binary([${,lists:join($,,[[jsx:encode(K),$:,canonical(V)]||{K,V}<-lists:sort(maps:to_list(M))]),$}]);
canonical(L) when is_list(L) -> iolist_to_binary([$[,lists:join($,,[canonical(V)||V<-L]),$]]);
canonical(B) when is_binary(B); is_integer(B); B=:=true; B=:=false -> jsx:encode(B).

safe_basename(B) -> B=/=<<".">> andalso B=/=<<"..">> andalso
    re:run(B,<<"^[A-Za-z0-9][A-Za-z0-9._+-]*$">>,[{capture,none}])=:=match.
text(B,Max) when is_binary(B),byte_size(B)>0,byte_size(B)=<Max ->
    require(unicode:characters_to_binary(B,utf8,utf8)=:=B,invalid_utf8),
    require(binary:match(B,<<0>>)=:=nomatch,invalid_text),B;
text(_,_)->fail(invalid_text).
nat(I) when is_integer(I),I>=0,I=<9223372036854775807 -> I;
nat(_)->fail(invalid_integer).
hash(B) when is_binary(B),byte_size(B)=:=64 ->
    require(re:run(B,<<"^[0-9a-f]{64}$">>,[{capture,none}])=:=match,invalid_hash), B;
hash(_)->fail(invalid_hash).
commit(B) when is_binary(B),byte_size(B)=:=40;is_binary(B),byte_size(B)=:=64 ->
    require(re:run(B,<<"^[0-9a-f]+$">>,[{capture,none}])=:=match,invalid_commit),B;
commit(_)->fail(invalid_commit).
hex(B)->string:lowercase(binary:encode_hex(B)).
path(B) when is_binary(B)->binary_to_list(B); path(L) when is_list(L)->L.
unwrap({ok,_}=R)->R; unwrap({error,R})->fail(R).
require(true,_)->ok; require(false,R)->fail(R).
fail(R)->throw({release_package,R}).
guarded(F)->try F() catch throw:{release_package,R}->{error,R}; error:{badkey,_}->{error,incomplete_package};
    error:{badmatch,{error,R}}->{error,R}; _:_->{error,invalid_package} end.

%% Example only: replace every digest and evidence entry with measured values.
example() ->
    H=hex(crypto:hash(sha256,<<"example">>)),
    #{schema=>?SCHEMA,version=><<"0.1.0">>,
      source=>#{repository=><<"https://example.invalid/repo.git">>,commit=>binary:part(H,0,40),
                base_commit=>binary:part(H,0,40),patch_sha256=>H,lock_sha256=>H},
      publisher=>#{key_id=><<"owner-release-key">>},parents=>[],
      artifacts=>[#{name=><<"damage.tar.gz">>,format=><<"otp_tar">>,size=>0,sha256=>H,
                    uri=><<"local:damage.tar.gz">>,os=><<"linux">>,arch=><<"x86_64">>,
                    otp=><<"28">>,nif_abi=><<"2.17">>}],
      build=>#{builder=><<"owner-builder">>,recipe_sha256=>H,toolchain=>#{otp=><<"28">>},
               checks=>[#{name=>N,status=><<"passed">>,evidence_sha256=>H}||N<-[<<"compile">>,<<"eunit">>]]},
      compatibility=>#{data_schema_min=>1,data_schema_max=>1,config_schema=>1},
      manual=>#{uri=><<"local:release-manual.md">>,sha256=>H}}.
