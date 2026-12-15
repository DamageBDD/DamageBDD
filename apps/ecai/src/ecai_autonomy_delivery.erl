%% Glue from strict build evidence to immutable packages and the external
%% maintenance spool. Keys and delivery paths come from owner configuration.
-module(ecai_autonomy_delivery).
-include_lib("kernel/include/file.hrl").
-export([prepare/3, submit/3, result/2, context/4, revoke_external/2, revocation_status/1, reconcile_anchors/0]).
-ifdef(TEST).
-export([anchor_with/4,reconcile_anchors_with/1]).
-endif.

revocation_status(Id) ->
    C=application:get_env(ecai,autonomy_delivery,#{}),
    case maps:get(enabled,C,false) of
        false->not_configured;
        true->try erm_maintenance_agent:revocation_result(Id,maps:get(outbox,C),
                                                         maps:get(request_key_file,C))
              catch _:_->{error,executor_unavailable} end
    end.

%% A negative-only marker closes admission to already queued external requests.
%% It never grants authority or changes the root-owned executor configuration.
revoke_external(Id,Revision) ->
    C=application:get_env(ecai,autonomy_delivery,#{}),
    case maps:get(enabled,C,false) of
        false->ok;
        true->try erm_maintenance_agent:revoke(Id,Revision,maps:get(request_key_file,C),
                                               maps:get(inbox,C))
              catch _:_->{error,external_revocation_pending} end
    end.

prepare(Build,G,W) -> guarded(fun() ->
    case maps:get(seal_release,maps:get(actions,G),false) of
        false -> {ok,#{publication_only=>true,commit=>maps:get(commit,Build)}};
        true -> prepare_package(Build,G,W)
    end
end).

prepare_package(Build,G,W) ->
    C=config(),
    RepoCtx=#{repo_root=>maps:get(repo_root,maps:get(scope,G))},
    permit(check,G,seal_release,context(G,W,<<"package-preflight">>,RepoCtx)),
    Source=maps:get(artifact_path,Build),
    {ok,Digest}=unwrap(ecai_release_package:digest_file(Source)),
    require(maps:get(sha256,Digest)=:=maps:get(artifact_sha256,Build),artifact_changed),
    Platform=maps:get(platform,Build),
    Name=maps:get(artifact_name,C,<<"damage.tar.gz">>),
    Manual=iolist_to_binary(io_lib:format(
        "ECAI release ~ts\nBase: ~ts\nPatch: ~ts\nWorkflow: ~ts\n"
        "Build checks: ~tp\nCompatibility: ~tp\n",
        [maps:get(commit,Build),maps:get(base_commit,Build),maps:get(patch_sha256,Build),
         W,maps:get(checks,Build),maps:get(compatibility,maps:get(deployment,G))])),
    ManualHash=hash(Manual),
    {ArtifactURI,ManualURI}=publication_uris(Source,Manual,G,W,C),
    Artifact=maps:merge(Platform,#{name=>Name,format=><<"otp_tar">>,size=>maps:get(size,Digest),
        sha256=>maps:get(sha256,Digest),uri=>ArtifactURI}),
    Manifest=#{schema=><<"ecai-release-manifest/v1">>,version=>maps:get(commit,Build),
        source=>#{repository=>maps:get(remote_url,maps:get(scope,G)),commit=>maps:get(commit,Build),
            base_commit=>maps:get(base_commit,Build),patch_sha256=>maps:get(patch_sha256,Build),
            lock_sha256=>maps:get(lock_sha256,Build)},
        publisher=>#{key_id=>maps:get(signing_key_id,C)},
        parents=>maps:get(parents,maps:get(deployment,G),[]),artifacts=>[Artifact],
        build=>#{builder=>maps:get(builder,Build),recipe_sha256=>maps:get(recipe_sha256,Build),
            toolchain=>maps:get(toolchain,Build),checks=>[
                maps:with([name,status,evidence_sha256],Check) || Check<-maps:get(checks,Build)]},
        compatibility=>maps:get(compatibility,maps:get(deployment,G)),
        manual=>#{uri=>ManualURI,sha256=>ManualHash}},
    {ok,Unsigned}=unwrap(ecai_release_package:create(Manifest)),
    Id=maps:get(release_id,Unsigned),
    Ctx=context(G,W,<<"package">>,RepoCtx#{release_id=>Id,commit=>maps:get(commit,Build)}),
    permit(reserve,G,seal_release,Ctx),
    event(W,#{type=>package_seal_intent,release_id=>Id,commit=>maps:get(commit,Build),
              grant_id=>maps:get(id,G),grant_revision=>maps:get(revision,G)}),
    %% The signing seed is outside the build environment and source repository.
    {ok,Seed}=private_key(maps:get(signing_key_file,C),32,32),
    {ok,Envelope}=unwrap(ecai_release_package:sign(Unsigned,maps:get(signing_key_id,C),Seed)),
    {ok,JSON}=unwrap(ecai_release_package:export(Envelope)),
    Dir=filename:join(path(maps:get(incoming_root,C)),binary_to_list(Id)),
    ok=filelib:ensure_dir(filename:join(Dir,"release.json")),
    ok=file:change_mode(Dir,8#750),
    freeze_copy(Source,filename:join(Dir,path(Name)),Digest),
    freeze(filename:join(Dir,"release-manual.txt"),Manual),
    freeze(filename:join(Dir,"release.json"),JSON),
    event(W,#{type=>package_sealed,release_id=>Id,artifact_sha256=>maps:get(sha256,Digest)}),
    {ok,#{release_id=>Id,envelope=>Envelope,directory=>unicode:characters_to_binary(Dir),
          artifact_name=>Name,commit=>maps:get(commit,Build)}}.

publication_uris(Source,Manual,G,W,C) ->
    Name=maps:get(artifact_name,C,<<"damage.tar.gz">>),
    case maps:get(mint_release,maps:get(actions,G),false) of
        false -> {<<"local:",Name/binary>>,<<"local:release-manual.txt">>};
        true ->
            require(maps:get(publish_public,maps:get(nft,G,#{}),false),public_publication_not_granted),
            Ctx=context(G,W,<<"publish-bytes">>,#{artifact_sha256=>element_hash(Source)}),
            permit(reserve,G,publish_package,Ctx),
            event(W,#{type=>ipfs_publication_intent,artifact_sha256=>element_hash(Source)}),
            ManualFile=filename:join(path(maps:get(incoming_root,C)),binary_to_list(W)++"-manual.txt"),
            ok=filelib:ensure_dir(ManualFile),freeze(ManualFile,Manual),
            {ok,ArtifactCID}=unwrap(ecai_release_package:publish_file(Source)),
            {ok,ManualCID}=unwrap(ecai_release_package:publish_file(ManualFile)),
            {<<"ipfs://",ArtifactCID/binary>>,<<"ipfs://",ManualCID/binary>>}
    end.

element_hash(Path) -> {ok,D}=unwrap(ecai_release_package:digest_file(Path)),maps:get(sha256,D).

submit(#{publication_only:=true}=P,_G,_W) -> {ok,publication_only,P};
submit(P,G,W) -> guarded(fun() ->
    C=config(),
    %% NFT anchoring has its own persistent state and authorization. A package
    %% remains usable locally when the owner permits pending chain publication.
    Anchor=anchor(P,G,W),
    Actions=maps:get(actions,G),
    case maps:get(activate_release,Actions,false) of
        false -> {ok,publication_only,#{release_id=>maps:get(release_id,P),anchor=>Anchor}};
        true ->
            D=maps:get(deployment,G),
            require(maps:get(allow_anchor_pending,D,false) orelse anchor_complete(Anchor),
                    nft_anchor_pending),
            %% Even a first install requires a pre-authorized rollback action;
            %% the executor refuses to replace a node without a healthy baseline.
            require(maps:get(rollback,Actions,false),rollback_not_granted),
            Id=maps:get(release_id,P),
            RequestId=hash(<<W/binary,0,Id/binary,0,"activate">>),
            Ctx=context(G,W,RequestId,#{release_root=>maps:get(release_root,maps:get(scope,G)),
                                      release_id=>Id,commit=>maps:get(commit,P)}),
            permit(reserve,G,activate_release,Ctx),
            permit(check,G,rollback,context(G,W,<<"rollback">>,
                #{release_root=>maps:get(release_root,maps:get(scope,G))})),
            Request=#{action=>deploy,request_id=>RequestId,workflow_id=>W,
                grant_id=>maps:get(id,G),grant_revision=>maps:get(revision,G),
                package_id=>Id,artifact_name=>maps:get(artifact_name,P)},
            event(W,#{type=>activation_submit_intent,request=>Request}),
            permit(check,G,activate_release,Ctx),
            {ok,RequestId}=unwrap(erm_maintenance_agent:submit(Request,
                maps:get(request_key_file,C),maps:get(inbox,C))),
            {ok,Request#{outbox=>maps:get(outbox,C),request_key_file=>maps:get(request_key_file,C)}}
    end
end).

result(Request,_G) ->
    %% The authenticated receipt can still be collected after revocation.
    erm_maintenance_agent:result(maps:get(request_id,Request),maps:get(outbox,Request),
                                maps:get(request_key_file,Request)).

anchor(P,G,W) ->
    case maps:get(mint_release,maps:get(actions,G),false) of
        false -> #{status=>not_requested};
        true ->
            case anchor_with(P,G,W,anchor_adapters()) of
                {ok,Anchor}->Anchor;
                {error,Why}->throw(Why)
            end
    end.

%% Publication intent exists even when Kubo fails before the NFT service has
%% created its own chain record. This outbox is independent of deployment state.
reconcile_anchors() -> reconcile_anchors_with(anchor_adapters()).

anchor_with(P,G,W,A) -> anchor_store(A,fun(File,Data) ->
    Release=maps:get(release_id,P),GrantId=maps:get(id,G),Rev=maps:get(revision,G),
    Scope=maps:get(nft,maps:get(scope,G)),
    Operation=ecai_release_nft:operation_id(Scope#{release_id=>Release}),
    Id=hash(term_to_binary([GrantId,Rev,W,Release],[deterministic])),
    Binding=#{id=>Id,release_id=>Release,envelope=>maps:get(envelope,P),
        directory=>maps:get(directory,P),grant_id=>GrantId,grant_revision=>Rev,
        workflow_id=>W,operation_id=>Operation},
    Records=maps:get(intents,Data),
    {Intent,Data1}=case maps:find(Id,Records) of
        error ->
            New=Binding#{status=>pending},
            anchor_event(New,#{type=>nft_anchor_intent},A),
            {New,save_anchor(File,Data,New)};
        {ok,Existing} ->
            require(maps:with(maps:keys(Binding),Existing)=:=Binding,anchor_intent_binding_conflict),
            {Existing,Data}
    end,
    {Anchor,_}=attempt_anchor(Intent,File,Data1,A),{ok,Anchor}
end).

reconcile_anchors_with(A) -> anchor_store(A,fun(File,Data) ->
    Pending=lists:sort([Id||{Id,I}<-maps:to_list(maps:get(intents,Data)),
                              maps:get(status,I)=/=confirmed]),
    case Pending of
        []->{ok,#{checked=>0,pending=>0}};
        _ ->
            Start=maps:get(cursor,Data,0) rem length(Pending),
            Rotated=lists:nthtail(Start,Pending)++lists:sublist(Pending,Start),
            Selected=lists:sublist(Rotated,16),
            Final=lists:foldl(fun(Id,D) ->
                I=maps:get(Id,maps:get(intents,D)),
                {_,Next}=attempt_anchor(I,File,D,A),Next
            end,Data,Selected),
            ok=anchor_write(File,Final#{cursor=>Start+length(Selected)}),
            {ok,#{checked=>length(Selected),pending=>length([ok||I<-maps:values(maps:get(intents,Final)),
                                                               maps:get(status,I)=/=confirmed])}}
    end
end).

attempt_anchor(I,File,Data,A) ->
    %% Exact revision matters: a replacement grant cannot silently widen an
    %% old workflow's public disclosure or chain binding.
    Grant=try (maps:get(get_grant,A))(maps:get(grant_id,I)) catch _:_->{error,unavailable} end,
    CanPublish=maps:get(status,I)=/=confirmed andalso case Grant of
        {ok,G} -> maps:get(revision,G,undefined)=:=maps:get(grant_revision,I) andalso
            current_anchor_authority(I,G,A);
        _->false
    end,
    Reply=case {CanPublish,Grant} of
        {true,{ok,G1}} ->
            anchor_event(I,#{type=>nft_anchor_attempt},A),
            %% anchor_package repeats its own durable policy reservation and
            %% journal checks before disclosure; chain publication pins tx bytes.
            try (maps:get(anchor_package,A))(maps:get(envelope,I),maps:get(directory,I),G1,
                                             maps:get(workflow_id,I))
            catch _:_->{error,anchor_service_unavailable} end;
        _ ->
            %% reconcile/1 only reads the chain. It never prepares/broadcasts
            %% transactions or sends manifest bytes, including after revocation.
            try (maps:get(reconcile,A))(maps:get(operation_id,I))
            catch _:_->{error,anchor_read_unavailable} end
    end,
    Anchor=anchor_reply(Reply,I),
    Status=case maps:get(status,Anchor) of confirmed->confirmed;_->pending end,
    Updated=I#{status=>Status,anchor=>Anchor},
    case maps:get(anchor,I,undefined)=:=Anchor of
        true->ok;
        false->anchor_event(I,#{type=>nft_anchor_observed,status=>maps:get(status,Anchor),
                               reason=>maps:get(reason,Anchor,none)},A)
    end,
    {Anchor,save_anchor(File,Data,Updated)}.

current_anchor_authority(I,G,A) ->
    Ctx=#{node=>atom_to_binary(node(),utf8),workflow_id=>maps:get(workflow_id,I),
        incident_id=>maps:get(release_id,I),
        action_id=><<"publish-manifest:",(maps:get(release_id,I))/binary>>,
        release_id=>maps:get(release_id,I)},
    try (maps:get(check,A))(maps:get(id,G),maps:get(revision,G),publish_package,Ctx) of
        {ok,_}->true;_->false
    catch _:_ ->false end.

anchor_reply({ok,Anchor},I) when is_map(Anchor) -> checked_anchor(Anchor,I);
anchor_reply({pending,Anchor},I) when is_map(Anchor) -> checked_anchor(Anchor,I);
anchor_reply({error,R},_I) -> #{status=>pending,reason=>safe_reason(R)};
anchor_reply(_,_I) -> #{status=>pending,reason=>invalid_anchor_response}.
checked_anchor(Anchor,I) ->
    require(maps:get(operation_id,Anchor,undefined)=:=maps:get(operation_id,I) andalso
            maps:get(release_id,Anchor,undefined)=:=maps:get(release_id,I),anchor_receipt_binding_conflict),
    require(lists:member(maps:get(status,Anchor,undefined),
        [prepared,submitted,awaiting_confirmations,reconcile_required,confirmed]),invalid_anchor_status),
    Anchor.

anchor_event(I,E,A) ->
    Event=E#{release_id=>maps:get(release_id,I),operation_id=>maps:get(operation_id,I),
        grant_id=>maps:get(grant_id,I),grant_revision=>maps:get(grant_revision,I)},
    case (maps:get(journal,A))(maps:get(workflow_id,I),Event) of
        {ok,_}->ok;_->throw(journal_unavailable)
    end.
save_anchor(File,Data,I) ->
    Next=Data#{intents=>(maps:get(intents,Data))#{maps:get(id,I)=>I}},
    ok=anchor_write(File,Next),Next.
anchor_write(File,Data) ->
    case ecai_autonomy_store:write(File,Data) of ok->ok;_->throw(anchor_intent_store_unavailable) end.
anchor_store(A,Fun) -> guarded(fun() ->
    Lock={{?MODULE,anchor_intents},self()},
    case global:set_lock(Lock,[node()],0) of
        false->{error,anchor_reconciliation_busy};
        true->try
            {ok,Root}=unwrap((maps:get(state_root,A))()),
            File=filename:join(Root,"delivery-anchor-intents.state"),
            {ok,Data}=unwrap(ecai_autonomy_store:read(File,#{schema=>1,intents=>#{},cursor=>0})),
            require(maps:get(schema,Data)=:=1 andalso is_map(maps:get(intents,Data)),invalid_anchor_intent_store),
            Fun(File,Data)
        after global:del_lock(Lock,[node()]) end
    end
end).
anchor_adapters() ->
    #{state_root=>fun()->ecai_autonomy_store:root(#{}) end,
      get_grant=>fun ecai_autonomy_policy:get/1,check=>fun ecai_autonomy_policy:check/4,
      journal=>fun ecai_workflow_journal:append/2,
      anchor_package=>fun ecai_release_nft:anchor_package/4,
      reconcile=>fun ecai_release_nft:reconcile/1}.

anchor_complete(#{status:=not_requested}) -> true;
anchor_complete(#{status:=confirmed}) -> true;
anchor_complete(_) -> false.

context(_G,W,ActionId,Extra) ->
    maps:merge(#{node=>atom_to_binary(node(),utf8),workflow_id=>W,
                 incident_id=>W,action_id=><<W/binary,":",ActionId/binary>>},Extra).
config() -> C=application:get_env(ecai,autonomy_delivery,#{}),
    require(maps:get(enabled,C,false),delivery_not_configured), C.
permit(Mode,G,A,Ctx) ->
    case apply(ecai_autonomy_policy,Mode,[maps:get(id,G),maps:get(revision,G),A,Ctx]) of
        {ok,_}->ok; {error,R}->throw(R)
    end.
event(W,E) -> case ecai_workflow_journal:append(W,E) of {ok,_}->ok; _->throw(journal_unavailable) end.
private_key(File,Min,Max) -> case file:read_link_info(File) of
    {ok,#file_info{type=regular,mode=M,size=S}} when M band 8#077=:=0,S>=Min,S=<Max -> file:read_file(File);
    _ -> throw(private_signing_key_required)
end.
freeze_copy(Source,Dest,Digest) ->
    case file:read_link_info(Dest) of
        {error,enoent} ->
            {ok,_}=file:copy(Source,Dest), ok=file:change_mode(Dest,8#640),
            {ok,Io}=file:open(Dest,[read,write,binary,raw]),ok=file:sync(Io),ok=file:close(Io);
        {ok,#file_info{type=regular}} -> ok;
        _ -> throw(unsafe_package_file)
    end,
    {ok,Digest}=unwrap(ecai_release_package:digest_file(Dest)),ok.
freeze(Path,Bytes) ->
    case file:read_link_info(Path) of
        {error,enoent} ->
            {ok,Io}=file:open(Path,[write,binary,raw,exclusive]),
            try ok=file:write(Io,Bytes),ok=file:sync(Io),ok=file:change_mode(Path,8#640)
            after file:close(Io) end;
        {ok,#file_info{type=regular}} -> {ok,Bytes}=file:read_file(Path),ok;
        _ -> throw(unsafe_package_file)
    end.
hash(B)->string:lowercase(binary:encode_hex(crypto:hash(sha256,B))).
path(B) when is_binary(B)->binary_to_list(B); path(L) when is_list(L)->L.
safe_reason(A) when is_atom(A);is_binary(A)->A;safe_reason(_)->anchor_failed.
require(true,_)->ok;require(false,R)->throw(R).
unwrap({ok,_}=R)->R;unwrap({error,R})->throw(R).
guarded(F)->try F() catch throw:R->{error,R};error:{badkey,K}->{error,{missing_configuration,K}};
    _:_->{error,delivery_failed} end.
