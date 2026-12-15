%% Owner-side setup. Preparation writes configuration only; enable/2 explicitly
%% accepts a standing grant. Host services remain a separate privileged install.
-module(ecai_autonomy_setup).
-include_lib("kernel/include/file.hrl").
-export([profile/1, keys/1, write_profile/2, recovery/0, recovery/1,
         full/1, initialize/1, enable/2, doctor/0, resume/0]).

%% Reuse recovery's authority and identity when preparing full maintenance.
%% Only health URL and data/config compatibility need operator knowledge.
full(Options) when is_map(Options) -> setup_guard(fun()->
    {ok,Root}=ecai_autonomy_store:root(#{}),
    Base=#{output_dir=>filename:join(Root,"full-setup"),state_root=>Root},
    Output=maps:get(output_dir,Options,maps:get(output_dir,Base)),
    Defaults=case file:read_link_info(Output) of
        {ok,#file_info{type=directory}}->
            {ok,Prepared}=unwrap(ecai_autonomy_configure:inspect(Output)),
            maps:get(preparation_options,Prepared);
        {error,enoent}->
            WithIdentity=case try ecai_autonomy_policy:active()
                catch throw:Thrown->Thrown; _:_ -> unavailable end of
                {ok,G}->Base#{id=>maps:get(id,G),owner=>maps:get(owner,G)};
                _->Base
            end,
            case application:get_env(ecai,autonomy_owner_token_file) of
                {ok,File}->
                    KeyDir=filename:dirname(File),
                    case lists:all(fun(N)->filelib:is_regular(filename:join(KeyDir,N)) end,
                                   ["owner.cap","request.key","release.key","journal.key"]) of
                        true->WithIdentity#{existing_key_directory=>KeyDir};
                        false->case maps:is_key(existing_key_directory,Options) of
                            true->WithIdentity;false->throw(existing_key_directory_required) end
                    end;
                undefined->WithIdentity
            end;
        _->throw(unsafe_output_directory)
    end,
    ecai_autonomy_configure:prepare(maps:merge(Defaults,Options))
end);
full(_)->{error,invalid_setup_options}.

%% Immediate recovery does not need Git, a build service or a release schema.
%% Preparation has no provider side effect and does not grant authority.
recovery()->recovery(#{}).
recovery(O) when is_map(O) -> setup_guard(fun()->
    case application:get_env(ecai,autonomy_enabled,false) of true->throw(full_automation_already_configured);false->ok end,
    {module,ecai_ollama_pool}=code:ensure_loaded(ecai_ollama_pool),
    case erlang:function_exported(ecai_ollama_pool,approve_orphaned_inference_retry,3) of
        true->ok;false->throw(receipt_recovery_patch_and_restart_required) end,
    {ok,Root}=ecai_autonomy_store:root(O),
    Dir=filename:join(Root,"setup"),ok=filelib:ensure_dir(filename:join(Dir,"keep")),
    ok=file:change_mode(Dir,8#700),
    KeyDir=filename:join(Dir,"keys"),
    case file:read_link_info(KeyDir) of
        {error,enoent}->{ok,_}=keys(KeyDir);
        {ok,#file_info{type=directory}}->ok;
        _->throw(unsafe_setup_keys)
    end,
    OwnerFile=filename:join(KeyDir,"owner.cap"),{ok,_}=private_bytes(OwnerFile,32),
    Pool=ecai_ollama_pool:status(),
    Providers=lists:sort([maps:get(id,N)||N<-maps:get(nodes,Pool),maps:get(enabled,N,false)]),
    case Providers of []->throw(no_enabled_inference_provider);_->ok end,
    {ok,[Public]}=file:consult(filename:join(KeyDir,"public-keys.config")),
    Id=maps:get(id,O,<<"owner-local-maintenance">>),
    Grant0=#{id=>Id,owner=>maps:get(owner,O,<<"local-owner">>),enabled=>true,
        scope=>#{node=>atom_to_binary(node(),utf8)},
        actions=>#{inference_retry=>true,inference_drain=>true},
        limits=>#{daily_actions=>100,inference_retry_daily=>10,inference_retry_per_incident=>1},
        recovery=>#{enabled=>true,provider_nodes=>Providers,accept_duplicate_inference_cost=>true,
            drain_orphans=>true,max_per_run=>5,max_attempts_per_receipt=>2,
            min_retry_age_ms=>600000,drain_timeout_ms=>900000,poll_interval_ms=>1000}},
    {ok,Grant}=ecai_autonomy_policy:validate(Grant0),
    Config=#{autonomy_enabled=>false,autonomy_recovery_enabled=>true,
        autonomy_state_root=>Root,autonomy_owner_token_file=>OwnerFile,
        autonomy_journal_signing_key_file=>filename:join(KeyDir,"journal.key"),
        autonomy_journal_key_id=><<"owner-audit-key">>,
        autonomy_trusted_release_keys=>#{<<"owner-release-key">>=>maps:get(release,Public)},
        autonomy_interval_ms=>30000},
    GrantFile=filename:join(Dir,"recovery-grant.config"),
    ConfigFile=filename:join(Dir,"recovery-coordinator.config"),
    same_or_write(GrantFile,Grant),same_or_write(ConfigFile,Config),
    {ok,#{mode=>recovery,grant_file=>GrantFile,coordinator_file=>ConfigFile,
        owner_token_file=>OwnerFile,key_directory=>KeyDir,state_root=>Root,
        grant_id=>Id,providers=>Providers,retry_limit_per_day=>10,
        duplicate_cost_acceptance_required=>true}}
end);
recovery(_)->{error,invalid_setup_options}.

%% Persist the allowlisted bootstrap and start missing children under the live
%% supervisor. Never restart an inference pool or a running authority service.
initialize(S) -> setup_guard(fun()->
    {ok,C0}=read_config(maps:get(coordinator_file,S)),
    Mode=maps:get(mode,S),
    C=case Mode of full->C0#{autonomy_enabled=>true,autonomy_recovery_enabled=>false};
                   recovery->C0#{autonomy_enabled=>false,autonomy_recovery_enabled=>true} end,
    ok=ecai_autonomy_bootstrap:validate(C),
    {ok,[G0]}=file:consult(maps:get(grant_file,S)),{ok,G}=ecai_autonomy_policy:validate(G0),
    ok=mode_grant_matches(Mode,G),
    true=maps:get(node,maps:get(scope,G))=:=atom_to_binary(node(),utf8),
    OwnerFile=maps:get(owner_token_file,S),
    true=filename:absname(OwnerFile)=:=filename:absname(maps:get(autonomy_owner_token_file,C)),
    {ok,_}=private_bytes(OwnerFile,32),
    {ok,_}=private_bytes(maps:get(autonomy_journal_signing_key_file,C),32),
    ok=live_configuration_matches(C),
    %% Reject a conflicting live identity before replacing startup settings or
    %% changing the managed repository. enable/2 rechecks after service startup.
    case whereis(ecai_autonomy_policy) of
        undefined->ok;
        _->ok=single_grant(maps:get(id,G)),ok=current_recovery_profile(Mode,G)
    end,
    case whereis(ecai_code_security_sup) of undefined->throw(code_security_stack_not_running);_->ok end,
    ok=ecai_autonomy_bootstrap:save(C),ok=ecai_autonomy_bootstrap:apply_config(C),
    ok=ecai_code_security_sup:sync_autonomy(),
    case maps:get(mode,S) of
        full->ok=ecai_autonomy_controller:pause(),ok=configure_source(S);
        recovery->ok
    end,
    {ok,BootFile}=ecai_autonomy_bootstrap:path(),
    {ok,#{status=>initialized,startup_config=>BootFile,mode=>maps:get(mode,S)}}
end).

%% An explicit local-shell approval is an alternative to the ERM native dialog.
%% Repeating enable with the same profile reuses its revision and retry budget.
enable(S,Approval) -> setup_guard(fun()->
    Mode=maps:get(mode,S),
    true=((Mode=:=recovery andalso Approval=:=accept_duplicate_inference_cost) orelse
          (Mode=:=full andalso Approval=:=approve_standing_policy)),
    {ok,_}=unwrap(initialize(S)),
    {ok,[G0]}=file:consult(maps:get(grant_file,S)),
    {ok,G}=ecai_autonomy_policy:validate(G0),Id=maps:get(id,G),
    ok=single_grant(Id),
    {ok,Token}=private_bytes(maps:get(owner_token_file,S),32),
    {Installed,Reused}=case ecai_autonomy_policy:get(Id) of
        {ok,Old}->
            {ok,CleanOld}=ecai_autonomy_policy:validate(Old),
            Strip=fun(M)->maps:without([external_revocation,audit_status],M) end,
            Active=case ecai_autonomy_policy:active() of {ok,#{id:=Id}}->true;_->false end,
            Same=Strip(CleanOld)=:=Strip(G),
            case Mode=:=recovery andalso Active andalso not Same of
                true->throw(stale_recovery_profile);
                false->ok
            end,
            case Same andalso Active of
                true->{Old,true};
                false->{ok,New}=unwrap(ecai_autonomy_policy:install_if_revision(
                    G,maps:get(revision,Old),Token)),{New,false}
            end;
        {error,grant_not_found}->{ok,New}=unwrap(ecai_autonomy_policy:install_if_revision(G,0,Token)),{New,false};
        Error->throw(Error)
    end,
    case Mode of
        recovery->ok=ecai_autonomy_controller:resume(),ecai_autonomy_controller:run_now();
        full->ok=ecai_autonomy_controller:pause()
    end,
    {ok,#{mode=>Mode,grant_id=>Id,revision=>maps:get(revision,Installed),reused=>Reused,
        status=>case Mode of recovery->running;full->configured_paused end,
        next=>case Mode of recovery->doctor;full->install_host_services_and_authorization_then_resume end}}
end).

resume() -> setup_guard(fun()->
    {ok,G}=ecai_autonomy_policy:active(),
    case maps:get(build_patch,maps:get(actions,G),false) of
        false->ok;
        true->case full_checks() of #{ready:=true}->ok;Checks->throw({host_setup_incomplete,Checks}) end
    end,
    ok=ecai_autonomy_controller:resume(),ecai_autonomy_controller:run_now(),{ok,running}
end).

doctor() ->
    Services=maps:from_list([{M,is_pid(whereis(M))}||M<-[ecai_code_security_sup,
        ecai_ollama_pool,ecai_workflow_journal,ecai_autonomy_policy,ecai_autonomy_controller]]),
    Pool=try ecai_ollama_pool:status() catch _:_ ->#{} end,
    Grant=try case ecai_autonomy_policy:active() of
        {ok,G}->maps:with([id,revision,expires_at_ms,actions],G);Other->Other end
        catch _:_ ->not_running end,
    #{node=>node(),services=>Services,grant=>Grant,
      receipt_recovery_api_available=>erlang:function_exported(ecai_ollama_pool,approve_orphaned_inference_retry,3),
      startup_config=>ecai_autonomy_bootstrap:path(),
      startup_saved=>case ecai_autonomy_bootstrap:read() of {ok,C} when is_map(C)->true;_->false end,
      enabled_providers=>[maps:with([id,health,inflight],N)||N<-maps:get(nodes,Pool,[]),maps:get(enabled,N,false)],
      active_leases=>maps:get(active_leases,Pool,unknown),
      controller=>try ecai_autonomy_controller:status() catch _:_ ->not_running end,
      full_automation=>full_checks()}.

full_checks() ->
    Git=application:get_env(ecai,autonomy_git,#{}),D=application:get_env(ecai,autonomy_delivery,#{}),
    BuildFile=maps:get(builder_config,Git,<<"/not-configured">>),
    Checks=#{git_configured=>maps:get(enabled,Git,false),delivery_configured=>maps:get(enabled,D,false),
        build_config_exists=>filelib:is_regular(BuildFile),
        builder_unit_installed=>filelib:is_regular("/etc/systemd/system/damage-ecai-build@.service"),
        maintenance_service_active=>maintenance_active(Git),
        signed_healthy_baseline=>healthy_baseline(D),
        request_key_present=>case private_bytes(maps:get(request_key_file,D,"/not-configured"),32) of
            {ok,_}->true;_->false end},
    Checks#{ready=>lists:all(fun(V)->V=:=true end,maps:values(Checks))}.
healthy_baseline(D)->
    try
        {ok,G}=ecai_autonomy_policy:active(),
        Root=maps:get(release_root,maps:get(scope,G)),
        Selector=maps:get(selector,D,filename:join(filename:dirname(Root),<<"current">>)),
        {ok,Target}=file:read_link(Selector),
        Id=unicode:characters_to_binary(filename:basename(Target)),
        true=byte_size(Id)=:=64,
        Out=maps:get(outbox,D),{ok,Names}=file:list_dir(Out),
        lists:any(fun(Name)->
            B=unicode:characters_to_binary(Name),
            case B of <<Request:64/binary,".receipt">> ->
                case erm_maintenance_agent:result(Request,Out,maps:get(request_key_file,D)) of
                    {ok,#{status:=Status,release_id:=Id}} when Status=:=healthy;Status=:=rolled_back->true;
                    _->false end;
                _->false end
        end,lists:sublist(lists:reverse(lists:sort(Names)),10000))
    catch _:_ ->false end.
maintenance_active(Git) ->
    try case ecai_autonomy_command:run(maps:get(systemctl,Git,<<"/usr/bin/systemctl">>),
         ["is-active","--quiet","damage-maintenance.service"],#{timeout_ms=>5000,max_output_bytes=>1024}) of
        {ok,_}->true;_->false end catch _:_ ->false end.

single_grant(Id)->case ecai_autonomy_policy:active() of
    {ok,#{id:=Id}}->ok;
    {error,no_active_grant}->ok;
    _->throw(different_active_grant_use_its_id)
end.

%% A saved quickstart profile is a preparation artifact, not the live authority.
%% Budget edits or a full-maintenance upgrade make that old recovery profile
%% stale. Reject it before writing startup flags/configuration or reinstalling
%% its original allowance. Explicit grant changes use the revision-aware UI.
current_recovery_profile(full,_)->ok;
current_recovery_profile(recovery,G)->
    case ecai_autonomy_policy:active() of
        {ok,Live}->
            case ecai_autonomy_policy:validate(Live) of
                {ok,G}->ok;
                _->throw(stale_recovery_profile)
            end;
        {error,no_active_grant}->ok;
        _->throw(stale_recovery_profile)
    end.

mode_grant_matches(full,_)->ok;
mode_grant_matches(recovery,G)->
    Actions=maps:get(actions,G),
    RecoveryOnly=lists:all(fun({A,Enabled})->
        not Enabled orelse lists:member(A,[inference_retry,inference_drain])
    end,maps:to_list(Actions)),
    case RecoveryOnly andalso maps:keys(maps:get(scope,G))=:=[node] of
        true->ok;
        false->throw(recovery_profile_must_only_authorize_inference_recovery)
    end.
live_configuration_matches(C) ->
    case whereis(ecai_autonomy_policy) of
        undefined->ok;
        _->lists:foreach(fun(K)->
            case application:get_env(ecai,K) of
                {ok,V}->case same_path(maps:get(K,C,undefined),V) of true->ok;false->throw({live_configuration_conflict,K}) end;
                undefined->throw({live_configuration_conflict,K})
            end
        end,[autonomy_state_root,autonomy_owner_token_file,autonomy_journal_signing_key_file]),ok
    end.
same_path(A,B) when (is_binary(A) orelse is_list(A)),(is_binary(B) orelse is_list(B))->
    filename:absname(unicode:characters_to_binary(A))=:=filename:absname(unicode:characters_to_binary(B));
same_path(A,B)->A=:=B.
configure_source(S)->
    case maps:find(runtime_repository_file,S) of
        {ok,File}->case file:consult(File) of
            {ok,[Config]} when is_map(Config)->case ecai_code_runtime_config:update(Config) of
                {ok,_}->ok;ok->ok;Error->throw({repository_configuration_failed,Error}) end;
            _->throw(invalid_repository_configuration)
        end;
        error->throw(repository_configuration_required)
    end.
read_config(File)->case file:consult(File) of
    {ok,[M]} when is_map(M)->{ok,M};
    {ok,[[{ecai,Pairs}]]} when is_list(Pairs)->{ok,maps:from_list(Pairs)};
    _->{error,invalid_coordinator_config}
end.
same_or_write(File,Term)->case file:read_link_info(File) of
    {error,enoent}->
        {ok,Io}=file:open(File,[write,binary,raw,exclusive]),
        try ok=file:change_mode(File,8#600),ok=file:write(Io,io_lib:format("~tp.~n",[Term])),ok=file:sync(Io)
        after file:close(Io) end;
    {ok,#file_info{type=regular,mode=M}} when M band 8#077=:=0->
        case file:consult(File) of {ok,[Term]}->ok;_->throw({setup_profile_changed,File}) end;
    _->throw(unsafe_setup_file)
end.
private_bytes(File,N)->case file:read_link_info(File) of
    {ok,#file_info{type=regular,mode=M,size=N}} when M band 8#077=:=0->file:read_file(File);
    _->{error,private_key_file_required}
end.
unwrap({ok,_}=R)->R;unwrap({error,R})->throw(R).
setup_guard(F)->try F() catch throw:R->{error,R};error:{badmatch,{error,R}}->{error,R};
    error:{badmatch,false}->{error,configuration_or_approval_mismatch};
    exit:{noproc,_}->{error,code_security_stack_not_running};
    _:_->{error,setup_failed} end.

profile(O) when is_map(O) ->
    try
        Repo=maps:get(repo_root,O),true=is_binary(Repo),absolute=filename:pathtype(Repo),
        BuildFile=maps:get(builder_config,O),{ok,[Build]}=file:consult(BuildFile),
        Git=maps:get(git,Build),
        Remote=maps:get(remote,O,<<"origin">>),
        {ok,URL0}=ecai_autonomy_command:run(Git,["remote","get-url","--push",Remote],#{cwd=>Repo}),
        {ok,Ref0}=ecai_autonomy_command:run(Git,["symbolic-ref","HEAD"],#{cwd=>Repo}),
        URL=string:trim(URL0),Ref=string:trim(Ref0),
        true=ecai_autonomy_git:valid_ref(Ref),
        Id=maps:get(id,O,<<"owner-local-maintenance">>),
        HasNFT=maps:is_key(nft,O),
        Scope0=#{node=>atom_to_binary(node(),utf8),repo_root=>Repo,remote_url=>URL,
            review_prefix=>maps:get(review_prefix,O,<<"refs/heads/ecai/autonomy/">>),
            canonical_ref=>Ref,release_root=>maps:get(release_root,O)},
        Scope=case HasNFT of true->Scope0#{nft=>maps:get(scope,maps:get(nft,O))};false->Scope0 end,
        NFT=maps:without([scope],maps:get(nft,O,#{})),
        Limits0=#{daily_actions=>100,inference_retry_daily=>10,inference_retry_per_incident=>1,
            repair_per_incident=>2,build_patch_per_incident=>2,activate_release_per_incident=>1},
        Limits=case HasNFT of true->Limits0#{mint_release_daily_fee_aettos=>
            maps:get(daily_fee_aettos,maps:get(nft,O))};false->Limits0 end,
        Grant=#{id=>Id,owner=>maps:get(owner,O),enabled=>true,
            expires_at_ms=>erlang:system_time(millisecond)+maps:get(valid_days,O,30)*86400000,
            scope=>Scope,limits=>Limits,
            actions=>#{inference_retry=>true,inference_drain=>true,repair=>true,
                build_patch=>true,push_review=>true,promote=>true,sync_repository=>true,
                seal_release=>true,activate_release=>true,rollback=>true,
                publish_package=>HasNFT,mint_release=>HasNFT},
            recovery=>#{enabled=>true,provider_nodes=>maps:get(provider_nodes,O,[<<"ollama_pro">>]),
                accept_duplicate_inference_cost=>true,drain_orphans=>true,
                max_per_run=>5,max_attempts_per_receipt=>2,min_retry_age_ms=>600000,
                drain_timeout_ms=>900000,poll_interval_ms=>1000},
            build=>#{recipe_sha256=>ecai_autonomy_builder:recipe_hash(Build),
                     run_ct=>maps:get(run_ct,O,true)},
            deployment=>#{environment=>maps:get(environment,O,<<"local">>),
                compatibility=>maps:get(compatibility,O),allow_anchor_pending=>true},
            nft=>NFT},
        ecai_autonomy_policy:validate(Grant)
    catch _:_->{error,incomplete_or_invalid_setup_options} end;
profile(_)->{error,invalid_setup_options}.

keys(Directory) ->
    %% Refuse an existing directory: no silent key rotation or overwrite.
    try
        absolute=filename:pathtype(Directory),
        ok=file:make_dir(Directory),ok=file:change_mode(Directory,8#700),
        {ReleasePub,ReleaseSeed}=crypto:generate_key(eddsa,ed25519),
        {JournalPub,JournalSeed}=crypto:generate_key(eddsa,ed25519),
        lists:foreach(fun({Name,Bytes})->
            File=filename:join(Directory,Name),
            {ok,Io}=file:open(File,[write,binary,raw,exclusive]),
            try ok=file:change_mode(File,8#600),ok=file:write(Io,Bytes),ok=file:sync(Io)
            after file:close(Io) end
        end,[{"owner.cap",crypto:strong_rand_bytes(32)},
             {"request.key",crypto:strong_rand_bytes(32)},
             {"release.key",ReleaseSeed},{"journal.key",JournalSeed}]),
        Public=#{release=>ReleasePub,journal=>JournalPub},
        ok=file:write_file(filename:join(Directory,"public-keys.config"),io_lib:format("~tp.~n",[Public]),[exclusive]),
        {ok,#{directory=>Directory,public_keys=>Public}}
    catch error:{badmatch,{error,eexist}}->{error,keys_directory_exists};
          _:_->{error,key_preparation_failed} end.

write_profile(File,Grant) ->
    case ecai_autonomy_policy:validate(Grant) of
        {ok,G} -> case file:open(File,[write,binary,raw,exclusive]) of
            {ok,Io}->try ok=file:change_mode(File,8#600),
                ok=file:write(Io,io_lib:format("~tp.~n",[G])),file:sync(Io)
                after file:close(Io) end;
            Error->Error
        end;
        Error->Error
    end.
