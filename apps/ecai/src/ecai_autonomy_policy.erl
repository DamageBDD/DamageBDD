%% Standing owner authority. This process and its state directory belong to the
%% trusted maintenance identity, never the candidate build identity. Possession
%% of an ERM actor string is NOT authorization: grant changes need a local secret
%% capability supplied outside the repository (32 random bytes minimum).
-module(ecai_autonomy_policy).
-behaviour(gen_server).
-export([start_link/0, start_link/1, install/2, revoke/2, get/1, active/0,
    status/0, check/4, reserve/4, protected_paths/0, validate/1,
    owner_authorized/1, update_limits/4, install_if_revision/3, revoke_if_revision/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3,
         format_status/1]).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).
install(Grant, OwnerProof) -> gen_server:call(?MODULE, {install, Grant, OwnerProof}, 30000).
revoke(Id, OwnerProof) -> gen_server:call(?MODULE, {revoke, Id, OwnerProof}, 30000).
owner_authorized(OwnerProof) -> gen_server:call(?MODULE, {owner_authorized, OwnerProof}, 30000).
update_limits(Id, ExpectedRevision, Patch, OwnerProof) ->
    gen_server:call(?MODULE, {update_limits, Id, ExpectedRevision, Patch, OwnerProof}, 30000).
install_if_revision(Grant, ExpectedRevision, OwnerProof) ->
    gen_server:call(?MODULE, {install_if_revision, Grant, ExpectedRevision, OwnerProof}, 30000).
revoke_if_revision(Id, ExpectedRevision, OwnerProof) ->
    gen_server:call(?MODULE, {revoke_if_revision, Id, ExpectedRevision, OwnerProof}, 30000).
get(Id) -> gen_server:call(?MODULE, {get, Id}).
active() -> gen_server:call(?MODULE, active).
status() -> gen_server:call(?MODULE, status).
check(Id, Revision, Action, Context) ->
    gen_server:call(?MODULE, {check, Id, Revision, Action, Context}, 30000).
reserve(Id, Revision, Action, Context) ->
    gen_server:call(?MODULE, {reserve, Id, Revision, Action, Context}, 30000).

init(Opts) ->
    %% Owner capabilities can occur in call arguments. Keep them out of trace,
    %% process inspection and crash formatting even on a failed operator edit.
    process_flag(sensitive,true),
    %% Loading these fixed protocol modules interns their compile-time option
    %% atoms before safe ETF decoding after a cold VM start. No atom or module
    %% name is ever taken from persisted input.
    lists:foreach(fun(M)->code:ensure_loaded(M) end,[ecai_autonomy_controller,
        ecai_inference_recovery,ecai_autonomy_git,ecai_autonomy_builder,
        ecai_autonomy_command,ecai_release_package,ecai_release_nft,
        ecai_autonomy_delivery,ecai_release_ae_chain,erm_maintenance_agent,erm_autonomy]),
    case ecai_autonomy_store:root(Opts) of
        {ok, Root} ->
            File = filename:join(Root, "owner-policy.state"),
            Initial = #{schema => 1, grants => #{}, reservations => #{}, counters => #{}, last_day => 0},
            case ecai_autonomy_store:read(File, Initial) of
                {ok, #{schema := 1, grants := G, reservations := R, counters := C} = Data}
                        when is_map(G), is_map(R), is_map(C) ->
                    case load_owner_token(Opts) of
                        {ok, Token} -> {ok, #{file => File, data => Data, owner_hash => crypto:hash(sha256, Token)}};
                        disabled -> {ok, #{file => File, data => Data, owner_hash => undefined}};
                        Error -> {stop, Error}
                    end;
                {ok, _} -> {stop, invalid_policy_state};
                Error -> {stop, Error}
            end;
        Error -> {stop, Error}
    end.

%% Native operator edits compare the displayed revision inside this serialized
%% authority process. Reading a grant before install/2 alone is not a CAS.
handle_call({owner_authorized, Proof}, _From, S) ->
    Reply=case owner_ok(Proof,S) of true->ok;false->{error,owner_capability_required} end,
    {reply,Reply,S};
handle_call({update_limits, Id, Revision, Patch, Proof}, From, S) ->
    case operator_existing(Id,Revision,Proof,S) of
        {ok,G} ->
            case grant_enabled(G) andalso not audit_pending(Id,maps:get(data,S)) of
                false -> {reply,{error,grant_inactive},S};
                true ->
                    case valid_limit_patch(Patch) of
                        false -> {reply,{error,invalid_limit_patch},S};
                        true ->
                            Limits=maps:merge(maps:get(limits,G),Patch),
                            case Limits=:=maps:get(limits,G) of
                                true -> {reply,{ok,G},S};
                                false -> handle_call({install,G#{limits=>Limits},Proof},From,S)
                            end
                    end
            end;
        Error -> {reply,Error,S}
    end;
handle_call({install_if_revision, Grant0, Revision, Proof}, From, S) ->
    case owner_ok(Proof,S) of
        false -> {reply,{error,owner_capability_required},S};
        true ->
            case validate(Grant0) of
                {ok,G} ->
                    Id=maps:get(id,G),Data=maps:get(data,S),
                    case installation_revision(Id,Revision,Data) of
                        ok ->
                            case other_active_grant(Id,Data) of
                                true -> {reply,{error,different_active_grant},S};
                                false ->
                                    case unchanged_live_grant(G,Data) of
                                        {ok,Existing} -> {reply,{ok,Existing},S};
                                        false -> handle_call({install,G,Proof},From,S)
                                    end
                            end;
                        Error -> {reply,Error,S}
                    end;
                Error -> {reply,Error,S}
            end
    end;
handle_call({revoke_if_revision, Id, Revision, Proof}, From, S) ->
    case operator_existing(Id,Revision,Proof,S) of
        {ok,#{enabled:=false}=G} ->
            case audit_pending(Id,maps:get(data,S)) of
                false -> {reply,{ok,G},S};
                true -> handle_call({revoke,Id,Proof},From,S)
            end;
        {ok,_} -> handle_call({revoke,Id,Proof},From,S);
        Error -> {reply,Error,S}
    end;
handle_call({install, Grant0, Proof}, _From, S) ->
    case owner_ok(Proof, S) of
        true ->
            case validate(Grant0) of
                {ok, Grant} ->
                    Data = maps:get(data, S),
                    Grants = maps:get(grants, Data),
                    Id = maps:get(id, Grant),
                    Existing = maps:get(Id, Grants, #{}),
                    Revision = maps:get(revision, Existing, 0) + 1,
                    Frozen0 = Grant#{revision => Revision, authorized_at_ms => erlang:system_time(millisecond)},
                    Frozen = Frozen0#{policy_digest => grant_digest(Frozen0)},
                    %% Budgets and reservations deliberately survive a grant revision.
                    persist_grant(install, Frozen, Data#{grants => Grants#{Id => Frozen}}, S);
                Error -> {reply, Error, S}
            end;
        false -> {reply, {error, owner_capability_required}, S}
    end;
handle_call({revoke, Id, Proof}, _From, S) ->
    case owner_ok(Proof, S) of
        true ->
            Data = maps:get(data, S),
            Grants = maps:get(grants, Data),
            case maps:find(Id, Grants) of
                {ok, Grant} ->
                    Updated0 = maps:without([policy_digest,external_revocation,audit_status], Grant#{enabled => false,
                        revision => maps:get(revision, Grant) + 1, revoked_at_ms => erlang:system_time(millisecond)}),
                    Updated = Updated0#{policy_digest => grant_digest(Updated0)},
                    persist_grant(revoke, Updated, Data#{grants => Grants#{Id => Updated}}, S);
                error -> {reply, {error, grant_not_found}, S}
            end;
        false -> {reply, {error, owner_capability_required}, S}
    end;
handle_call({get, Id}, _From, S) ->
    {reply, lookup(Id, maps:get(data, S)), S};
handle_call(active, _From, S) ->
    Grants = maps:values(maps:get(grants, maps:get(data, S))),
    Active = [G || G <- Grants, grant_enabled(G), not audit_pending(maps:get(id,G),maps:get(data,S))],
    Reply = case Active of [G] -> {ok, G}; [] -> {error, no_active_grant}; _ -> {error, ambiguous_active_grants} end,
    {reply, Reply, S};
handle_call(status, _From, S) ->
    Data = maps:get(data, S),
    Grants = [maps:with([id, revision, enabled, owner, policy_digest, expires_at_ms,
        external_revocation,audit_status], G)
        || G <- maps:values(maps:get(grants, Data))],
    {reply, #{grants => Grants, owner_capability_configured => maps:get(owner_hash, S) =/= undefined,
        reservation_count => map_size(maps:get(reservations, Data)),
        budgets => budget_summaries(Data),
        budgets_truncated => map_size(maps:get(grants,Data)) > 100,
        pending_audit => maps:get(pending_audit,Data,#{})}, S};
handle_call({Mode, Id, Revision, Action, Context}, _From, S) when Mode =:= check; Mode =:= reserve ->
    Data = maps:get(data, S),
    case admission(Id, Revision, Action, Context, Data, Mode) of
        {ok, Permit, Updated} when Mode =:= reserve ->
            case Updated =:= Data of
                true -> {reply, {ok, Permit}, S};
                false -> persist_reply(Updated, {ok, Permit}, S)
            end;
        {ok, Permit, _} -> {reply, {ok, Permit#{reserved => false}}, S};
        Error -> {reply, Error, S}
    end;
handle_call(_, _From, S) -> {reply, {error, unsupported_call}, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.
format_status(Status) ->
    maps:map(fun
        (state,_)->redacted;
        (message,_)->redacted;
        (reason,_)->redacted;
        (log,_)->[];
        (_,Value)->Value
    end,Status).

operator_existing(Id,Revision,Proof,S) ->
    case owner_ok(Proof,S) of
        false -> {error,owner_capability_required};
        true ->
            case is_integer(Revision) andalso Revision>0 of
                false -> {error,invalid_expected_revision};
                true ->
                    case lookup(Id,maps:get(data,S)) of
                        {ok,#{revision:=Revision}=G}->{ok,G};
                        {ok,_}->{error,stale_grant_revision};
                        Error->Error
                    end
            end
    end.

installation_revision(Id,Revision,Data) when is_integer(Revision),Revision>=0 ->
    case lookup(Id,Data) of
        {error,grant_not_found} when Revision=:=0 -> ok;
        {ok,#{revision:=Revision}} -> ok;
        _ -> {error,stale_grant_revision}
    end;
installation_revision(_,_,_) -> {error,invalid_expected_revision}.

other_active_grant(Id,Data) ->
    lists:any(fun(G)->maps:get(id,G)=/=Id andalso grant_enabled(G) end,
              maps:values(maps:get(grants,Data))).

unchanged_live_grant(G,Data) ->
    Id=maps:get(id,G),
    case lookup(Id,Data) of
        {ok,Existing} ->
            case grant_enabled(Existing) andalso not audit_pending(Id,Data) of
                true -> case validate(Existing) of {ok,G}->{ok,Existing};_->false end;
                false -> false
            end;
        _ -> false
    end.

valid_limit_patch(Patch) when is_map(Patch),map_size(Patch)>0,map_size(Patch)=<2 ->
    lists:all(fun({K,V})->lists:member(K,[daily_actions,inference_retry_daily]) andalso
        is_integer(V) andalso V>=0 andalso V=<1000000 end,maps:to_list(Patch));
valid_limit_patch(_) -> false.

persist_reply(Data, Reply, S) ->
    case ecai_autonomy_store:write(maps:get(file, S), Data) of
        ok -> {reply, Reply, S#{data => Data}};
        Error -> {stop, {policy_persistence_failed, Error}, {error, policy_persistence_failed}, S}
    end.

%% Grant changes need both the authority snapshot and the independent event
%% log. A crash between them leaves a pending marker that blocks this grant;
%% another authenticated install/revoke resolves it explicitly. An unrecorded
%% grant never becomes usable merely because the service restarted.
persist_grant(Operation, Grant, Data0, S) ->
    Id=maps:get(id,Grant), Workflow= <<"owner-grant:",Id/binary>>,
    Target=revocation_target(Operation,Id,S),
    Event=#{type=>grant_change,operation=>Operation,grant_id=>Id,
        revision=>maps:get(revision,Grant),policy_digest=>maps:get(policy_digest,Grant),
        owner=>maps:get(owner,Grant),enabled=>maps:get(enabled,Grant),
        revoked_external_revision=>case Target of none->0; {_Id,R}->R end},
    case journal(Workflow,Event#{phase=>intent}) of
        {ok,_} ->
            persist_grant_effect(Operation,Grant,Data0,S,Workflow,Event,Target,true);
        _ when Operation=:=revoke ->
            %% Withdrawing authority is fail-safe even when evidence storage is
            %% unavailable. The durable pending marker records the audit gap.
            persist_grant_effect(Operation,Grant,Data0,S,Workflow,Event,Target,false);
        _ -> {reply,{error,grant_journal_unavailable},S}
    end.

persist_grant_effect(Operation,Grant0,Data0,S,Workflow,Event0,Target,Audited) ->
    Id=maps:get(id,Grant0),
    Grant=case Target of
        none -> Grant0;
        {OldId,OldRevision} -> Grant0#{external_revocation=>external_revoke(OldId,OldRevision)}
    end,
    Pending=maps:get(pending_audit,Data0,#{}),
    Grants=maps:get(grants,Data0),
    PendingGrant=Grant#{audit_status=>pending},
    Data=Data0#{grants=>Grants#{Id=>PendingGrant},
        pending_audit=>Pending#{Id=>maps:get(revision,Grant)}},
    Event=maps:merge(Event0,maps:with([external_revocation],Grant)),
    case ecai_autonomy_store:write(maps:get(file,S),Data) of
        ok ->
            Result=case Audited of true->journal(Workflow,Event#{phase=>completed}); false->{error,audit_unavailable} end,
            case Result of
                {ok,_} ->
                    Final=Grant#{audit_status=>completed},
                    persist_reply(Data#{grants=>Grants#{Id=>Final},pending_audit=>maps:remove(Id,Pending)},
                        {ok,Final},S#{data=>Data});
                _ when Operation=:=revoke -> {reply,{ok,PendingGrant},S#{data=>Data}};
                _ -> {reply,{error,grant_audit_incomplete},S#{data=>Data}}
            end;
        Error -> {stop,{policy_persistence_failed,Error},{error,policy_persistence_failed},S}
    end.

revocation_target(Operation,Id,S) ->
    case maps:find(Id,maps:get(grants,maps:get(data,S))) of
        {ok,#{revision:=Revision}=Previous} ->
            case Operation=:=revoke orelse maps:get(enabled,Previous,false) of
                true -> {Id,Revision};
                false -> none
            end;
        error -> none
    end.

external_revoke(Id,Revision) ->
    try ecai_autonomy_delivery:revoke_external(Id,Revision) of
        {ok,submitted} -> submitted;
        ok -> not_configured;
        _ -> pending
    catch _:_ -> pending end.

%% Delivery/audit transport status is operational metadata, not permission.
grant_digest(Grant) -> ecai_autonomy_store:digest(
    maps:without([policy_digest,external_revocation,audit_status],Grant)).

journal(Workflow,Event) ->
    try ecai_workflow_journal:append(Workflow,Event)
    catch _:_ -> {error,journal_unavailable} end.
audit_pending(Id,Data) -> maps:is_key(Id,maps:get(pending_audit,Data,#{})).

lookup(Id, Data) ->
    case maps:find(Id, maps:get(grants, Data)) of {ok, G} -> {ok, G}; error -> {error, grant_not_found} end.

load_owner_token(Opts) ->
    Token = maps:get(owner_token, Opts, application:get_env(ecai, autonomy_owner_token, undefined)),
    case Token of
        B when is_binary(B), byte_size(B) >= 32, byte_size(B) =< 4096 -> {ok, B};
        undefined ->
            case maps:get(owner_token_file, Opts, application:get_env(ecai, autonomy_owner_token_file, undefined)) of
                undefined -> disabled;
                File ->
                    case ecai_autonomy_store:private_file(File) of
                        ok -> case file:read_file(File) of
                            {ok, B} when byte_size(B) >= 32, byte_size(B) =< 4096 -> {ok, B};
                            _ -> {error, invalid_owner_capability_file}
                        end;
                        _ -> {error, unsafe_owner_capability_file}
                    end
            end;
        _ -> {error, invalid_owner_capability}
    end.

owner_ok(Proof, #{owner_hash := Expected}) when is_binary(Proof), is_binary(Expected), byte_size(Proof) =< 4096 ->
    secure_equal(crypto:hash(sha256, Proof), Expected, 0) =:= 0;
owner_ok(_, _) -> false.
secure_equal(<<>>, <<>>, Acc) -> Acc;
secure_equal(<<A, As/binary>>, <<B, Bs/binary>>, Acc) -> secure_equal(As, Bs, Acc bor (A bxor B)).

validate(G) when is_map(G) ->
    try
        true = ecai_autonomy_store:safe(G),
        true = byte_size(ecai_autonomy_store:encode(G)) =< 262144,
        true = identifier(maps:get(id, G)),
        true = identifier(maps:get(owner, G)),
        Enabled = maps:get(enabled, G, false),
        true = is_boolean(Enabled),
        Scope = maps:get(scope, G),
        true = is_map(Scope),
        true = identifier(maps:get(node, Scope)),
        Actions = maps:get(actions, G, #{}),
        true = is_map(Actions),
        true = lists:all(fun({A,V}) -> lists:member(A, actions()) andalso is_boolean(V) end, maps:to_list(Actions)),
        ok = validate_scope(Actions, Scope, G),
        Limits = maps:merge(#{daily_actions => 100, inference_retry_daily => 10,
            inference_retry_per_incident => 1, build_patch_per_incident => 2, repair_per_incident => 2,
            activate_release_per_incident => 1}, maps:get(limits, G, #{})),
        true = lists:all(fun({_K,V}) -> is_integer(V) andalso V >= 0 andalso V =< 100000000000000000000 end,
            maps:to_list(Limits)),
        Expires = maps:get(expires_at_ms, G, 0),
        true = is_integer(Expires) andalso Expires >= 0,
        Paths = maps:get(protected_paths, G, []),
        true = is_list(Paths) andalso lists:all(fun valid_path/1, Paths),
        Recovery = maps:get(recovery, G, #{}),
        ok = validate_recovery(Recovery),
        true = lists:all(fun(Key) -> is_map(maps:get(Key, G, #{})) end, [build, git, deployment, nft]),
        %% Never persist a caller-supplied policy digest, revision or revocation.
        Clean = maps:without([policy_digest, revision, authorized_at_ms, revoked_at_ms,
            external_revocation,audit_status], G),
        {ok, Clean#{enabled => Enabled, actions => Actions, limits => Limits,
            expires_at_ms => Expires, recovery => Recovery,
            protected_paths => lists:usort(protected_paths() ++ Paths)}}
    catch _:_ -> {error, invalid_grant} end;
validate(_) -> {error, invalid_grant}.

actions() -> [inference_retry, inference_drain, build_patch, push_review, promote_ref,
    promote, activate_release, rollback, mint_release, repair, repair_scan, build_release,
    publish_package, seal_release, sync_repository].

validate_scope(Actions, Scope, G) ->
    lists:foreach(fun({Action, true}) ->
        lists:foreach(fun(Key) -> true = identifier(maps:get(Key, Scope)) end, pins(Action)),
        lists:foreach(fun(Key) ->
            case maps:find(Key, Scope) of {ok,P} -> true = absolute_path(P); error -> ok end
        end, [repo_root, release_root]),
        case Action of
            inference_retry ->
                R = maps:get(recovery, G, #{}),
                true = maps:get(accept_duplicate_inference_cost, R, false),
                Nodes = maps:get(provider_nodes, R),
                true = is_list(Nodes) andalso Nodes =/= [] andalso lists:all(fun identifier/1, Nodes);
            inference_drain -> true = maps:get(drain_orphans, maps:get(recovery, G, #{}), false);
            push_review -> true = ref_prefix(maps:get(review_prefix, Scope));
            promote -> true = valid_ref(maps:get(canonical_ref, Scope));
            promote_ref -> true = valid_ref(maps:get(canonical_ref, Scope));
            sync_repository -> true = valid_ref(maps:get(canonical_ref, Scope));
            mint_release ->
                NFT = maps:get(nft, Scope),
                lists:foreach(fun(K) -> true = identifier(maps:get(K, NFT)) end,
                    [network_id, contract_id, recipient, issuer]),
                true = positive(maps:get(max_fee_aettos, maps:get(nft, G))),
                true = positive(maps:get(mint_release_daily_fee_aettos, maps:get(limits, G)));
            publish_package -> true = maps:get(publish_public,maps:get(nft,G,#{}),false);
            _ -> ok
        end;
        ({_, false}) -> ok
    end, maps:to_list(Actions)),
    ok.

validate_recovery(R) when is_map(R) ->
    lists:foreach(fun(K) -> case maps:find(K,R) of {ok,V} -> true=is_boolean(V); error -> ok end end,
        [enabled, drain_orphans, accept_duplicate_inference_cost]),
    lists:foreach(fun({K,Min,Max}) -> case maps:find(K,R) of
        {ok,V} -> true = is_integer(V) andalso V >= Min andalso V =< Max;
        error -> ok
    end end, [{max_per_run,1,100},{max_scan_per_run,1,10000},
        {max_attempts_per_receipt,1,10},{min_retry_age_ms,0,86400000},
        {drain_timeout_ms,1000,3600000},{poll_interval_ms,100,5000}]),
    ok.

admission(Id, Revision, Action, Ctx, Data, Mode) ->
    case lookup(Id, Data) of
        {ok, G} ->
            case {grant_enabled(G) andalso not audit_pending(Id,Data), maps:get(revision,G) =:= Revision,
                maps:get(Action,maps:get(actions,G),false)} of
                {false,_,_} -> {error, grant_inactive};
                {_,false,_} -> {error, stale_grant_revision};
                {_,_,false} -> {error, action_not_granted};
                {true,true,true} ->
                    case context_allowed(Action,Ctx,G,Mode) of
                        ok -> budget(Action,Ctx,G,Data);
                        Error -> Error
                    end
            end;
        Error -> Error
    end.

grant_enabled(G) ->
    maps:get(enabled,G,false) andalso case maps:get(expires_at_ms,G,0) of
        0 -> true; T -> T > erlang:system_time(millisecond)
    end.

context_allowed(Action, Ctx, G, Mode) when is_map(Ctx) ->
    try
        true = ecai_autonomy_store:safe(Ctx),
        true = byte_size(ecai_autonomy_store:encode(Ctx)) =< 65536,
        lists:foreach(fun(K) -> true = identifier(maps:get(K,Ctx)) end,
            [action_id,workflow_id,incident_id]),
        Scope = maps:get(scope,G),
        lists:foreach(fun(K) -> true = maps:get(K,Ctx) =:= maps:get(K,Scope) end, pins(Action)),
        %% Optional pins cannot widen a grant either.
        lists:foreach(fun(K) -> case maps:find(K,Ctx) of
            {ok,V} -> true = V =:= maps:get(K,Scope);
            error -> ok
        end end, [node,repo_root,remote_url,release_root]),
        case Action of
            inference_retry ->
                true = lists:member(maps:get(provider_node,Ctx),maps:get(provider_nodes,maps:get(recovery,G)));
            push_review -> true = in_ref_prefix(maps:get(ref,Ctx),maps:get(review_prefix,Scope));
            promote -> true = maps:get(ref,Ctx) =:= maps:get(canonical_ref,Scope);
            promote_ref -> true = maps:get(ref,Ctx) =:= maps:get(canonical_ref,Scope);
            sync_repository -> true = maps:get(ref,Ctx) =:= maps:get(canonical_ref,Scope);
            seal_release when Mode=:=reserve ->
                true = hex_id(maps:get(release_id,Ctx),[64]),
                true = hex_id(maps:get(commit,Ctx),[40,64]);
            mint_release ->
                NFT = maps:get(nft,Scope),
                lists:foreach(fun(K) -> true = maps:get(K,Ctx) =:= maps:get(K,NFT) end,
                    [network_id,contract_id,recipient,issuer]),
                Fee = maps:get(fee_max_aettos,Ctx),
                true = positive(Fee),
                true = Fee =< maps:get(max_fee_aettos,maps:get(nft,G)),
                true = identifier(maps:get(release_id,Ctx)),
                true = identifier(maps:get(manifest_uri,Ctx));
            _ -> ok
        end,
        Paths = maps:get(paths,Ctx,[]),
        true = is_list(Paths),
        true = lists:all(fun(P) -> valid_path(P) andalso not protected(P,maps:get(protected_paths,G))
            andalso not authority_name(P) end,Paths),
        ok
    catch _:_ -> {error, scope_mismatch} end;
context_allowed(_,_,_,_) -> {error, invalid_action_context}.

pins(build_patch) -> [node,repo_root];
pins(repair) -> [node,repo_root];
pins(build_release) -> [node,repo_root];
pins(seal_release) -> [node,repo_root];
pins(push_review) -> [node,repo_root,remote_url];
pins(sync_repository) -> [node,repo_root,remote_url];
pins(promote_ref) -> [node,repo_root,remote_url];
pins(promote) -> [node,repo_root,remote_url];
pins(activate_release) -> [node,release_root];
pins(rollback) -> [node,release_root];
pins(_) -> [node].

budget(Action,Ctx,G,Data) ->
    Id = maps:get(id,G),
    ActionId = maps:get(action_id,Ctx),
    Key = ecai_autonomy_store:digest([Id,ActionId]),
    Binding = ecai_autonomy_store:digest([Id,maps:get(revision,G),Action,Ctx]),
    Reservations = maps:get(reservations,Data),
    case maps:find(Key,Reservations) of
        {ok,#{binding := Binding}=Permit} -> {ok,Permit,Data};
        {ok,_} -> {error, action_id_conflict};
        error ->
            Day = max(erlang:system_time(second) div 86400,maps:get(last_day,Data,0)),
            Counters = maps:get(counters,Data),
            Increments = increments(Action,Ctx,G,Day),
            case lists:all(fun({K,N,Limit}) -> maps:get(K,Counters,0)+N =< Limit end,Increments) of
                false -> {error,budget_exhausted};
                true ->
                    NewCounters = lists:foldl(fun({K,N,_},Acc) -> Acc#{K => maps:get(K,Acc,0)+N} end,
                        Counters,Increments),
                    Permit = #{grant_id=>Id,revision=>maps:get(revision,G),action=>Action,
                        action_id=>ActionId,workflow_id=>maps:get(workflow_id,Ctx),
                        incident_id=>maps:get(incident_id,Ctx),binding=>Binding,
                        policy_digest=>maps:get(policy_digest,G),context_digest=>ecai_autonomy_store:digest(Ctx),
                        reserved=>true,reserved_at_ms=>erlang:system_time(millisecond)},
                    {ok,Permit,Data#{reservations=>Reservations#{Key=>Permit},counters=>NewCounters,last_day=>Day}}
            end
    end.

increments(Action,Ctx,G,Day) ->
    Id=maps:get(id,G), Limits=maps:get(limits,G), Incident=maps:get(incident_id,Ctx),
    Daily = [{counter([Id,daily,Day]),1,maps:get(daily_actions,Limits)}],
    Extra = case Action of
        inference_retry -> [
            {counter([Id,Action,Day]),1,maps:get(inference_retry_daily,Limits)},
            {counter([Id,Action,Incident]),1,maps:get(inference_retry_per_incident,Limits)}];
        build_patch -> [{counter([Id,Action,Incident]),1,maps:get(build_patch_per_incident,Limits)}];
        repair -> [{counter([Id,Action,Incident]),1,maps:get(repair_per_incident,Limits)}];
        activate_release -> [{counter([Id,Action,Incident]),1,maps:get(activate_release_per_incident,Limits)}];
        mint_release -> [{counter([Id,fee,Day]),maps:get(fee_max_aettos,Ctx),
            maps:get(mint_release_daily_fee_aettos,Limits)}];
        _ -> []
    end,
    Daily ++ Extra.
counter(Values) -> ecai_autonomy_store:digest(Values).

%% Read the same UTC-day counters admission uses, including its monotonic day
%% floor after a wall-clock rollback. Inspection never creates a reservation,
%% advances last_day or exposes private capability/context data.
budget_summaries(Data) ->
    Day=max(erlang:system_time(second) div 86400,maps:get(last_day,Data,0)),
    ResetSeconds=(Day+1)*86400,
    Reset=unicode:characters_to_binary(calendar:system_time_to_rfc3339(
        ResetSeconds,[{unit,second},{offset,"Z"}])),
    Counters=maps:get(counters,Data),
    [begin
        Limits=maps:get(limits,G),
        #{grant_id=>Id,revision=>maps:get(revision,G),effective_utc_day=>Day,
          next_reset_at=>Reset,next_reset_at_ms=>ResetSeconds*1000,
          daily_actions=>budget_counter(counter([Id,daily,Day]),
              maps:get(daily_actions,Limits),Counters),
          inference_retry_daily=>budget_counter(counter([Id,inference_retry,Day]),
              maps:get(inference_retry_daily,Limits),Counters)}
     end || {Id,G}<-lists:sublist(lists:sort(maps:to_list(maps:get(grants,Data))),100)].

budget_counter(Key,Limit,Counters) ->
    Used=maps:get(Key,Counters,0),
    #{used=>Used,limit=>Limit,remaining=>max(0,Limit-Used)}.

identifier(B) -> is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)=<2048
    andalso binary:match(B,<<0>>) =:= nomatch.
hex_id(B,Sizes) -> is_binary(B) andalso lists:member(byte_size(B),Sizes)
    andalso lists:all(fun(C)->(C>=$0 andalso C=<$9) orelse (C>=$a andalso C=<$f) end,binary_to_list(B)).
positive(N) -> is_integer(N) andalso N>0 andalso N=<100000000000000000000.
absolute_path(P) -> identifier(P) andalso filename:pathtype(binary_to_list(P))=:=absolute
    andalso not lists:member("..",filename:split(binary_to_list(P))).
valid_path(P) -> identifier(P) andalso filename:pathtype(binary_to_list(P))=:=relative
    andalso not lists:any(fun(S) -> S=:=".." orelse S=:="." orelse S=:=".git" end,
        filename:split(binary_to_list(P))) andalso binary:match(P,<<"\\">>)=:=nomatch.
valid_ref(R) -> identifier(R) andalso byte_size(R)>11 andalso
    binary:part(R,0,11)=:=<<"refs/heads/">> andalso
    lists:all(fun(X) -> binary:match(R,X)=:=nomatch end,
        [<<"..">>,<<"@{">>,<<"*">>,<<"?">>,<<"[">>,<<"\\">>,<<" ">>,<<"~">>,<<"^">>,<<":">>]).
ref_prefix(P) -> valid_ref(P) andalso binary:last(P)=:=$/.
in_ref_prefix(Ref,Prefix) -> valid_ref(Ref) andalso byte_size(Ref)>byte_size(Prefix)
    andalso binary:part(Ref,0,byte_size(Prefix))=:=Prefix.
protected(Path,Rules) -> lists:any(fun(R) -> Path=:=R orelse
    (byte_size(Path)>byte_size(R) andalso binary:part(Path,0,byte_size(R))=:=R andalso
        (binary:last(R)=:=$/ orelse binary:at(Path,byte_size(R))=:=$/)) end,Rules).

authority_name(Path) ->
    Name=filename:basename(Path),
    lists:any(fun(Prefix)->binary:match(Name,Prefix)=:={0,byte_size(Prefix)} end,
        [<<"ecai_autonomy_">>,<<"erm_maintenance_">>,<<"ecai_inference_recovery">>]) orelse
    lists:any(fun(Part)->binary:match(Name,Part)=/=nomatch end,
        [<<"wallet">>,<<"secret">>,<<"credential">>]).

protected_paths() -> [
    <<"apps/ecai/src/ecai_autonomy_policy.erl">>, <<"apps/ecai/src/ecai_autonomy_store.erl">>,
    <<"apps/ecai/src/ecai_autonomy_controller.erl">>, <<"apps/ecai/src/ecai_workflow_journal.erl">>,
    <<"apps/ecai/src/ecai_code_security_sup.erl">>, <<"apps/ecai/src/ecai_code_runtime_config.erl">>,
    <<"apps/ecai/src/ecai_code_review_queue.erl">>, <<"apps/ecai/src/ecai_code_paths.erl">>,
    <<"apps/ecai/src/ecai_inference_recovery.erl">>, <<"apps/ecai/src/ecai_patch_manager.erl">>,
    <<"apps/ecai/src/ecai_autonomy_git.erl">>, <<"apps/ecai/src/ecai_release_package.erl">>,
    <<"apps/ecai/src/ecai_autonomy_delivery.erl">>, <<"apps/ecai/src/ecai_autonomy_builder.erl">>,
    <<"apps/ecai/src/ecai_autonomy_command.erl">>, <<"apps/ecai/src/ecai_release_ae_chain.erl">>,
    <<"apps/ecai/src/ecai_release_nft.erl">>, <<"apps/ecai/priv/contracts">>,
    <<"apps/ecai/priv/config">>,
    <<"apps/erm/src/erm_maintenance_agent.erl">>, <<"apps/erm/src/erm_maintenance_panel.erl">>,
    <<"apps/erm/src/erm_autonomy.erl">>,
    <<"apps/erm/priv/maintenance">>, <<"apps/erm/packaging">>, <<"apps/damage/priv/pkg">>,
    <<"apps/damage/src/damage_wallet.erl">>, <<"apps/damage/src/damage_secrets.erl">>,
    <<"config">>, <<"rel">>, <<"rebar.config">>, <<"rebar.config.script">>, <<"Makefile">>,
    <<".github">>, <<".gitlab-ci.yml">>, <<"AGENTS.md">>
].
