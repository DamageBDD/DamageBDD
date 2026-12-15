%% Fixed native-ERM operator boundary. No HTTP route, arbitrary MFA, raw term
%% editor, credential fetch or automatic approval is exposed by this module.
-module(ecai_autonomy_console).
-export([snapshot/0, owner_status/1, preview_grant/1, update_budget/4,
         approve/3, revoke/3, control/2, update_provider/4, probe_provider/3,
         workflow/1]).

snapshot() ->
    #{node=>node(),
      doctor=>read(fun()->public_doctor(ecai_autonomy_setup:doctor()) end),
      grant=>read(fun()->case ecai_autonomy_policy:active() of
          {ok,G}->{ok,public_grant(G)}; E->E end end),
      providers=>read(fun()->public_providers(ecai_llm_settings:status()) end),
      jobs=>read(fun()->case ecai_autonomy_controller:jobs() of
          {ok,Js}->{ok,[view(maps:with([id,review_id,grant_id,grant_revision,state,
              created_at,updated_at,next_at,error,commit,release_id,environment],J)
              ) || J<-lists:sublist(Js,200),is_map(J)]}; E->E end end),
      journal=>read(fun()->maps:with([sequence,head,signing_enabled,encoding],
                                   ecai_workflow_journal:status()) end)}.

owner_status(Proof) -> guarded(fun()->owner(Proof),ok end).

%% A prepared file must describe the entire supported profile. Unknown fields
%% are rejected, never silently omitted from the profile the owner approves.
preview_grant(G) -> guarded(fun()->
    known(G,[id,owner,enabled,scope,actions,limits,expires_at_ms,protected_paths,
             recovery,build,git,deployment,nft,revision,authorized_at_ms,
             revoked_at_ms,policy_digest,external_revocation,audit_status]),
    nested(G,scope,[node,repo_root,remote_url,review_prefix,canonical_ref,release_root,nft]),
    Scope=maps:get(scope,G,#{}),
    nested(Scope,nft,[network_id,contract_id,recipient,issuer]),
    case maps:find(remote_url,Scope) of
        {ok,URL}->need(not credentials_in_url(URL),credential_in_remote_url);
        error->ok
    end,
    nested(G,limits,[daily_actions,inference_retry_daily,inference_retry_per_incident,
        build_patch_per_incident,repair_per_incident,activate_release_per_incident,
        mint_release_daily_fee_aettos]),
    nested(G,recovery,[enabled,provider_nodes,accept_duplicate_inference_cost,drain_orphans,
        max_per_run,max_scan_per_run,max_attempts_per_receipt,min_retry_age_ms,
        drain_timeout_ms,poll_interval_ms]),
    nested(G,build,[recipe_sha256,run_ct]),nested(G,git,[]),
    nested(G,deployment,[environment,compatibility,allow_anchor_pending,parents]),
    nested(maps:get(deployment,G,#{}),compatibility,
        [data_schema_min,data_schema_max,config_schema]),
    nested(G,nft,[publish_public,max_fee_aettos,daily_fee_aettos]),
    {ok,N}=unwrap(ecai_autonomy_policy:validate(G)),
    need(maps:get(node,maps:get(scope,N))=:=atom_to_binary(node(),utf8),node_scope_mismatch),
    {ok,N}
end).

update_budget(Id,Revision,Limits,Proof) -> guarded(fun()->
    owner(Proof),
    {ok,G}=unwrap(ecai_autonomy_policy:update_limits(Id,Revision,Limits,Proof)),
    {ok,grant_result(G,Revision)}
end).
approve(G,Revision,Proof) -> guarded(fun()->
    owner(Proof),{ok,Checked}=unwrap(preview_grant(G)),
    {ok,Installed}=unwrap(ecai_autonomy_policy:install_if_revision(Checked,Revision,Proof)),
    {ok,grant_result(Installed,Revision)}
end).
revoke(Id,Revision,Proof) -> guarded(fun()->
    owner(Proof),
    {ok,G}=unwrap(ecai_autonomy_policy:revoke_if_revision(Id,Revision,Proof)),
    {ok,grant_result(G,Revision)}
end).
control(Action,Proof) -> guarded(fun()->
    owner(Proof),
    Result=case Action of
        pause->ecai_autonomy_controller:pause();
        resume->ecai_autonomy_setup:resume();
        run_now->ecai_autonomy_controller:run_now();
        _->fail(unsupported_action)
    end,
    case Result of ok->{ok,#{action=>Action,status=>requested}};
        {ok,_}->{ok,#{action=>Action,status=>requested}};
        {error,Why}->fail(tag(Why));_->fail(invalid_control_result) end
end).

update_provider(Id,Revision,Edits,Proof) -> guarded(fun()->
    owner(Proof),valid_id(Id),valid_revision(Revision),validate_edits(Edits),
    recovery_idle(),
    S=ecai_llm_settings:status(),need(maps:get(revision,S)=:=Revision,stale_revision),
    Config=maps:get(config,S),Connections=maps:get(<<"connections">>,Config),
    Current=connection(Id,Connections),Updated=maps:merge(Current,Edits),
    case Updated=:=Current of
        true->{ok,#{id=>Id,revision=>Revision,reused=>true,reconciled=>false}};
        false->
            NewConnections=[case maps:get(<<"id">>,N) of Id->Updated;_->N end || N<-Connections],
            NewConfig=Config#{<<"connections">>=>NewConnections},
            Workflow=operation_id(provider,Id,Revision,Edits),
            Actor= <<"erm-operator:",Workflow/binary>>,
            Event=#{type=>provider_change,provider_id=>Id,from_revision=>Revision,
                changed_fields=>lists:sort(maps:keys(Edits))},
            audit(Workflow,Event#{phase=>intent}),
            %% The registry CAS also fences a drain beginning after this check.
            recovery_idle(),owner(Proof),
            Reply=try ecai_llm_settings:update(
                #{<<"revision">>=>Revision,<<"config">>=>NewConfig},Actor)
                catch _:_ -> {error,update_outcome_unknown} end,
            finish_provider(Reply,Id,Revision,NewConfig,Actor,Workflow,Event)
    end
end).

probe_provider(Id,Revision,Proof) -> guarded(fun()->
    owner(Proof),valid_id(Id),valid_revision(Revision),
    case ecai_llm_settings:probe(#{<<"revision">>=>Revision,<<"id">>=>Id}) of
        {ok,R} when is_map(R)->{ok,maps:with([id,revision,default_model,enabled,
            models,elapsed_ms,default_model_available,generation_tested],R)};
        {error,Why}->fail(tag(Why));_->fail(invalid_probe_result)
    end
end).

workflow(Id) -> guarded(fun()->
    need(is_binary(Id) andalso byte_size(Id)>0 andalso byte_size(Id)=<2048,invalid_workflow_id),
    {ok,Events}=unwrap(ecai_workflow_journal:events(Id)),
    {ok,[public_event(E) || E<-lists:sublist(lists:reverse(Events),200)]}
end).

finish_provider({ok,S},Id,OldRevision,Config,Actor,W,Event) when is_map(S) ->
    case matches_update(S,OldRevision,Config) of
        true->complete_provider(Id,OldRevision+1,false,W,Event);
        false->finish_provider({error,update_outcome_unknown},Id,OldRevision,Config,Actor,W,Event)
    end;
finish_provider({error,Why},Id,OldRevision,Config,Actor,W,Event) ->
    %% A registry process can commit and lose its reply. Only its exact durable
    %% revision/config/actor can establish that THIS operation took effect.
    Check=try ecai_llm_settings:status() catch _:_ -> unavailable end,
    case is_map(Check) andalso matches_update(Check,OldRevision,Config) andalso
         maps:get(updated_by,Check,undefined)=:=Actor of
        true->complete_provider(Id,OldRevision+1,true,W,Event);
        false->
            Reason=tag(Why),
            Phase=case Reason=/=update_outcome_unknown andalso is_map(Check) andalso
                maps:get(revision,Check,undefined)=:=OldRevision of
                true->failed;false->unknown end,
            audit(W,Event#{phase=>Phase,reason=>Reason}),
            fail(Reason)
    end;
finish_provider(_,Id,OldRevision,Config,Actor,W,Event)->
    finish_provider({error,update_outcome_unknown},Id,OldRevision,Config,Actor,W,Event).
matches_update(S,Revision,Config)->
    maps:get(revision,S,undefined)=:=Revision+1 andalso
        normalized_config(maps:get(config,S,#{}))=:=normalized_config(Config).
normalized_config(C)->C#{<<"bdd_route">>=>maps:get(<<"bdd_route">>,C,
    #{<<"provider">>=><<"any">>,<<"model">>=><<>>})}.
complete_provider(Id,Revision,Reconciled,W,Event)->
    case ecai_workflow_journal:append(W,Event#{phase=>completed,to_revision=>Revision}) of
        {ok,_}->{ok,#{id=>Id,revision=>Revision,reused=>false,reconciled=>Reconciled}};
        _->fail(provider_change_committed_audit_pending)
    end.

recovery_idle()->
    case ecai_autonomy_controller:status() of
        #{recovery_busy:=false}->ok;
        #{recovery_busy:=true}->fail(recovery_in_progress);
        _->fail(controller_unavailable)
    end,
    %% A pending restoration can outlive the worker. Do not edit its temporary
    %% disabled registry even if the current worker is no longer running.
    S=ecai_llm_settings:status(),
    case maps:get(updated_by,S,undefined) of
        <<"autonomy:inference-drain:",_Operation:64/binary>>->fail(recovery_restoration_pending);
        _->ok
    end.
connection(Id,Connections)->case [N||N<-Connections,maps:get(<<"id">>,N)=:=Id] of
    [N]->N;_->fail(provider_not_found) end.

validate_edits(E)->
    known(E,editable()),need(map_size(E)>0,empty_provider_edit),
    maps:foreach(fun
        (<<"enabled">>,V)->need(is_boolean(V),invalid_enabled);
        (<<"default_model">>,V)->text(V,256,true);
        (<<"models">>,<<"all">>)->ok;
        (<<"models">>,Vs)->need(is_list(Vs) andalso length(Vs)>0 andalso length(Vs)=<256,invalid_models),
            lists:foreach(fun(V)->text(V,256,false) end,Vs);
        (<<"roles">>,Vs)->need(is_list(Vs) andalso length(Vs)=<6 andalso
            lists:all(fun(V)->lists:member(V,[<<"learning">>,<<"audit">>,<<"patch">>,
                <<"synthesis">>,<<"chat">>,<<"bdd">>]) end,Vs),invalid_roles);
        (<<"weight">>,V)->integer(V,1,100);
        (<<"max_inflight">>,V)->integer(V,1,64);
        (<<"timeout_ms">>,V)->integer(V,1000,1800000);
        (<<"connect_timeout_ms">>,V)->integer(V,100,30000)
    end,E).
editable()->[<<"enabled">>,<<"default_model">>,<<"models">>,<<"roles">>,
    <<"weight">>,<<"max_inflight">>,<<"timeout_ms">>,<<"connect_timeout_ms">>].

public_providers(S)->
    C=maps:get(config,S),
    #{revision=>maps:get(revision,S),connections=>[public_connection(N)||
        N<-lists:sublist(maps:get(<<"connections">>,C,[]),32)],
      runtime=>maps:with([<<"health_interval_ms">>,<<"health_timeout_ms">>,
          <<"failure_threshold">>,<<"queue_timeout_ms">>,<<"cluster_attempts">>],
          maps:get(<<"runtime">>,C,#{})),
      remote_roles=>maps:get(<<"remote_roles">>,C,[]),
      pool=>public_pool(maps:get(pool,S,#{}))}.
public_connection(N)->maps:with(editable()++[<<"id">>,<<"provider">>,<<"host">>,
    <<"port">>,<<"transport">>,<<"auth_type">>],N).
public_pool(P)->
    (view(maps:with([available,revision,checked_at,active_leases,active_probes,capacity,
                available_capacity,inference_receipts],P)))#{
        nodes=>[(maps:with([id,provider,enabled,health,default_model,roles,inflight,
            max_inflight,available_slots,saturated,oldest_inflight_ms,failures,
            last_request_at,selections,latency_ema_ms,probe_latency_ms,last_checked_at],N))#{
                last_error=>inference_error(maps:get(last_error,N,undefined)),
                last_request_error=>inference_error(maps:get(last_request_error,N,undefined))}
            || N<-lists:sublist(maps:get(nodes,P,[]),32),is_map(N)]}.
inference_error(undefined)->undefined;
inference_error(M) when is_map(M)->maps:filter(fun(K,V)->
    lists:member(K,[code,phase,reason]) andalso is_atom(V) orelse
    K=:=http_status andalso is_integer(V) andalso V>=100 andalso V=<599
end,M);
inference_error(E)->ecai_inference_diagnostics:public_error(E).
public_doctor(D) ->
    Base=view(maps:with([node,services,active_leases,receipt_recovery_api_available,
        startup_saved,grant,enabled_providers,full_automation],D)),
    C=maps:get(controller,D,#{}),
    Base#{controller=>case is_map(C) of
        true->(view(maps:with([paused,interval,last_recovery,last_recovery_at_ms,last_error,
            release_busy,recovery_busy,anchor_reconciliation_busy,jobs],C)))#{
                authorization=>view(maps:with([grants,owner_capability_configured,
                    reservation_count,budgets,budgets_truncated,pending_audit],
                    map_or_empty(maps:get(authorization,C,#{}))))};
        false->unavailable end}.
public_grant(G)->
    %% Do not return unknown persisted fields, including future credential or
    %% transport fields. Live read-only status may retain installation metadata.
    {ok,N}=unwrap(preview_grant(G)),
    maps:merge(N,maps:with([revision,authorized_at_ms,policy_digest,audit_status,
                          external_revocation],G)).
grant_result(G,PreviousRevision)->
    #{grant_id=>maps:get(id,G),revision=>maps:get(revision,G),enabled=>maps:get(enabled,G),
      limits=>maps:get(limits,G),
      external_revocation=>maps:get(external_revocation,G,not_configured),
      external_authorization_refresh_required=>maps:get(enabled,G) andalso
        maps:get(revision,G)=/=PreviousRevision andalso
        maps:get(activate_release,maps:get(actions,G,#{}),false)}.
public_event(E)->
    Base=maps:with([schema,sequence,workflow_id,previous_hash,recorded_at_ms,
                   recorded_node,event_id],E),
    Keys=[event,type,phase,action,action_id,receipt_id,attempt,next_attempt,reason,
        grant_id,grant_revision,revision,operation,settings_revision,from_revision,
        to_revision,provider_id,changed_fields,status,state,release_id,package_id,
        request_id,workflow_id,incident_id,operation_id,actor,node,commit,base_commit,
        ref,unit,artifact_name,artifact_sha256,manifest_sha256,package_sha256,
        patch_sha256,lock_sha256,recipe_sha256,evidence_sha256,cid,manifest_uri,
        network_id,contract_id,recipient,issuer,tx_hash,previous_release],
    Payload=maps:get(event,E,#{}),
    Selected=view(select(Keys,Payload)),
    %% Receipts contain useful chain and rollback evidence, but their entire
    %% payload is not a public schema. Never copy signed transactions, keys or
    %% opaque executor/upstream payloads into the operator view.
    WithReceipt=project_nested(Payload,receipt,fun public_receipt/1,Selected),
    WithRequest=project_nested(Payload,request,fun public_request/1,WithReceipt),
    WithChecks=project_nested(Payload,checks,fun public_checks/1,WithRequest),
    Base#{event=>WithChecks}.
public_receipt(R) when is_map(R)->view(select([status,outcome,reason,request_id,
    workflow_id,grant_id,grant_revision,release_id,commit,monitor_until,
    journal_sequence,journal_hash,token_id,minted_height,observed_height,
    confirmations,required_confirmations,contract_id,network_id,tx_hash],R));
public_receipt(_)->unavailable.
public_request(R) when is_map(R)->view(select([action,request_id,workflow_id,
    grant_id,grant_revision,package_id,artifact_name],R));
public_request(_)->unavailable.
public_checks(Cs) when is_list(Cs)->[view(select([name,status,evidence_sha256],C))
    || C<-lists:sublist(Cs,100),is_map(C)];
public_checks(_)->unavailable.
select(Keys,M)->maps:with(Keys++[atom_to_binary(K,utf8)||K<-Keys],M).
project_nested(Payload,Key,Project,Acc)->lists:foldl(fun(K,A)->
    case maps:find(K,Payload) of {ok,V}->A#{K=>Project(V)};error->A end
end,Acc,[Key,atom_to_binary(Key,utf8)]).

%% Defense in depth for diagnostic fields from other components. A failed
%% upstream call must not turn a nested response body or capability into text.
view(V)->view(V,0).
view(_,D) when D>12->truncated;
view(M,D) when is_map(M)->maps:from_list([{K,view(V,D+1)}||{K,V}<-
    lists:sublist(maps:to_list(M),256),not sensitive(K)]);
view(L,D) when is_list(L)->[view(V,D+1)||V<-lists:sublist(L,256)];
view(B,_) when is_binary(B),byte_size(B)>4096-> <<"[value too long]">>;
view(V,_) when is_binary(V);is_atom(V);is_integer(V);is_float(V)->V;
view(T,_) when is_tuple(T)->tag(T);
view(_,_) -> unavailable.
sensitive(K) when is_atom(K)->sensitive(atom_to_binary(K,utf8));
sensitive(K) when is_binary(K)->lists:member(string:lowercase(K),
    [<<"password">>,<<"secret">>,<<"secrets">>,<<"private_key">>,<<"signing_key">>,
     <<"owner_token">>,<<"owner_proof">>,<<"owner_token_file">>,<<"owner_hash">>,
     <<"token">>,<<"api_key">>,<<"credential_ref">>,<<"authorization">>,<<"auth">>,
     <<"cookie">>,<<"receipt_token">>,<<"env">>,<<"prompt">>,<<"messages">>,
     <<"body">>,<<"response">>,<<"response_body">>,<<"headers">>,<<"client_options">>,
     <<"request">>]);
sensitive(_)->true.
map_or_empty(M) when is_map(M)->M;map_or_empty(_)->#{}.

owner(Proof)->case ecai_autonomy_policy:owner_authorized(Proof) of
    ok->ok;{error,Why}->fail(tag(Why));_->fail(owner_capability_required) end.
audit(W,E)->case ecai_workflow_journal:append(W,E) of
    {ok,_}->ok;_->fail(operator_journal_unavailable) end.
operation_id(Action,Id,Revision,Edits)->
    ecai_autonomy_store:digest({Action,Id,Revision,Edits}).
known(M,Allowed)->need(is_map(M),invalid_operator_input),
    need(lists:all(fun(K)->lists:member(K,Allowed) end,maps:keys(M)),unexpected_fields).
nested(M,K,Allowed)->case maps:find(K,M) of {ok,V}->known(V,Allowed);error->ok end.
credentials_in_url(URL) when is_binary(URL)->case try uri_string:parse(URL)
    catch throw:Thrown->Thrown; _:_ -> invalid_uri end of
    #{userinfo:=_}->true;_->false end;
credentials_in_url(_)->true.
valid_id(Id)->text(Id,128,false),need(re:run(Id,<<"^[A-Za-z0-9_.:-]+$">>,[{capture,none}])=:=match,invalid_provider_id).
valid_revision(R)->integer(R,0,100000000000000000000).
integer(V,Min,Max)->need(is_integer(V) andalso V>=Min andalso V=<Max,integer_out_of_range).
text(V,Max,Empty)->need(is_binary(V) andalso byte_size(V)=<Max andalso
    (Empty orelse byte_size(V)>0),invalid_text),
    need(binary:match(V,[<<0>>,<<"\r">>,<<"\n">>])=:=nomatch andalso
         unicode:characters_to_binary(V,utf8,utf8)=:=V,invalid_text).
need(true,_)->ok;need(false,R)->fail(R).
fail(R)->throw({operator_error,R}).
unwrap({ok,_}=R)->R;unwrap({error,R})->fail(tag(R)).
tag(#{code:=Code}) when is_atom(Code)->Code;
tag(A) when is_atom(A)->A;
tag({A,_}) when is_atom(A)->A;
tag({A,_,_}) when is_atom(A)->A;
tag(_)->operation_failed.
guarded(F)->try F() catch throw:{operator_error,R}->{error,R};
    _:_->{error,operator_service_unavailable} end.
read(F)->case guarded(F) of {error,_}=E->E;V->V end.
