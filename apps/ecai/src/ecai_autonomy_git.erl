%% Standing-policy publication is separate from the human review approval path.
%% Every build is a detached clone, and every publication has a durable exact OID.
-module(ecai_autonomy_git).
-include_lib("kernel/include/file.hrl").
-export([run/3, reconcile/3, sync_repository/2, protected_path/2, valid_ref/1]).

run(Review, Grant, Workflow) when is_map(Review), is_map(Grant), is_binary(Workflow) ->
    Lock = {{?MODULE, Workflow}, self()},
    case global:set_lock(Lock, [node()], 0) of
        true ->
            try execute(Review, Grant, Workflow)
            catch throw:Why -> {error, Why}; Class:Why -> {error, {pipeline_failed, Class, Why}}
            after global:del_lock(Lock, [node()]) end;
        false -> {error, workflow_busy}
    end;
run(_, _, _) -> {error, invalid_workflow}.

reconcile(Review, Grant, Workflow) -> run(Review, Grant, Workflow).


%% Update only the owner-designated clean learning checkout after deployment.
%% The ordinary operator/development checkout is never implicitly selected.
sync_repository(Grant, Workflow) when is_map(Grant), is_binary(Workflow) ->
    Lock={{?MODULE,source_sync},self()},
    case global:set_lock(Lock,[node()],0) of
        true ->
            try do_sync_repository(Grant,Workflow)
            catch throw:Why->{error,Why}; Class:Why->{error,{source_sync_failed,Class,Why}}
            after global:del_lock(Lock,[node()]) end;
        false -> {error,repository_sync_busy}
    end;
sync_repository(_,_) -> {error,invalid_workflow}.

do_sync_repository(Grant,Workflow) ->
    Config=application:get_env(ecai,autonomy_git,#{}),
    true_or(maps:get(enabled,Config,false) andalso
            maps:get(sync_source_after_deploy,Config,false),repository_sync_not_configured),
    Scope=maps:get(scope,Grant), Repo=absolute(maps:get(repo_root,Scope)),
    true_or(maps:get(node,Scope)=:=atom_to_binary(node(),utf8),wrong_execution_node),
    true_or(maps:get(managed_repository,Config,undefined)=:=bin(Repo),
            dedicated_managed_repository_required),
    Ref=maps:get(canonical_ref,Scope),true_or(valid_ref(Ref),invalid_canonical_ref),
    Remote=maps:get(remote_url,Scope),Job=hash(<<"source-sync:",Workflow/binary>>),
    Root=absolute(maps:get(state_root,Config)),
    Dir=filename:join([Root,"git","source-sync",str(Job)]),
    ok=filelib:ensure_dir(filename:join(Dir,"state.term")),ok=file:change_mode(Dir,8#700),
    Context=#{workflow_id=>Workflow,incident_id=>Workflow,node=>maps:get(node,Scope),
              repo_root=>bin(Repo),remote_url=>Remote,ref=>Ref},
    C=#{config=>Config,grant=>Grant,workflow=>Workflow,context=>Context,
        repo=>Repo,remote=>Remote,dir=>Dir,job=>Job},
    true_or(trim(must_git(C,Repo,["remote","get-url","--push",maps:get(remote,Config,<<"origin">>)]))
        =:=Remote,remote_url_changed),
    ensure_sync_checkout(C,Ref),
    %% Freeze the target before reserving authority or moving the working tree.
    State=case read_state(Dir) of
        absent ->
            Target=case remote_oid(C,Ref) of
                {ok,Oid}->Oid; Other->throw({source_remote_unknown,Other}) end,
            New=#{stage=>sync_prepared,target_commit=>Target,remote_url=>Remote,
                  canonical_ref=>Ref,repo_root=>bin(Repo)},
            save(C,New),New;
        {ok,Existing}->
            true_or(maps:get(remote_url,Existing)=:=Remote andalso
                    maps:get(canonical_ref,Existing)=:=Ref andalso
                    maps:get(repo_root,Existing)=:=bin(Repo),sync_checkpoint_scope_changed),
            Existing
    end,
    TargetCommit=maps:get(target_commit,State),
    Extra=#{target_commit=>TargetCommit},
    check(C,sync_repository,Extra),
    case trim(must_git(C,Repo,["rev-parse","HEAD"])) of
        TargetCommit -> ok;
        Before ->
            PrivateRef= <<"refs/ecai/autonomy/sync/",Job/binary>>,
            reserve(C,sync_repository,Extra),
            event(C,#{type=>source_sync_intent,base_commit=>Before,commit=>TargetCommit,ref=>Ref}),
            _=must_git(C,Repo,["fetch","--no-tags","--no-write-fetch-head","--",Remote,
                              <<Ref/binary,":",PrivateRef/binary>>]),
            Fetched=trim(must_git(C,Repo,["rev-parse",PrivateRef])),
            true_or(Fetched=:=TargetCommit,source_remote_advanced_during_sync),
            ensure_sync_checkout(C,Ref),
            true_or(trim(must_git(C,Repo,["rev-parse","HEAD"]))=:=Before,
                    managed_repository_changed_during_sync),
            check(C,sync_repository,Extra),
            _=must_git(C,Repo,["merge","--ff-only","--no-edit",TargetCommit]),
            true_or(trim(must_git(C,Repo,["rev-parse","HEAD"]))=:=TargetCommit,source_sync_oid_mismatch)
    end,
    ensure_sync_checkout(C,Ref),
    event(C,#{type=>source_sync_completed,commit=>TargetCommit,ref=>Ref}),
    save(C,State#{stage=>synced}),
    Refresh=refresh_learner(Repo),
    event(C,#{type=>source_learning_refresh,commit=>TargetCommit,result=>Refresh}),
    {ok,TargetCommit}.

ensure_sync_checkout(C,Ref) ->
    Repo=maps:get(repo,C),
    true_or(trim(must_git(C,Repo,["symbolic-ref","--quiet","HEAD"]))=:=Ref,
            managed_repository_branch_mismatch),
    true_or(must_git(C,Repo,["status","--porcelain","--untracked-files=all"])=:= <<>>,
            dirty_managed_repository).

refresh_learner(Repo) ->
    case whereis(ecai_codebase_learner) of
        Pid when is_pid(Pid) ->
            try
                Runtime=ecai_code_runtime_config:repository_config(),
                case absolute(maps:get(working_root,Runtime))=:=Repo of
                    true -> ecai_codebase_learner:learn_now(), requested;
                    false -> repository_not_configured_for_learning
                end
            catch _:_ -> learner_configuration_unavailable end;
        undefined -> learner_not_running
    end.

execute(Review, Grant, Workflow) ->
    Config = application:get_env(ecai, autonomy_git, #{}),
    true_or(maps:get(enabled, Config, false), autonomy_git_not_configured),
    Scope = maps:get(scope, Grant),
    true_or(maps:get(node,Scope) =:= atom_to_binary(node(),utf8), wrong_execution_node),
    Repo = absolute(maps:get(repo_root, Scope)),
    Remote = maps:get(remote_url, Scope),
    Prefix = maps:get(review_prefix, Scope),
    Base = maps:get(base_commit, Review), Patch = maps:get(patch, Review),
    Sha = maps:get(patch_sha256, Review),
    true_or(valid_oid(Base) andalso is_binary(Patch) andalso byte_size(Patch) =< 524288,
            invalid_review),
    true_or(hash(Patch) =:= Sha, patch_digest_mismatch),
    true_or(ecai_patch_verifier:validate_patch(Patch) =:= ok, invalid_patch),
    Job = hash(<<Workflow/binary, 0, Sha/binary>>),
    Ref = <<Prefix/binary, Job/binary>>,
    true_or(valid_ref(Ref), invalid_review_ref),
    Root = absolute(maps:get(state_root, Config)),
    Dir = filename:join([Root, "git", str(Job)]),
    ok = filelib:ensure_dir(filename:join(Dir, "state.term")),
    ok = file:change_mode(Dir, 8#700),
    Incident = maps:get(fingerprint,Review,undefined),
    true_or(is_binary(Incident) andalso byte_size(Incident)>0,stable_incident_fingerprint_required),
    Context = #{workflow_id => Workflow, incident_id => Incident,
                node => maps:get(node, Scope), repo_root => bin(Repo),
                remote_url => Remote, ref => Ref},
    Canonical = maps:get(canonical_ref, Scope, undefined),
    C = #{config => Config, grant => Grant, workflow => Workflow, context => Context,
          repo => Repo, remote => Remote, ref => Ref, canonical => Canonical,
          dir => Dir, job => Job, review => Review},
    Checkpoint = read_state(Dir),
    State = case Checkpoint of
        absent -> prepare(C, Base, Sha, Patch);
        {ok, Saved} ->
            true_or(maps:get(base_commit, Saved) =:= Base andalso
                    maps:get(patch_sha256, Saved) =:= Sha andalso
                    maps:get(remote_ref, Saved) =:= Ref andalso
                    maps:get(remote_url, Saved) =:= Remote, checkpoint_scope_changed),
            Saved
    end,
    true_or(maps:get(recipe_sha256,State) =:= maps:get(recipe_sha256,maps:get(build,Grant,#{}),undefined),
            checkpoint_recipe_not_granted),
    Built = ensure_built(C, State),
    Published = ensure_published(C, Built),
    Final = ensure_promoted(C, Published),
    {ok, maps:without([stage], Final)}.

prepare(C, Base, Sha, Patch) ->
    Config = maps:get(config, C),
    check(C, build_patch, #{}),
    Repo = maps:get(repo, C),
    _ = must_git(C, Repo, ["cat-file", "-e", <<Base/binary, "^{commit}">>]),
    %% Bind the configured actual push URL, not merely a mutable remote alias.
    RemoteName = maps:get(remote, Config, <<"origin">>),
    Actual = trim(must_git(C, Repo, ["remote", "get-url", "--push", RemoteName])),
    true_or(Actual =:= maps:get(remote, C), remote_url_changed),
    BuildConfig = builder_config(Config),
    Spool = absolute(maps:get(spool, BuildConfig)),
    JobDir = filename:join(Spool, str(maps:get(job, C))),
    Work = filename:join(JobDir, "source"),
    true_or(not filelib:is_dir(JobDir), orphaned_build_directory),
    ok = filelib:ensure_dir(filename:join(JobDir, "request.term")),
    ok = file:change_mode(JobDir, 8#2770),
    event(C, #{type => build_preparing, base_commit => Base, patch_sha256 => Sha}),
    _ = must_git(C, Repo, ["clone", "--no-hardlinks", "--no-local", "--no-checkout", "--", Repo, Work]),
    _ = must_git(C, Work, ["checkout", "--detach", Base]),
    PatchFile = filename:join(JobDir, "candidate.patch"),
    ok = file:write_file(PatchFile, Patch, [exclusive]),
    _ = must_git(C, Work, ["apply", "--check", "--recount", PatchFile]),
    _ = must_git(C, Work, ["apply", "--index", "--recount", PatchFile]),
    _ = must_git(C, Work, ["diff", "--cached", "--check"]),
    PathsBytes = must_git(C, Work, ["diff", "--cached", "--name-only", "-z"]),
    Paths = [P || P <- binary:split(PathsBytes, <<0>>, [global]), P =/= <<>>],
    true_or(Paths =/= [], empty_patch),
    Protected = maps:get(protected_paths, maps:get(grant, C), []),
    true_or(not lists:any(fun(P) -> protected_path(P, Protected) end, Paths), protected_change),
    check(C, build_patch, #{paths => Paths}),
    %% Reject symlink/submodule changes before candidate build hooks execute.
    Modes = must_git(C, Work, ["diff", "--cached", "--raw"]),
    true_or(binary:match(Modes, <<"120000">>) =:= nomatch andalso
            binary:match(Modes, <<"160000">>) =:= nomatch, special_file_change),
    _ = must_git(C, Work, ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false",
          "-c", "user.name=ECAI Standing Policy", "-c", "user.email=ecai-autonomy@localhost",
          "commit", "--no-verify", "-m", <<"fix(ecai): autonomous repair ", Sha/binary>>]),
    Commit = trim(must_git(C, Work, ["rev-parse", "HEAD"])),
    true_or(valid_oid(Commit), invalid_commit),
    %% Remove all remotes from the unprivileged build clone. Source is disposable.
    _ = must_git(C, Work, ["remote", "remove", "origin"]),
    RunCT = maps:get(run_ct, maps:get(build, maps:get(grant, C), #{}), false),
    Recipe = ecai_autonomy_builder:recipe_hash(BuildConfig),
    Expected = maps:get(recipe_sha256, maps:get(build, maps:get(grant, C), #{}), undefined),
    true_or(Recipe =:= Expected, builder_recipe_not_granted),
    Request = #{schema => 1, job => maps:get(job, C), commit => Commit,
                recipe_sha256 => Recipe, run_ct => RunCT},
    ok = save_file(filename:join(JobDir, "request.term"), Request),
    ok = file:change_mode(filename:join(JobDir, "request.term"), 8#640),
    ok = build_permissions(Work),
    S = #{stage => prepared, commit => Commit, base_commit => Base, patch_sha256 => Sha,
          remote_ref => maps:get(ref, C), remote_url => maps:get(remote, C),
          workflow_id => maps:get(workflow, C), job => maps:get(job, C),
          source_dir => bin(Work), job_dir => bin(JobDir), recipe_sha256 => Recipe,
          promoted => false},
    save(C, S),
    S.

ensure_built(C, S = #{stage := prepared}) ->
    Unit = unit(maps:get(job, C)),
    JobDir = str(maps:get(job_dir, S)),
    reserve(C, build_patch, #{}),
    event(C, #{type => build_started, commit => maps:get(commit, S), unit => Unit}),
    Config = maps:get(config, C),
    %% A previous start may have completed after the controller disappeared.
    Before = unit_state(C, Unit),
    case Before of
        {exited, 0} -> ok;
        {exited, _} -> throw(build_service_failed);
        active -> wait_unit(C, Unit);
        absent ->
            _ = systemctl(C, ["start", Unit], maps:get(build_wait_ms, Config, 1900000)),
            case unit_state(C, Unit) of
                {exited, 0} -> ok;
                active -> throw(build_still_running);
                Other -> throw({build_service_failed, Other})
            end;
        {error, Why} -> throw({build_state_unknown, Why})
    end,
    {ok, B} = file:read_file(filename:join(JobDir, "result.term")),
    true_or(byte_size(B) < 131072, invalid_build_result),
    Result = binary_to_term(B, [safe]),
    #{schema := 1, commit := Commit, recipe_sha256 := Recipe, checks := Checks,
      artifact_relative := Artifact0, artifact_sha256 := ArtifactSha, artifact_size := Size} = Result,
    true_or(Commit =:= maps:get(commit, S) andalso Recipe =:= maps:get(recipe_sha256, S),
            build_identity_mismatch),
    true_or(strict_checks(Checks) andalso ct_check(Checks,maps:get(grant,C)), build_checks_not_successful),
    Artifact = absolute(Artifact0),
    true_or(Artifact =:= filename:join(JobDir,"release.tar.gz"), artifact_outside_build),
    {ok, Bytes} = file:read_file(Artifact),
    true_or(hash(Bytes) =:= ArtifactSha andalso byte_size(Bytes) =:= Size, artifact_digest_mismatch),
    %% Copy bytes out of the build identity's writable directory before signing.
    Frozen = filename:join(maps:get(dir, C), "release.tar.gz"),
    case file:read_file(Frozen) of
        {error,enoent} -> ok = file:write_file(Frozen, Bytes, [exclusive]);
        {ok,Bytes} -> ok;
        _ -> throw(frozen_artifact_conflict)
    end,
    ok = file:change_mode(Frozen, 8#600),
    S1 = S#{stage => built, artifact_path => bin(Frozen), artifact_sha256 => ArtifactSha,
             artifact_size => Size, checks => Checks,
             builder => maps:get(builder,Result),
             platform => maps:get(platform,Result), toolchain => maps:get(toolchain,Result),
             lock_sha256 => maps:get(lock_sha256,Result)},
    event(C, #{type => build_verified, commit => Commit, artifact_sha256 => ArtifactSha,
               checks => Checks}),
    save(C, S1), S1;
ensure_built(_C, S) -> S.

ensure_published(C, S = #{stage := built}) ->
    Ref = maps:get(ref, C), Commit = maps:get(commit, S),
    check(C, push_review, #{}),
    %% Restore a pinned commit into the repository without moving its checkout.
    Repo = maps:get(repo, C), Work = str(maps:get(source_dir, S)),
    _ = must_git(C, Repo, ["fetch", "--no-tags", "--", Work, Commit]),
    case remote_oid(C, Ref) of
        {ok, Commit} -> ok;
        absent ->
            reserve(C, push_review, #{}),
            event(C, #{type => push_intent, commit => Commit, ref => Ref}),
            check(C, push_review, #{}),
            _ = git(C, Repo, ["push", "--porcelain", "--no-verify", "--",
                         maps:get(remote, C), <<Commit/binary, ":", Ref/binary>>], 120000),
            verify_remote(C, Ref, Commit);
        {ok, _} -> throw(remote_review_conflict);
        {error, Why} -> throw({push_reconcile_required, Why})
    end,
    event(C, #{type => push_confirmed, commit => Commit, ref => Ref}),
    S1 = S#{stage => pushed}, save(C, S1), S1;
ensure_published(_C, S) -> S.

ensure_promoted(C, S = #{stage := pushed}) ->
    Actions = maps:get(actions, maps:get(grant, C), #{}),
    case maps:get(promote, Actions, maps:get(promote_ref, Actions, false)) of
        false -> S;
        true ->
            PromoteAction = case maps:get(promote,Actions,false) of
                true -> promote; false -> promote_ref end,
            Ref = maps:get(canonical, C),
            true_or(valid_ref(Ref), invalid_canonical_ref),
            C1 = C#{context => (maps:get(context, C))#{ref => Ref}},
            Commit = maps:get(commit, S), Base = maps:get(base_commit, S),
            check(C1, PromoteAction, #{}),
            case remote_oid(C1, Ref) of
                {ok, Commit} -> ok;
                {ok, Base} ->
                    reserve(C1, PromoteAction, #{}),
                    event(C1, #{type => promote_intent, commit => Commit, base_commit => Base, ref => Ref}),
                    check(C1, PromoteAction, #{}),
                    %% Normal push rejects divergent advances, never force-push.
                    _ = git(C1, maps:get(repo, C1), ["push", "--porcelain", "--no-verify", "--",
                          maps:get(remote, C1), <<Commit/binary, ":", Ref/binary>>], 120000),
                    verify_remote(C1, Ref, Commit);
                {ok, _} -> throw(canonical_ref_advanced);
                absent -> throw(canonical_ref_missing);
                {error, Why} -> throw({promotion_reconcile_required, Why})
            end,
            event(C1, #{type => promotion_confirmed, commit => Commit, ref => Ref}),
            S1 = S#{stage => promoted, promoted => true, canonical_ref => Ref},
            save(C, S1), S1
    end;
ensure_promoted(_C, S) -> S.

verify_remote(C, Ref, Commit) ->
    case remote_oid(C, Ref) of
        {ok, Commit} -> ok;
        Other -> throw({publication_reconcile_required, Other})
    end.
remote_oid(C, Ref) ->
    case git(C, maps:get(repo, C), ["ls-remote", "--heads", "--", maps:get(remote, C), Ref], 60000) of
        {ok, <<>>} -> absent;
        {ok, Output} ->
            case binary:split(trim(Output), <<"\t">>) of
                [Oid, Ref] -> case valid_oid(Oid) of true -> {ok, Oid}; false -> {error, invalid_oid} end;
                _ -> {error, ambiguous_remote_ref}
            end;
        {error, _} -> {error, remote_unavailable}
    end.

unit_state(C, Unit) ->
    case systemctl(C, ["show", Unit, "--property=LoadState,ActiveState,Result,ExecMainStatus", "--no-pager"], 30000) of
        {ok, B} ->
            Props = maps:from_list([list_to_tuple(binary:split(L, <<"=">>)) ||
                       L <- binary:split(B, <<"\n">>, [global]), binary:match(L, <<"=">>) =/= nomatch]),
            case {maps:get(<<"LoadState">>, Props, <<>>), maps:get(<<"ActiveState">>, Props, <<>>),
                  maps:get(<<"Result">>, Props, <<>>), maps:get(<<"ExecMainStatus">>, Props, <<>>)} of
                {<<"not-found">>, _, _, _} -> absent;
                {_, <<"active">>, <<"success">>, <<"0">>} -> {exited, 0};
                {_, <<"activating">>, _, _} -> active;
                {_, <<"deactivating">>, _, _} -> active;
                {_, <<"failed">>, _, _} -> {exited, failed};
                {_, <<"inactive">>, _, _} -> absent;
                Other -> {error, Other}
            end;
        Error -> {error, Error}
    end.
wait_unit(C, Unit) ->
    %% systemctl start joins the existing unit start job; it does not run
    %% the worker twice. RemainAfterExit retains the success receipt.
    _ = systemctl(C, ["start", Unit], maps:get(build_wait_ms, maps:get(config,C),1900000)),
    case unit_state(C, Unit) of {exited,0} -> ok; Other -> throw({build_state_unknown,Other}) end.

systemctl(C, Args, Timeout) ->
    Exe = maps:get(systemctl, maps:get(config,C), <<"/usr/bin/systemctl">>),
    ecai_autonomy_command:run(Exe, Args, #{timeout_ms => Timeout}).
unit(Job) -> <<"damage-ecai-build@", Job/binary, ".service">>.
builder_config(Config) ->
    {ok, [BuildConfig]} = file:consult(str(maps:get(builder_config, Config,
                                      <<"/etc/damage-autonomy/build.config">>))),
    true_or(is_map(BuildConfig), invalid_builder_config), BuildConfig.

check(C, Action, Extra) -> authorize(check, C, Action, Extra).
reserve(C, Action, Extra) -> authorize(reserve, C, Action, Extra).
authorize(Fun, C, Action, Extra) ->
    G = maps:get(grant,C), Ctx0 = maps:merge(maps:get(context,C), Extra),
    Ctx = Ctx0#{action_id => <<(maps:get(job,C))/binary, ":", (atom_to_binary(Action,utf8))/binary>>},
    case apply(ecai_autonomy_policy, Fun, [maps:get(id,G),maps:get(revision,G),Action,Ctx]) of
        {ok,_} -> ok; Other -> throw({policy_denied,Action,Other})
    end.
event(C, E) ->
    case ecai_workflow_journal:append(maps:get(workflow,C),
           E#{actor => <<"standing_policy">>, grant_id => maps:get(id,maps:get(grant,C)),
              grant_revision => maps:get(revision,maps:get(grant,C))}) of
        {ok,_} -> ok; Other -> throw({journal_unavailable,Other})
    end.
save(C,S) -> ok = save_file(filename:join(maps:get(dir,C),"state.term"),S).
save_file(Path,Term) ->
    Tmp = Path ++ ".tmp", {ok,F} = file:open(Tmp,[write,binary,raw]),
    try ok = file:write(F,term_to_binary(Term,[deterministic])), ok = file:sync(F)
    after file:close(F) end,
    ok = file:change_mode(Tmp,8#600), file:rename(Tmp,Path).
read_state(Dir) ->
    case file:read_file(filename:join(Dir,"state.term")) of
        {error,enoent} -> absent;
        {ok,B} when byte_size(B) < 1048576 ->
            try {ok,binary_to_term(B,[safe])} catch _:_ -> throw(corrupt_checkpoint) end;
        _ -> throw(checkpoint_unavailable)
    end.

git(C,Dir,Args,Timeout) ->
    Config=maps:get(config,C),
    ecai_autonomy_command:run(maps:get(git,Config,<<"/usr/bin/git">>),
      ["-c","core.hooksPath=/dev/null","-c","core.fsmonitor=false",
       "-c","protocol.ext.allow=never","-c","protocol.file.allow=always" | Args],
      #{cwd=>Dir,timeout_ms=>Timeout,env=>maps:get(git_env,Config,[]),max_output_bytes=>2097152}).
must_git(C,Dir,Args) -> case git(C,Dir,Args,60000) of
    {ok,B}->B; {error,Why}->throw({git_failed,safe_command_error(Why)}) end.

ct_check(Checks,Grant) ->
    case maps:get(run_ct,maps:get(build,Grant,#{}),false) of
        false -> true;
        true -> lists:any(fun(C)->maps:get(name,C,undefined)=:=<<"ct">> end,Checks)
    end.
safe_command_error({exit_status,Code,Output}) -> #{exit_status=>Code,output_sha256=>hash(Output)};
safe_command_error(Why) -> Why.
strict_checks(L) when is_list(L) ->
    lists:all(fun(Name) -> lists:any(fun(C)->maps:get(name,C,undefined)=:=Name end,L) end,
              [<<"compile">>,<<"eunit">>,<<"release">>]) andalso
    lists:all(fun(C)->is_map(C) andalso maps:get(status,C,undefined)=:=<<"passed">> andalso
                         maps:get(exit_status,C,undefined)=:=0 end,L);
strict_checks(_)->false.
protected_path(P,Extra) when is_binary(P),is_list(Extra) ->
    Lower=unicode:characters_to_binary(string:lowercase(binary_to_list(P))),
    Hard=[<<".git">>,<<".github">>,<<"rebar.config">>,<<"rebar.lock">>,<<"Makefile">>,
          <<"AGENTS.md">>,<<"apps/ecai/priv/autonomy">>,<<"apps/erm/priv/autonomy">>],
    Keywords=[<<"autonomy">>,<<"maintenance">>,<<"wallet">>,<<"secret">>,<<"credential">>,
              <<"migration">>,<<"approval">>,<<"nft">>,<<"release_package">>,<<"workflow_journal">>,
              <<"runtime_config">>,<<"code_review">>],
    unsafe_path(P) orelse lists:any(fun(X)->path_prefix(P,bin(X)) end,Hard++Extra) orelse
    lists:any(fun(X)->binary:match(Lower,X)=/=nomatch end,Keywords);
protected_path(_,_)->true.
unsafe_path(P) -> byte_size(P)=:=0 orelse binary:at(P,0)=:=$/ orelse
    binary:match(P,<<"\\">>)=/=nomatch orelse
    lists:member(<<"..">>,binary:split(P,<<"/">>,[global])).
path_prefix(P,Prefix) -> P=:=Prefix orelse
    (byte_size(P)>byte_size(Prefix) andalso binary:part(P,0,byte_size(Prefix)+1)=:= <<Prefix/binary,"/">>).
valid_ref(B) when is_binary(B) ->
    byte_size(B)>11 andalso byte_size(B)<240 andalso binary:part(B,0,11)=:=<<"refs/heads/">> andalso
    lists:all(fun(C)-> (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse lists:member(C,"/_-.") end,binary_to_list(B)) andalso
    not lists:any(fun(X)->binary:match(B,X)=/=nomatch end,[<<"..">>,<<"//">>,<<"/.">>,<<".lock">>]) andalso
    binary:last(B)=/=$/ andalso binary:last(B)=/=$.;
valid_ref(_)->false.
valid_oid(B) when is_binary(B) -> (byte_size(B)=:=40 orelse byte_size(B)=:=64) andalso
    lists:all(fun(C)->(C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,binary_to_list(B));
valid_oid(_)->false.
build_permissions(Path) ->
    {ok,I}=file:read_link_info(Path),
    case I#file_info.type of
        directory ->
            ok=file:change_mode(Path,(I#file_info.mode band 8#777) bor 8#2070),
            {ok,Names}=file:list_dir(Path),
            lists:foreach(fun(N)->ok=build_permissions(filename:join(Path,N)) end,Names), ok;
        regular -> file:change_mode(Path,(I#file_info.mode band 8#777) bor 8#060);
        symlink -> ok;
        _ -> throw(unsupported_source_file)
    end.
absolute(B) -> P=str(B), true_or(filename:pathtype(P)=:=absolute, absolute_path_required), filename:absname(P).
true_or(true,_)->ok; true_or(false,Why)->throw(Why).
hash(B)->hex(crypto:hash(sha256,B)).
hex(B)->iolist_to_binary([io_lib:format("~2.16.0b",[N]) || <<N>> <= B]).
trim(B)->unicode:characters_to_binary(string:trim(B)).
str(B) when is_binary(B)->binary_to_list(B);str(L) when is_list(L)->L.
bin(B) when is_binary(B)->B;bin(L) when is_list(L)->unicode:characters_to_binary(L).
