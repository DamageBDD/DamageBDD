%% Resolve once, write matching configs. This module prepares a private bundle;
%% it never installs a grant, starts host services or publishes anything.
-module(ecai_autonomy_configure).
-include_lib("kernel/include/file.hrl").
-export([prepare/1, authorization/1, inspect/1]).

prepare(O) when is_map(O) -> guarded(fun() ->
    R=resolve(O),Out=path(maps:get(output_dir,R)),
    case file:read_link_info(Out) of
        {error,enoent}->prepare_new(Out,R);
        {ok,#file_info{type=directory}}->
            {ok,M}=read_manifest(Out),
            need(maps:get(input_digest,M)=:=input_digest(R),configuration_changed),
            verify_files(Out,M),{ok,maps:get(summary,M)};
        _->fail(unsafe_output_directory)
    end
end);
prepare(_)->{error,invalid_options}.

inspect(Dir) -> guarded(fun()->
    Out=absolute(Dir),{ok,M}=read_manifest(Out),verify_files(Out,M),{ok,maps:get(summary,M)}
end).

%% Generate the external ceiling only AFTER the real authority accepted the
%% exact prepared profile. No guessed revision and no root-owned file writes.
authorization(Dir) -> guarded(fun()->
    Out=absolute(Dir),{ok,M}=read_manifest(Out),verify_files(Out,M),
    S=maps:get(summary,M),{ok,[Prepared]}=file:consult(maps:get(grant_file,S)),
    {ok,Live}=unwrap(ecai_autonomy_policy:get(maps:get(id,Prepared))),
    {ok,Normalized}=unwrap(ecai_autonomy_policy:validate(Live)),
    need(Normalized=:=Prepared,approved_profile_differs),
    need(maps:get(enabled,Live,false),grant_not_enabled),
    Expiry=maps:get(expires_at_ms,Live),need(Expiry>erlang:system_time(millisecond),grant_expired),
    A=#{enabled=>true,grant_id=>maps:get(id,Live),grant_revision=>maps:get(revision,Live),expires_at_ms=>Expiry},
    File=filename:join(Out,"authorization.term"),
    ok=replace_private(File,term_to_binary(A,[deterministic])),
    {ok,[[{erm,[{maintenance,Maintenance}]}]]}=file:consult(maps:get(maintenance_file,S)),
    EnabledFile=filename:join(Out,"maintenance-enabled.config"),
    ok=replace_private(EnabledFile,iolist_to_binary(io_lib:format("~tp.~n",
        [[{erm,[{maintenance,Maintenance#{enabled=>true}}]}]]))),
    {ok,#{file=>bin(File),install_to=><<"/etc/damage-maintenance/authorization.term">>,
          maintenance_file=>bin(EnabledFile),maintenance_install_to=><<"/etc/damage-maintenance/sys.config">>,
          grant_id=>maps:get(id,Live),grant_revision=>maps:get(revision,Live),expires_at_ms=>Expiry}}
end).

resolve(O) ->
    Out=bin(absolute(required(output_dir,O))),
    Source=bin(absolute(option(source_repo,O,fun default_repository/0))),
    need(filelib:is_dir(Source),source_repository_missing),
    Git=executable(git,O,"git"),Rebar=executable(rebar3,O,"rebar3"),
    Erl=executable(erl,O,"erl"),Tar=executable(tar,O,"tar"),
    User=bin(option(coordinator_user,O,fun()->trim(command("/usr/bin/id",["-un"],undefined)) end)),
    need(unix_identity(User),invalid_coordinator_user),
    need(trim(command("/usr/bin/id",["-u",User],undefined))=/=<<"0">>,unprivileged_coordinator_required),
    Group=trim(command("/usr/bin/id",["-gn",User],undefined)),need(unix_identity(Group),invalid_coordinator_group),
    need(filelib:is_regular(filename:join(filename:dirname(Erl),"erlc")),development_erlang_required),
    Remote=maps:get(remote,O,<<"origin">>),
    need(is_binary(Remote) andalso re:run(Remote,<<"^[A-Za-z0-9][A-Za-z0-9._/-]*$">>,[{capture,none}])=:=match,invalid_remote),
    URL=trim(command(Git,["remote","get-url","--push",Remote],Source)),
    need(safe_url(URL),credential_in_remote_url),
    Ref=trim(command(Git,["symbolic-ref","--quiet","HEAD"],Source)),
    need(ecai_autonomy_git:valid_ref(Ref),canonical_branch_required),
    Commit=trim(command(Git,["rev-parse","HEAD"],Source)),
    Dirty=command(Git,["status","--porcelain"],Source)=/=<<>>,
    Platform=probe_platform(Erl),
    RebarVersion=trim(command(Rebar,["--version"],Source)),
    C=compatibility(required(compatibility,O)),
    DataSchema=maps:get(data_schema,O,maps:get(data_schema_min,C)),
    need(is_integer(DataSchema) andalso DataSchema>=maps:get(data_schema_min,C) andalso
         DataSchema=<maps:get(data_schema_max,C),invalid_data_schema),
    need(maps:is_key(data_schema,O) orelse maps:get(data_schema_min,C)=:=maps:get(data_schema_max,C),current_data_schema_required),
    URLHealth=required(version_url,O),need(local_url(URLHealth),local_version_url_required),
    Providers=option(provider_nodes,O,fun providers/0),
    need(is_list(Providers) andalso Providers=/=[] andalso lists:all(fun identifier/1,Providers),enabled_provider_required),
    Days=maps:get(valid_days,O,30),need(is_integer(Days) andalso Days>=1 andalso Days=<365,invalid_validity),
    Service=maps:get(service,O,<<"damage.service">>),
    need(is_binary(Service) andalso re:run(Service,<<"^[A-Za-z0-9_.@-]+[.]service$">>,[{capture,none}])=:=match,invalid_service_name),
    State=bin(absolute(option(state_root,O,fun default_state/0))),
    Existing=case maps:find(existing_key_directory,O) of
        {ok,K}->bin(absolute(K));error->undefined end,
    Cap=case maps:find(owner_token_file,O) of {ok,P}->bin(absolute(P));error->undefined end,
    #{output_dir=>Out,source_repo=>Source,source_commit=>Commit,source_dirty=>Dirty,
      git=>Git,rebar3=>Rebar,erl=>Erl,tar=>Tar,remote=>Remote,remote_url=>URL,canonical_ref=>Ref,
      platform=>Platform,rebar_version=>RebarVersion,compatibility=>C,data_schema=>DataSchema,
      version_url=>URLHealth,version_commit_key=>maps:get(version_commit_key,O,<<"commit_hash">>),
      provider_nodes=>lists:usort(Providers),state_root=>State,
      owner=>maps:get(owner,O,User),id=>maps:get(id,O,<<"owner-local-maintenance">>),
      coordinator_user=>User,coordinator_group=>Group,
      node=>atom_to_binary(node(),utf8),valid_days=>Days,run_ct=>maps:get(run_ct,O,true),
      profile=>maps:get(profile,O,<<"prod">>),release_dir=>maps:get(release_dir,O,<<"_build/prod/rel/damage">>),
      release_root=>bin(absolute(maps:get(release_root,O,<<"/opt/damage/releases">>))),
      selector=>bin(absolute(maps:get(selector,O,<<"/opt/damage/current">>))),
      build_spool=>bin(absolute(maps:get(build_spool,O,<<"/var/lib/damage-autonomy/builds">>))),
      rebar_cache=>bin(absolute(maps:get(rebar_cache,O,<<"/opt/damage-toolchain/rebar-cache">>))),
      build_home=>bin(absolute(maps:get(build_home,O,<<"/var/lib/damage-autonomy/build-home">>))),
      service=>Service,existing_key_directory=>Existing,
      owner_token_file=>Cap,nft=>maps:get(nft,O,undefined)}.

prepare_new(Out,R) ->
    ok=filelib:ensure_dir(Out),
    Stage=Out++".pending-"++integer_to_list(erlang:unique_integer([positive,monotonic])),
    ok=file:make_dir(Stage),ok=file:change_mode(Stage,8#700),
    try
        Repo=filename:join(Out,"source"),TempRepo=filename:join(Stage,"source"),
        Git=maps:get(git,R),Source=maps:get(source_repo,R),
        _=command(Git,["clone","--no-hardlinks","--no-local","--no-checkout","--",Source,TempRepo],Source),
        <<"refs/heads/",Branch/binary>>=maps:get(canonical_ref,R),
        _=command(Git,["checkout","-B",Branch,maps:get(source_commit,R)],TempRepo),
        _=command(Git,["remote","set-url","origin",maps:get(remote_url,R)],TempRepo),
        {Keys,Public,ExternalKeys}=prepare_keys(Stage,Out,R),
        Build=build_config(R),
        Grant=grant(R,bin(Repo),Build),
        Coordinator=coordinator(R,bin(Repo),Keys,Public),
        Maintenance=maintenance(R,Public),
        Runtime=#{repository=>#{working_root=>bin(Repo),remote=><<"origin">>,branch=>Branch},
                  learning=>#{enabled=>true,branches=>[Branch],require_clean_worktree=>true},
                  review=>#{repo_root=>bin(Repo),remote=><<"origin">>}},
        Files=[{"build.config",Build},{"owner-grant.config",Grant},
               {"coordinator.config",[{ecai,Coordinator}]},{"maintenance.config",[{erm,[{maintenance,Maintenance}]}]},
               {"erm.config",[{erm,[{autonomy_damage_node,node()}]}]},
               {"runtime-repository.config",Runtime}],
        lists:foreach(fun({Name,Term})->write_term(filename:join(Stage,Name),Term) end,Files),
        Units=write_units(Stage,R),
        Install=install_map(Out,Keys,Units,R),write_term(filename:join(Stage,"install-map.config"),Install),
        Names=[N||{N,_}<-Files]++Units++["install-map.config"]++
            case ExternalKeys of []->["keys/owner.cap","keys/request.key","keys/release.key","keys/journal.key","keys/public-keys.config"];_->[] end,
        S=#{mode=>full,output_dir=>bin(Out),managed_repo=>bin(Repo),node=>maps:get(node,R),
            preparation_options=>preparation_options(R),source_repo=>maps:get(source_repo,R),
            grant_id=>maps:get(id,R),grant_file=>bin(filename:join(Out,"owner-grant.config")),
            coordinator_file=>bin(filename:join(Out,"coordinator.config")),
            owner_token_file=>maps:get(owner,Keys),key_directory=>bin(filename:dirname(maps:get(owner,Keys))),
            runtime_repository_file=>bin(filename:join(Out,"runtime-repository.config")),
            maintenance_file=>bin(filename:join(Out,"maintenance.config")),
            build_file=>bin(filename:join(Out,"build.config")),
            install_map_file=>bin(filename:join(Out,"install-map.config")),
            platform=>maps:get(platform,R),provider_nodes=>maps:get(provider_nodes,R),
            coordinator_user=>maps:get(coordinator_user,R),coordinator_group=>maps:get(coordinator_group,R),
            directory_plan=>directory_plan(R,bin(Out)),
            source_commit=>maps:get(source_commit,R),source_dirty=>maps:get(source_dirty,R),
            source_changes_included=>false,ready_to_authorize=>false,
            blocked_on=>[host_service_install,build_dependency_cache,known_good_baseline,owner_grant]},
        M=#{schema=>1,input_digest=>input_digest(R),summary=>S,
            files=>[{bin(N),file_digest(filename:join(Stage,N))}||N<-Names],
            external_keys=>[{bin(P),file_digest(P)}||P<-ExternalKeys]},
        write_term(filename:join(Stage,"setup-manifest.config"),M),
        need(file:read_link_info(Out)=:={error,enoent},output_created_concurrently),
        ok=file:rename(Stage,Out),{ok,S}
    catch Class:Why:Stack -> _=file:del_dir_r(Stage),erlang:raise(Class,Why,Stack) end.

%% Stable resolved defaults let setup:full/1 be repeated after enabling has
%% changed the runtime repository and key paths. Explicit new caller options
%% still override these and are checked by the existing input digest.
preparation_options(R)->
    Keys=[output_dir,source_repo,git,rebar3,erl,tar,remote,compatibility,data_schema,
          version_url,version_commit_key,provider_nodes,state_root,owner,id,
          coordinator_user,valid_days,run_ct,profile,release_dir,release_root,
          selector,build_spool,rebar_cache,build_home,service,
          existing_key_directory,owner_token_file,nft],
    maps:filter(fun(_K,V)->V=/=undefined end,maps:with(Keys,R)).

prepare_keys(Stage,Out,R) ->
    case maps:get(existing_key_directory,R) of
        undefined ->
            Temp=filename:join(Stage,"keys"),{ok,Info}=unwrap(ecai_autonomy_setup:keys(Temp)),
            ok=file:change_mode(filename:join(Temp,"public-keys.config"),8#600),
            case maps:get(owner_token_file,R) of
                undefined->ok;
                Cap->B=private_bytes(Cap,32,4096),ok=replace_private(filename:join(Temp,"owner.cap"),B)
            end,
            {key_paths(filename:join(Out,"keys")),maps:get(public_keys,Info),[]};
        Dir ->
            K=key_paths(Dir),
            _=private_bytes(maps:get(owner,K),32,4096),_=private_bytes(maps:get(request,K),32,32),
            RS=private_bytes(maps:get(release,K),32,32),JS=private_bytes(maps:get(journal,K),32,32),
            {RP,_}=crypto:generate_key(eddsa,ed25519,RS),{JP,_}=crypto:generate_key(eddsa,ed25519,JS),
            {K,#{release=>RP,journal=>JP},maps:values(K)}
    end.
key_paths(Dir)->#{owner=>bin(filename:join(Dir,"owner.cap")),request=>bin(filename:join(Dir,"request.key")),
                 release=>bin(filename:join(Dir,"release.key")),journal=>bin(filename:join(Dir,"journal.key"))}.

build_config(R) ->
    Path=filename:dirname(maps:get(erl,R))++":"++filename:dirname(maps:get(rebar3,R))++":/usr/bin:/bin",
    #{identity=><<"damage-build@",(maps:get(node,R))/binary>>,spool=>maps:get(build_spool,R),
      git=>bin(maps:get(git,R)),rebar3=>bin(maps:get(rebar3,R)),tar=>bin(maps:get(tar,R)),
      profile=>maps:get(profile,R),release_dir=>maps:get(release_dir,R),timeout_ms=>1700000,
      env=>[{"PATH",Path},{"HOME",path(maps:get(build_home,R))},
             {"REBAR_CACHE_DIR",path(maps:get(rebar_cache,R))}],platform=>maps:get(platform,R)}.

grant(R,Repo,Build) ->
    NFT0=maps:get(nft,R),HasNFT=NFT0=/=undefined,NFT=case HasNFT of true->maps:without([scope,daily_fee_aettos,chain],NFT0);false->#{} end,
    Scope0=#{node=>maps:get(node,R),repo_root=>Repo,remote_url=>maps:get(remote_url,R),
             review_prefix=><<"refs/heads/ecai/autonomy/">>,canonical_ref=>maps:get(canonical_ref,R),release_root=>maps:get(release_root,R)},
    Scope=case HasNFT of true->Scope0#{nft=>maps:get(scope,NFT0)};false->Scope0 end,
    Limits0=#{daily_actions=>100,inference_retry_daily=>10,inference_retry_per_incident=>1,
              repair_per_incident=>2,build_patch_per_incident=>2,activate_release_per_incident=>1},
    Limits=case HasNFT of true->Limits0#{mint_release_daily_fee_aettos=>maps:get(daily_fee_aettos,NFT0)};false->Limits0 end,
    G=#{id=>maps:get(id,R),owner=>maps:get(owner,R),enabled=>true,scope=>Scope,limits=>Limits,
        expires_at_ms=>erlang:system_time(millisecond)+maps:get(valid_days,R)*86400000,
        actions=>#{inference_retry=>true,inference_drain=>true,repair=>true,build_patch=>true,
            push_review=>true,promote=>true,sync_repository=>true,seal_release=>true,
            activate_release=>true,rollback=>true,publish_package=>HasNFT,mint_release=>HasNFT},
        recovery=>#{enabled=>true,provider_nodes=>maps:get(provider_nodes,R),accept_duplicate_inference_cost=>true,
            drain_orphans=>true,max_per_run=>5,max_attempts_per_receipt=>2,min_retry_age_ms=>600000,
            drain_timeout_ms=>900000,poll_interval_ms=>1000},
        build=>#{recipe_sha256=>ecai_autonomy_builder:recipe_hash(Build),run_ct=>maps:get(run_ct,R)},
        deployment=>#{environment=><<"local">>,compatibility=>maps:get(compatibility,R),allow_anchor_pending=>true},nft=>NFT},
    {ok,Validated}=unwrap(ecai_autonomy_policy:validate(G)),Validated.

coordinator(R,Repo,K,P) ->
    [{autonomy_enabled,true},{autonomy_state_root,maps:get(state_root,R)},
     {autonomy_interval_ms,30000},{autonomy_owner_token_file,maps:get(owner,K)},
     {autonomy_journal_signing_key_file,maps:get(journal,K)},{autonomy_journal_key_id,<<"owner-audit-key">>},
     {autonomy_trusted_release_keys,#{<<"owner-release-key">>=>maps:get(release,P)}},
     {autonomy_git,#{enabled=>true,state_root=>maps:get(state_root,R),git=>bin(maps:get(git,R)),
        systemctl=><<"/usr/bin/systemctl">>,builder_config=><<"/etc/damage-autonomy/build.config">>,
        remote=><<"origin">>,git_env=>[],build_wait_ms=>1900000,managed_repository=>Repo,sync_source_after_deploy=>true}},
     {autonomy_delivery,#{enabled=>true,selector=>maps:get(selector,R),incoming_root=><<"/var/spool/damage-maintenance/incoming">>,
        signing_key_id=><<"owner-release-key">>,signing_key_file=>maps:get(release,K),request_key_file=>maps:get(request,K),
        inbox=><<"/var/spool/damage-maintenance/inbox">>,outbox=><<"/var/spool/damage-maintenance/outbox">>}}] ++ nft_config(R).

nft_config(#{nft:=undefined})->[];
nft_config(#{nft:=N})->
    C=maps:get(chain,N),Scope=maps:get(scope,N),
    lists:foreach(fun(K)->V=maps:get(K,C),need(is_integer(V) andalso V>0,invalid_nft_chain_config) end,
        [confirmations,gas_limit,gas_price,tx_fee_aettos]),
    need(maps:get(tx_fee_aettos,C)+maps:get(gas_limit,C)*maps:get(gas_price,C)=<maps:get(max_fee_aettos,N),nft_fee_cap_too_small),
    [{release_nft,maps:merge(C,Scope#{enabled=>true})}].

maintenance(R,P) ->
    C=maps:get(compatibility,R),
    #{enabled=>false,state_root=><<"/var/lib/damage-maintenance">>,release_root=>maps:get(release_root,R),
      cache_root=><<"/var/lib/damage-maintenance/packages">>,incoming_root=><<"/var/spool/damage-maintenance/incoming">>,
      inbox=><<"/var/spool/damage-maintenance/inbox">>,outbox=><<"/var/spool/damage-maintenance/outbox">>,
      selector=>maps:get(selector,R),key_file=><<"/etc/damage-maintenance/request.key">>,
      authorization_file=><<"/etc/damage-maintenance/authorization.term">>,systemctl=><<"/usr/bin/systemctl">>,
      service=>maps:get(service,R),trusted_keys=>#{<<"owner-release-key">>=>maps:get(release,P)},
      runtime=>(maps:get(platform,R))#{data_schema=>maps:get(data_schema,R),config_schema=>maps:get(config_schema,C)},
      allow_initial_install=>false,poll_ms=>2000,service_timeout_ms=>30000,health_timeout_ms=>120000,
      monitor_window_ms=>300000,monitor_failure_threshold=>3,max_package_bytes=>4294967296,
      max_unpacked_bytes=>8589934592,max_files=>200000,
      health_checks=>[#{kind=>version,url=>maps:get(version_url,R),commit_key=>maps:get(version_commit_key,R),status=>200}]}.

write_units(Stage,R) ->
    %% Templates are trusted application files, never candidate command text.
    Paths=[{"damage-ecai-build@.service",ecai,"autonomy/damage-ecai-build@.service"},
           {"damage-ecai-build.conf",ecai,"autonomy/damage-ecai-build.conf"},
           {"ecai-autonomy-build.rules",ecai,"autonomy/ecai-autonomy-build.rules"},
           {"damage-maintenance.service",erm,"maintenance/damage-maintenance.service"},
           {"damage-service.example.conf",erm,"maintenance/damage-service.example.conf"}],
    lists:foreach(fun({Name,App,Rel})->
        {ok,B}=file:read_file(priv_file(App,Rel)),
        Rendered=render_unit(B,R),
        write_bytes(filename:join(Stage,Name),Rendered,8#600)
    end,Paths),[N||{N,_,_}<-Paths].

render_unit(B,R) ->
    Root=unit_path(maps:get(release_root,R)),Selector=unit_path(maps:get(selector,R)),
    Spool=unit_path(maps:get(build_spool,R)),
    User=maps:get(coordinator_user,R),Group=maps:get(coordinator_group,R),
    Pairs=[{<<"/usr/bin/erl ">>,<<(bin(maps:get(erl,R)))/binary," ">>},
           {<<"/var/lib/damage-autonomy/builds">>,Spool},
           {<<"/opt/damage/releases">>,Root},{<<"/opt/damage/current">>,Selector},
           {<<"\nUser=damage\n">>,<<"\nUser=",User/binary,"\n">>},
           {<<"\nGroup=damage\n">>,<<"\nGroup=",Group/binary,"\n">>},
           {<<"subject.user === \"damage\"">>,<<"subject.user === \"",User/binary,"\"">>},
           {<<"ReadWritePaths=/var/lib/damage-maintenance /var/spool/damage-maintenance /opt/damage">>,
            <<"ReadWritePaths=/var/lib/damage-maintenance /var/spool/damage-maintenance ",Root/binary," ",
              (bin(filename:dirname(Selector)))/binary>>}],
    lists:foldl(fun({From,To},Acc)->binary:replace(Acc,From,To,[global]) end,B,Pairs).
unit_path(P)->B=bin(P),need(re:run(B,<<"^/[A-Za-z0-9_./+-]+$">>,[{capture,none}])=:=match,unsafe_service_path),B.

install_map(Out,K,Units,R) ->
    UnitTargets=#{"damage-ecai-build@.service"=>"/etc/systemd/system/damage-ecai-build@.service",
      "damage-ecai-build.conf"=>"/etc/tmpfiles.d/damage-ecai-build.conf",
      "ecai-autonomy-build.rules"=>"/etc/polkit-1/rules.d/60-ecai-autonomy-build.rules",
      "damage-maintenance.service"=>"/etc/systemd/system/damage-maintenance.service",
      "damage-service.example.conf"=>"/etc/systemd/system/"++path(maps:get(service,R))++".d/autonomy.conf"},
    [#{source=>bin(filename:join(Out,N)),target=>bin(maps:get(N,UnitTargets)),mode=>8#644,owner=><<"root">>}||N<-Units]++
    [#{source=>bin(filename:join(Out,"build.config")),target=><<"/etc/damage-autonomy/build.config">>,mode=>8#644,owner=><<"root">>},
     #{source=>bin(filename:join(Out,"maintenance.config")),target=><<"/etc/damage-maintenance/sys.config">>,mode=>8#600,owner=><<"root">>},
     #{source=>maps:get(request,K),target=><<"/etc/damage-maintenance/request.key">>,mode=>8#600,owner=><<"root">>}].

directory_plan(R,Out) ->
    User=maps:get(coordinator_user,R),Group=maps:get(coordinator_group,R),
    [#{path=>Out,owner=>User,group=>Group,mode=>8#700},
     #{path=>maps:get(state_root,R),owner=>User,group=>Group,mode=>8#700},
     #{path=>maps:get(build_spool,R),owner=>User,group=><<"damage-autonomy-build">>,mode=>8#2770},
     #{path=>maps:get(build_home,R),owner=><<"damage-build">>,group=><<"damage-autonomy-build">>,mode=>8#750},
     #{path=><<"/var/spool/damage-maintenance/incoming">>,owner=>User,group=>Group,mode=>8#700},
     #{path=><<"/var/spool/damage-maintenance/inbox">>,owner=>User,group=>Group,mode=>8#700},
     #{path=><<"/var/spool/damage-maintenance/outbox">>,owner=><<"root">>,group=>Group,mode=>8#750}].

probe_platform(Erl) ->
    Expr="P = #{os => atom_to_binary(element(2,os:type()),utf8),arch => list_to_binary(erlang:system_info(system_architecture)),otp => list_to_binary(erlang:system_info(otp_release)),nif_abi => list_to_binary(erlang:system_info(nif_version))}, io:format(\"ECAI_PLATFORM=~s~n\",[base64:encode(term_to_binary(P))]), halt().",
    B=command(Erl,["+S","1:1","-noshell","-noinput","-eval",Expr],undefined),
    Lines=binary:split(B,<<"\n">>,[global]),
    [Encoded]=[V||<<"ECAI_PLATFORM=",V/binary>><-Lines],
    P=binary_to_term(base64:decode(Encoded),[safe]),
    need(is_map(P) andalso lists:sort(maps:keys(P))=:=lists:sort([os,arch,otp,nif_abi]),invalid_toolchain_probe),P.
compatibility(C) when is_map(C) ->
    Min=maps:get(data_schema_min,C),Max=maps:get(data_schema_max,C),Config=maps:get(config_schema,C),
    need(is_integer(Min) andalso Min>=0 andalso is_integer(Max) andalso Max>=Min andalso
         is_integer(Config) andalso Config>=0,invalid_compatibility),
    #{data_schema_min=>Min,data_schema_max=>Max,config_schema=>Config};
compatibility(_)->fail(compatibility_required).

default_repository() -> try maps:get(working_root,ecai_code_runtime_config:repository_config()) catch _:_ -> undefined end.
default_state() -> case ecai_autonomy_store:root(#{}) of {ok,P}->P;_->fail(state_root_required) end.
providers() -> try [maps:get(id,N)||N<-maps:get(nodes,ecai_ollama_pool:status()),maps:get(enabled,N,false)] catch _:_ -> [] end.
executable(Key,O,Name) ->
    P=case maps:find(Key,O) of {ok,V}->absolute(V);error->case os:find_executable(Name) of false->fail({tool_required,Key});Found->absolute(Found) end end,
    need(re:run(bin(P),<<"^/[A-Za-z0-9_./+-]+$">>,[{capture,none}])=:=match,unsafe_tool_path),
    case file:read_file_info(P) of {ok,#file_info{type=regular,mode=M}} when M band 8#111=/=0->P;_->fail({tool_not_executable,Key}) end.
command(Exe,Args,undefined)->command_result(ecai_autonomy_command:run(Exe,Args,#{timeout_ms=>60000}));
command(Exe,Args,Cwd)->command_result(ecai_autonomy_command:run(Exe,Args,#{cwd=>Cwd,timeout_ms=>60000})).
command_result({ok,B})->B;command_result(_)->fail(local_discovery_command_failed).
safe_url(B)->identifier(B) andalso not lists:any(fun(P)->binary:match(B,P)=/=nomatch end,[<<"\n">>,<<"\r">>]) andalso
    case try uri_string:parse(B) catch throw:Thrown->Thrown; _:_ -> invalid_uri end of
        #{userinfo:=_}->false;_->true end.
local_url(B)->is_binary(B) andalso (binary:match(B,<<"http://127.0.0.1:">>)=:={0,17} orelse
                                      binary:match(B,<<"http://localhost:">>)=:={0,17}) andalso
    case try uri_string:parse(B) catch throw:Thrown->Thrown; _:_ -> invalid_uri end of
        #{port:=P,path:=Path} when is_integer(P),P>0,P<65536,is_binary(Path)->true;_->false end.
identifier(B)->is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)<4096 andalso binary:match(B,<<0>>)=:=nomatch.
unix_identity(B)->is_binary(B) andalso re:run(B,<<"^[A-Za-z_][A-Za-z0-9_.-]*[$]?$">>,[{capture,none}])=:=match.
absolute(P) when is_binary(P);is_list(P) ->
    L=path(P),need(filename:pathtype(L)=:=absolute andalso not lists:member("..",filename:split(L)),absolute_path_required),L;
absolute(_)->fail(absolute_path_required).
required(K,O)->case maps:find(K,O) of {ok,V}->V;error->fail({required_option,K}) end.
option(K,O,F)->case maps:find(K,O) of {ok,V}->V;error->F() end.
priv_file(App,Rel) ->
    case code:priv_dir(App) of
        {error,bad_name}->
            %% Unit tests and development shells may load BEAMs without .app.
            Key=case App of ecai->autonomy_ecai_priv_dir;erm->autonomy_erm_priv_dir end,
            case application:get_env(ecai,Key) of {ok,Dir}->filename:join(Dir,Rel);_->fail({application_priv_unavailable,App}) end;
        Dir->filename:join(Dir,Rel)
    end.
write_term(File,T)->write_bytes(File,iolist_to_binary(io_lib:format("~tp.~n",[T])),8#600).
write_bytes(File,B,Mode)->{ok,Io}=file:open(File,[write,binary,raw,exclusive]),
    try ok=file:change_mode(File,Mode),ok=file:write(Io,B),ok=file:sync(Io) after file:close(Io) end.
replace_private(File,B)->
    case file:read_link_info(File) of {error,enoent}->ok;{ok,#file_info{type=regular}}->ok;_->fail(unsafe_generated_file) end,
    Tmp=path(File)++".new-"++integer_to_list(erlang:unique_integer([positive])),
    write_bytes(Tmp,B,8#600),file:rename(Tmp,File).
private_bytes(P,Min,Max)->case file:read_link_info(P) of
    {ok,#file_info{type=regular,mode=M,size=S}} when M band 8#077=:=0,S>=Min,S=<Max->{ok,B}=file:read_file(P),B;
    _->fail(unsafe_existing_key_file) end.
read_manifest(Out)->case file:consult(filename:join(Out,"setup-manifest.config")) of
    {ok,[#{schema:=1}=M]}->{ok,M};_->fail(incomplete_setup_directory) end.
verify_files(Out,M)->
    lists:foreach(fun({N,H})->
        File=filename:join(Out,path(N)),
        case file:read_link_info(File) of {ok,#file_info{type=regular,mode=Mode}} when Mode band 8#077=:=0->ok;
                                        _->fail(unsafe_generated_file) end,
        need(file_digest(File)=:=H,generated_file_changed)
    end,maps:get(files,M)),
    lists:foreach(fun({P,H})->_=private_bytes(P,32,4096),need(file_digest(P)=:=H,existing_key_changed) end,maps:get(external_keys,M)),ok.
file_digest(P)->case file:read_link_info(P) of {ok,#file_info{type=regular}}->{ok,B}=file:read_file(P),digest(B);_->fail(generated_file_missing) end.
input_digest(R)->digest(maps:without([source_commit,source_dirty],R)).
digest(T)->string:lowercase(binary:encode_hex(crypto:hash(sha256,term_to_binary(T,[deterministic])))).
trim(B)->unicode:characters_to_binary(string:trim(B)).
bin(B) when is_binary(B)->B;bin(L) when is_list(L)->unicode:characters_to_binary(L).
path(B) when is_binary(B)->binary_to_list(B);path(L) when is_list(L)->L.
need(true,_)->ok;need(false,R)->fail(R).
fail(R)->throw({autonomy_configure,R}).
unwrap({ok,_}=R)->R;unwrap({error,R})->fail(R).
guarded(F)->try F() catch throw:{autonomy_configure,R}->{error,R};error:{badkey,K}->{error,{required_option,K}};
    error:{badmatch,{error,R}}->{error,R};_ :_->{error,configuration_preparation_failed} end.
