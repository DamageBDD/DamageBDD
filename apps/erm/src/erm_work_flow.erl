%% Write the pending state before an external effect. Recovery reconciles
%% the observed Git heads and never infers success from partial build logs.
-module(erm_work_flow).
-export([create/6, keyed/8, resume/3, request_digest/4, export/3, action/5, report_target/3]).
-export([verify_modules/3,verify_pilot_resolution/4]).
-ifdef(TEST).
-export([verify_modules/4,keyed_export/4]).
-endif.
-import(erm_work_os,[require/2]).
-import(erm_work_git,[git/2,clean/4,oid/2]).
-import(erm_work_store,[change/4,event/4]).

create(S,Text,Scope,Data,Security,Parent) ->
    create(S,Text,Scope,Data,Security,Parent,#{}).

create(S=#{repo:=Repo,main:=Base},Text,Scope,Data,Security,Parent,Request) ->
    Intent=validated_intent(Repo,Base,Text,Scope),
    Modules = erm_work_info:hints(Intent,Data),
    erm_work_os:checkpoint(),
    {S1,I} = erm_work_store:reserve(S,Intent,Scope,Security,Parent,Request),
    {S2,Active} = restore(S1,I),
    erm_work_os:checkpoint(),
    Fields = #{<<"modules">>=>encode(Modules)},
    case erm_work_info:suggest(Intent,Modules,Security =/= null) of
        none when Modules =:= [] -> {S2,Active};
        none -> change(S2,Active,<<"module_hints">>,Fields);
        {Title,Aliases} ->
            change(S2,Active,<<"suggested">>,Fields#{<<"title">>=>Title,<<"aliases">>=>encode(Aliases)})
    end.

validated_intent(Repo,Base,Text,Scope) ->
    lists:foreach(fun(P) ->
        require(git(Repo,["ls-tree","-d",Base,"--",P]) =/= <<>>,["Missing at pinned base ",P])
    end,erm_work_git:scope_paths(Scope)),
    Intent = erm_work_info:display(Text,1200),
    require(Intent =/= <<>>, "Describe the work first"),
    Intent.

%% Request identity is independent of the mutable title and main head.
%% The first reservation stores it in the same atomic ledger transaction.
request_digest(Kind,Text,Scope,Security) ->
    erm_work_os:digest(term_to_binary({Kind,Text,Scope,Security})).

keyed(Repo,With,Kind,Text,Scope,Security,Key,WantExport) ->
    require(re:run(Key,<<"^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$">>,[{capture,none}])=:=match,
            "Request ID must be 1–128 ASCII letters, digits or ._:-"),
    Hash=request_digest(Kind,Text,Scope,Security),
    Home=filename:join(erm_work_git:common(Repo),<<"erm-work">>),
    ok=erm_work_os:mkdir(Home),
    Timeout=maps:get(lock_timeout_ms,erm_work_pool:settings(Home)),
    %% A request-specific lock serializes duplicate clicks and other VMs.
    %% Never hold the global ledger lock while waiting for this lock.
    Path=filename:join(Home,<<"request-",(erm_work_os:digest(Key))/binary,".lock">>),
    erm_work_os:lock(Path,Timeout,fun() ->
        {Context0,Item0,New}=With(fun(S=#{items:=Items,repo:=R,main:=Base})->
            case [I || I<-Items,maps:get(<<"request_id">>,I,null)=:=Key] of
                [] ->
                    Short=validated_intent(R,Base,Text,Scope),
                    %% Preserve indentation, newlines and the complete prompt in
                    %% pilot exports. Existing session semantics are unchanged.
                    Request=#{<<"request_id">>=>Key,<<"request_digest">>=>Hash},
                    {Intent,Fields}=case {Kind,Key} of
                        {<<"pilot">>,<<"pilot-",Job:32/binary>>} when byte_size(Text)=<32768 ->
                            {Text,Request#{<<"pilot_id">>=>Job}};
                        _ -> {Short,Request}
                    end,
                    {S1,Reserved}=erm_work_store:reserve(S,Intent,Scope,Security,null,Fields),
                    {S2,Active}=restore(S1,Reserved),
                    {S2,Active,true};
                [I] ->
                    require(maps:get(<<"request_digest">>,I,null)=:=Hash,
                            "Request ID is already bound to a different description, scope or operation"),
                    case maps:get(<<"state">>,I) of
                        <<"creating">> ->
                            {S1,Active}=restore(S,I), {S1,Active,true};
                        _ -> {S,I,false}
                    end;
                _ -> require(false,"Duplicate request identity in ledger")
            end
        end),
        {Context,Item}=case New of
            true -> keyed_hints(With,Item0,Security);
            false -> {Context0,Item0}
        end,
        Id=maps:get(<<"id">>,Item),
        ExportedBefore=lists:any(fun(E)->maps:get(<<"item">>,E)=:=Id end,maps:get(exports,Context)),
        case {WantExport,maps:get(<<"state">>,Item),ExportedBefore} of
            {true,<<"active">>,false} -> keyed_export(With,Context,Item);
            _ -> session_result(Context,Item)
        end
    end).

%% ECAI index reads and the optional loopback title model may take
%% seconds. They are not part of the mandatory reservation transaction.
keyed_hints(With,I=#{<<"id">>:=Id,<<"intent">>:=Intent},Security) ->
    Modules=erm_work_info:hints(Intent,erm_work_info:snapshot()),
    Fields=#{<<"modules">>=>encode(Modules)},
    Hint=case erm_work_info:suggest(Intent,Modules,Security=/=null) of
        none when Modules=:=[] -> none;
        none -> {<<"module_hints">>,Fields};
        {Title,Aliases} -> {<<"suggested">>,Fields#{<<"title">>=>Title,<<"aliases">>=>encode(Aliases)}}
    end,
    With(fun(S)->
        Current=erm_work_store:resolve(S,Id),
        case {Current=:=I,Hint} of
            {true,{Event,Update}} -> change(S,I,Event,Update);
            _ -> {S,Current}
        end
    end).

%% Archive construction reads immutable Git objects and can be expensive.
%% Build it outside the ledger lock, then compare the entire original item
%% before publishing only this export row into the freshly loaded ledger.
keyed_export(With,Context,Item) ->
    keyed_export(With,Context,Item,fun(Build)->Build() end).

keyed_export(With,Context,Item=#{<<"id">>:=Id},BuildArchive) ->
    {#{exports:=[Row]},Action,Token,Dest,Count,Excluded}=
        BuildArchive(fun()->snapshot((maps:with([repo,home],Context))#{exports=>[]},Item,false) end),
    Stage=make_ref(),
    put(Stage,unpublished),
    {S1,Final}=try With(fun(S=#{exports:=Exports,repo:=Repo})->
        Current=erm_work_store:resolve(S,Id),
        case Current =:= Item of
            true ->
                clean(Repo,maps:get(<<"path">>,Item),maps:get(<<"branch">>,Item),maps:get(<<"base">>,Item)),
                %% Once the ledger write begins its outcome may be ambiguous
                %% on I/O failure. Never delete an archive it might reference.
                put(Stage,publishing),
                change(S#{exports:=[Row|Exports]},Item,Action,
                       (reset())#{<<"state">>=><<"exported">>,<<"token">>=>Token});
            false ->
                %% A concurrent explicit export/recovery changed the row.
                %% Our unique archive was never recorded; discard only it.
                file:delete(Dest),
                require(maps:get(<<"state">>,Current)=/=<<"active">>,
                        "Work item changed during export; retry the same request ID"),
                {S,Current}
        end
    end)
    catch Class:Reason:Stack ->
        case get(Stage) of unpublished->file:delete(Dest); _->ok end,
        erlang:raise(Class,Reason,Stack)
    after erase(Stage) end,
    case maps:get(<<"token">>,Final,null) of
        Token -> erm_work_info:enrich(S1,Final#{<<"reply">>=><<"erm-",Token/binary,".patch">>,
                        <<"archive">>=>Dest,<<"files">>=>Count,<<"excluded">>=>Excluded});
        _ -> session_result(S1,Final)
    end.

session_result(S=#{exports:=Exports},I=#{<<"id">>:=Id,<<"state">>:=<<"exported">>,<<"token">>:=Token}) ->
    case [R || R=#{<<"item">>:=D,<<"token">>:=T}<-Exports,D=:=Id,T=:=Token] of
        [#{<<"archive">>:=Path,<<"manifest">>:=Raw}] ->
            require(filelib:is_regular(Path),"Snapshot missing. Use export explicitly to replace it."),
            M=json:decode(Raw),
            erm_work_info:enrich(S,I#{<<"archive">>=>Path,<<"reply">>=><<"erm-",Token/binary,".patch">>,
                 <<"files">>=>map_size(maps:get(<<"files">>,M)),<<"excluded">>=>length(maps:get(<<"excluded">>,M,[]))});
        _ -> require(false,"Missing or ambiguous export. Check work history.")
    end;
session_result(S,I) -> erm_work_info:enrich(S,I).

%% Each completed transition is durable. Re-read before advancing; never
%% replay acceptance, repair, merge, or a previously attempted verification.
resume(With,Selector,Patch) ->
    Result=With(fun(S)->
        I=erm_work_store:resolve(S,Selector),
        #{<<"id">>:=Id,<<"state">>:=State}=I,
        case {State,Patch} of
            {<<"creating">>,_} -> restore(S,I), {next,Id};
            {<<"active">>,_} -> {export,S,I};
            {<<"exported">>,null} -> session_result(S,I);
            {<<"exported">>,_} -> erm_work_inbox:import_patch(S,Patch,Id), {next,Id};
            {<<"received">>,_} ->
                same_patch(S,I,Patch),
                erm_work_inbox:prepare(S,I), {next,Id};
            {<<"review">>,_} ->
                same_patch(S,I,Patch),
                case maps:get(<<"verification_order">>,I,null)=:=null andalso
                     maps:get(<<"report_profile">>,I,null)=:=null andalso
                     maps:get(<<"auto_error">>,I,null)=:=null of
                    true -> action(<<"retry">>,S,I,#{},#{});
                    false -> session_result(S,I)
                end;
            _ -> same_patch(S,I,Patch), session_result(S,I)
        end
    end),
    case Result of
        {next,Id} -> resume(With,Id,Patch);
        {export,Context,I} ->
            keyed_export(With,Context,I),
            resume(With,maps:get(<<"id">>,I),Patch);
        _ -> Result
    end.

same_patch(_,_,null) -> ok;
same_patch(S,#{<<"id">>:=Id,<<"patch">>:=Sha},Path) when is_binary(Sha) ->
    %% Explicit duplicate imports validate the digest and routing again.
    erm_work_inbox:import_patch(S,Path,Id), ok;
same_patch(_,_,_) -> require(false,"Cannot attach a patch in this state").

encode(Term) -> iolist_to_binary(json:encode(Term)).

restore(S=#{repo:=Repo},I=#{<<"state">>:=State,<<"branch">>:=Branch,<<"path">>:=Path,
                            <<"base">>:=Base,<<"candidate">>:=Candidate}) ->
    require(State =/= <<"retired">>, "Retired work remains available through Git refs"),
    case lists:member(State,[<<"accepting">>,<<"integrating">>,<<"verifying">>]) of
        true -> reconcile(S,I,State);
        false ->
            Head = oid(Repo,<<"refs/heads/",Branch/binary>>),
            Expected = case erm_work_recheck:origin(I) =:= <<"queued">> orelse lists:member(State,[<<"accepted">>,<<"queued">>,<<"pending_learning">>,
                                                <<"pending_deployment">>,<<"completed">>]) of
                true -> Candidate;
                false -> Base
            end,
            erm_work_store:ref(S,I,<<"base">>,Base),
            case file:read_link_info(Path) of
                {error,enoent} ->
                    require(Head =:= <<>> orelse Head =:= Expected, "Unexpected branch head"),
                    require(not maps:is_key(Path,erm_work_git:worktrees(Repo)),
                            "Registered checkout missing. Check the mount and Git worktree list first."),
                    Args = case Head of
                        <<>> -> ["-b",Branch,Path,Expected];
                        _ -> [Path,Branch]
                    end,
                    git(Repo,["worktree","add"|Args]);
                _ -> ok
            end,
            clean(Repo,Path,Branch,Expected),
            case State of
                <<"creating">> -> change(S,I,<<"created">>,#{<<"state">>=><<"active">>});
                <<"pending_learning">> -> erm_work_store:finish(S,I);
                _ -> {S,I}
            end
    end.

checkpoint(S=#{repo:=Repo},I=#{<<"branch">>:=Branch,<<"base">>:=Base,<<"scope">>:=Scope}) ->
    Head = oid(Repo,<<"refs/heads/",Branch/binary>>),
    clean(Repo,maps:get(<<"path">>,I),Branch,Head),
    require(Head =/= Base,"No new committed work"),
    require(ancestor(Repo,Base,Head),"Refusing to adopt divergent history"),
    Range = <<Base/binary,"..",Head/binary>>,
    require(git(Repo,["rev-list","--merges",Range]) =:= <<>>, "Checkpoint requires linear history"),
    lists:foreach(fun(C) ->
        erm_work_git:validate_delta(Repo,<<C/binary,"^">>,C,Scope)
    end,binary:split(git(Repo,["rev-list",Range]),<<"\n">>,[global])),
    erm_work_store:ref(S,I,<<"base">>,Head),
    change(S,I,<<"checkpoint">>,(reset())#{<<"state">>=><<"active">>,<<"base">>=>Head,<<"token">>=>null}).

ancestor(Repo,Base,Head) ->
    element(1,erm_work_git:run(Repo,["merge-base","--is-ancestor",Base,Head])) =:= 0.

reset() -> maps:from_keys([<<"merge_check">>,<<"recheck_from">>,<<"resolution">>,<<"patch">>,<<"candidate">>,<<"profile">>,<<"eunit_scope">>,<<"onto">>,<<"integration">>,
    <<"auto_job">>,<<"auto_log">>,<<"auto_error">>,<<"preview">>,<<"preview_main">>,
    <<"verification_order">>,<<"auto_profile">>,<<"preview_log">>,<<"codex_token">>,
    <<"codex_handoff">>,<<"report_profile">>,<<"verification_strategy">>,<<"verification_mode">>,<<"retry_main">>,<<"retry_from_main">>],null).

export(S,I,Repair) ->
    {Updated,Action,Token,Dest,Count,Excluded} = snapshot(S,I,Repair),
    {Next,Item} = change(Updated,I,Action,
                         (reset())#{<<"state">>=><<"exported">>,<<"token">>=>Token}),
    {Next,Item#{<<"reply">>=><<"erm-",Token/binary,".patch">>,<<"archive">>=>Dest,<<"files">>=>Count,<<"excluded">>=>Excluded}}.

snapshot(S=#{repo:=Repo,home:=Home,exports:=Exports},
       I=#{<<"id">>:=Id,<<"base">>:=Base,<<"branch">>:=Branch,<<"intent">>:=Intent},Repair) ->
    clean(Repo,maps:get(<<"path">>,I),Branch,Base),
    Token = erm_work_os:key(),
    Name = filename:basename(Branch),
    Dest = filename:join(Home,<<Name/binary,"-",(binary:part(Token,0,10))/binary,".tar.gz">>),
    {Action,Request} = case Repair of
        true ->
            %% Shared by the archive and ERM Chat. A fresh export may be
            %% opened without the earlier conversation or candidate.
            {<<"repair_export">>, <<Intent/binary,"\n\nContinue this work using any earlier discussion "
                "or patch available to you. Keep what works, fix the remaining issue, and preserve "
                "unrelated changes. Include the complete fix against this snapshot.">>};
        false -> {<<"export">>,Intent}
    end,
    {Manifest,Count,Excluded} = erm_work_git:archive(Repo,Dest,
        #{<<"schema">>=>1,<<"token">>=>Token,<<"base">>=>Base,
          <<"scope">>=>maps:get(<<"scope">>,I),<<"intent">>=>Request,
          <<"item">>=>Id,<<"target">>=><<"main">>,
          <<"reply">>=><<"erm-",Token/binary,".patch">>}),
    Row = #{<<"token">>=>Token,<<"item">>=>Id,<<"manifest">>=>encode(Manifest),<<"archive">>=>Dest},
    {S#{exports:=[Row|Exports]},Action,Token,Dest,Count,Excluded}.

%% A verified work branch is never rewound. A failed integration gets a
%% linked review branch with the original base and exact proposed candidate.
report_target(S=#{main:=Main},I=#{<<"state">>:=<<"queued">>,<<"base">>:=Base,<<"id">>:=Id},Fresh) ->
    %% Reuse the existing description. Preparing a report must not contact
    %% even the optional local title model.
    {Reserved,Record} = erm_work_store:reserve(S#{main:=Base},maps:get(<<"intent">>,I),
        maps:get(<<"scope">>,I),maps:get(<<"security">>,I),Id),
    {Next,Child} = restore(Reserved,Record),
    erm_work_store:ref(Next,Child,<<"candidate">>,maps:get(<<"candidate">>,I)),
    {Bound,New} = handoff(Next#{main:=Main},Child,I,
        #{<<"title">>=>erm_work_info:display(<<"Follow-up: ",(maps:get(<<"title">>,I))/binary>>,80),
          <<"report_profile">>=>maps:get(<<"report_profile">>,I,null),
          <<"auto_error">>=>case maps:get(<<"auto_error">>,Fresh,null) of
              V when is_binary(V) -> V;
              _ -> <<"Merge verification failed">>
          end,<<"preview_main">>=>maps:get(<<"preview_main">>,Fresh,null),
          <<"auto_log">>=>maps:get(<<"detail">>,Fresh)}),
    Linked = event(Bound,Id,<<"replaced_by">>,#{<<"replacement">>=>maps:get(<<"id">>,New)}),
    {Done,_} = change(Linked,I,<<"superseded">>,#{<<"state">>=><<"superseded">>}),
    erm_work_info:enrich(Done,New);
report_target(S,#{<<"state">>:=<<"review">>}=I,Fresh) ->
    case erm_work_inbox:codex_bound(S,I) of
        true -> Fresh;
        false ->
            {Next,New} = handoff(S,I,I,#{}),
            erm_work_info:enrich(Next,New)
    end.

%% Only an explicit handoff can authorise revisions of downloaded work.
%% Keep the original inbox record intact. A new token isolates the chat
%% from any earlier window that happened to open the browser export.
handoff(S,Target,Source,Extra) ->
    {Updated,Fields} = stage_handoff(S,Target,Source,Extra),
    change(Updated,Target,<<"codex_handoff">>,Fields).

stage_handoff(S,Target,Source,Extra) ->
    #{<<"token">>:=Old,<<"candidate">>:=Candidate,<<"patch">>:=Patch} = Source,
    Original = case maps:get(<<"codex_handoff">>,Source,null) of
        #{<<"original_token">>:=T} -> T;
        _ -> Old
    end,
    require(is_binary(Patch) andalso lists:any(fun(R) ->
        maps:get(<<"token">>,R) =:= Original andalso maps:get(<<"digest">>,R) =:= Patch
    end,maps:get(inbox,S)), "Missing original patch. Check history."),
    SourceId = maps:get(<<"id">>,Source),
    [Previous] = [json:decode(M) || #{<<"item">>:=K,<<"token">>:=Key,<<"manifest">>:=M}
                  <- maps:get(exports,S), K =:= SourceId, Key =:= Old],
    {Updated,_,Token,Dest,_,_} = snapshot(S,Target,false),
    [#{<<"manifest">>:=Bytes}|_] = maps:get(exports,Updated),
    Keys = [<<"files">>,<<"scope">>,<<"base">>],
    case maps:with(Keys,Previous) =:= maps:with(Keys,json:decode(Bytes)) of
        true -> ok;
        false ->
            file:delete(Dest),
            require(false,"The exported files changed. Review a new snapshot before continuing.")
    end,
    Binding = #{<<"token">>=>Token,<<"original_token">>=>Original,
                <<"patch">>=>Patch,<<"candidate">>=>Candidate},
    {Updated,Extra#{<<"state">>=><<"review">>,<<"token">>=>Token,<<"resolution">>=>null,
        <<"codex_token">>=>Token,<<"codex_handoff">>=>Binding,<<"candidate">>=>Candidate,<<"patch">>=>Patch}}.

%% Keep the original snapshot, candidate ref and journal. Publish the new
%% inbox row and explicit handoff together under the ledger and chat locks.
repair_patch(S=#{repo:=Repo,home:=Home},I,Path,Expected) ->
    #{<<"id">>:=Id,<<"token">>:=Old,<<"base">>:=Base,<<"scope">>:=Scope} = I,
    require(is_binary(Expected) andalso maps:get(<<"candidate">>,I,null) =:= Expected andalso
            maps:get(<<"integration">>,I,null) =:= null andalso
            maps:get(<<"auto_job">>,I,null) =:= null andalso
            erm_work_git:merge_status(S,I) =:= unmerged,
            "Candidate changed or already integrated. Inspect work history."),
    Binding = #{repo=>Repo,home=>Home,id=>Id,token=>Old,base=>Base,scope=>Scope},
    erm_codex_store:migrate(Binding,fun(SaveHistory) ->
        {Staged,Source} = erm_work_inbox:replacement(S,I,filename:absname(Path,Repo)),
        {Updated,Fields} = stage_handoff(Staged,I,Source,reset()),
        ok = SaveHistory(maps:get(<<"token">>,Fields)),
        Prior = maps:with([<<"token">>,<<"patch">>,<<"candidate">>,<<"auto_log">>,<<"preview_log">>],I),
        Audited = event(Updated,Id,<<"repair_patch">>,#{<<"previous">>=>Prior}),
        %% Older Workbench clients also use "prepared" as a boundary when
        %% looking for a previous verification failure.
        {Next,New} = change(Audited,I,<<"prepared">>,Fields),
        erm_work_info:enrich(Next,New)
    end).

%% Expansion only: preserve the exact proposal and its pinned base, rather
%% than rebasing it or silently authorizing previously excluded files.
expand_scope(S=#{repo:=Repo,home:=Home}, I, Scope) ->
    #{<<"scope">>:=Old,<<"base">>:=Base,<<"token">>:=OldToken,
      <<"id">>:=Id,<<"candidate">>:=Candidate,<<"state">>:=State} = I,
    OldRoots = erm_work_git:scope_paths(Old),
    Roots = erm_work_git:scope_paths(Scope),
    require(OldRoots -- Roots =:= [] andalso Roots -- OldRoots =/= [],
            "Scope expansion must retain every existing application and add at least one"),
    _ = validated_intent(Repo,Base,maps:get(<<"intent">>,I),Scope),
    require(is_binary(OldToken),"Create a snapshot first"),
    require(State =:= <<"exported">> orelse erm_work_inbox:codex_bound(S,I),
            "Open a Codex candidate using Report to Codex before expanding its scope"),
    Binding = #{repo=>Repo,home=>Home,id=>Id,token=>OldToken,base=>Base,scope=>Old},
    erm_codex_store:migrate(Binding,fun(SaveHistory) ->
        {Updated,_,Token,Dest,_,_} = snapshot(S,I#{<<"scope">>:=Scope},false),
        [#{<<"manifest">>:=Bytes}|_] = maps:get(exports,Updated),
        Manifest = json:decode(Bytes),
        Fields = case Candidate of
            null -> (reset())#{<<"state">>=><<"exported">>};
            _ ->
                Patch = maps:get(<<"patch">>,I),
                _ = erm_work_git:validate_delta(Repo,Base,Candidate,Scope,maps:get(<<"files">>,Manifest)),
                Original = case maps:get(<<"codex_handoff">>,I,null) of
                    #{<<"original_token">>:=T} -> T;
                    _ -> OldToken
                end,
                (reset())#{<<"state">>=><<"review">>,<<"candidate">>=>Candidate,<<"patch">>=>Patch,
                    <<"codex_token">>=>Token,<<"codex_handoff">>=>#{<<"token">>=>Token,
                        <<"original_token">>=>Original,<<"patch">>=>Patch,<<"candidate">>=>Candidate}}
        end,
        ok = SaveHistory(Token),
        {Next,New} = change(Updated,I,<<"scope_expanded">>,Fields#{<<"scope">>=>Scope,
            <<"token">>=>Token}),
        erm_work_info:enrich(Next,New#{<<"archive">>=>Dest})
    end).

reviewable() -> [<<"review">>,<<"checked">>,<<"verified">>].

%% Scoped runs append history only. Never use change/4 here, even on failure:
%% the full verification, preview, queue position and item timestamps belong
%% to the normal workflow. A crash leaves just a start event and a private log.
verify_modules(WithStore,Selector,Csv) ->
    verify_modules(WithStore,Selector,Csv,fun erm_work_verify:run_modules/4).

verify_modules(WithStore,Selector,Csv,Run) ->
    Names = erm_work_verify:module_names(Csv),
    erm_work_auto:with_verifier(WithStore,fun() ->
        {Repo,Id,Evidence} = WithStore(fun(#{repo:=Root,home:=Home}=S) ->
            #{<<"id">>:=Key} = Item = erm_work_store:resolve(S,Selector),
            Target = diagnostic_target(Root,Item),
            Log = filename:join(Home,<<"scoped-",(erm_work_os:key())/binary,".log">>),
            Details = Target#{<<"profile">>=><<"eunit">>,<<"modules">>=>Names,<<"log">>=>Log},
            erm_work_store:save(event(S,Key,<<"scoped_verification_started">>,Details)),
            {Root,Key,Details}
        end),
        #{<<"commit">>:=Commit,<<"log">>:=Path} = Evidence,
        Outcome = try Run(Repo,Commit,Csv,Path) of
            true -> #{<<"result">>=><<"passed">>};
            false -> #{<<"result">>=><<"failed">>}
        catch
            throw:{work_error,Why} ->
                #{<<"result">>=><<"unavailable">>,<<"reason">>=>erm_work_info:display(Why,1200)};
            _:_ -> #{<<"result">>=><<"unavailable">>,<<"reason">>=><<"Verifier error. Inspect the log.">>}
        end,
        %% Reload under the short ledger lock so concurrent edits survive.
        WithStore(fun(S) ->
            #{<<"state">>:=State} = Item = erm_work_store:resolve(S,Id),
            Same = try diagnostic_target(Repo,Item) =:= maps:with([<<"commit">>,<<"target">>],Evidence)
                   catch throw:{work_error,_} -> false end,
            Result = case Same of
                true -> Outcome;
                false -> #{<<"result">>=><<"stale">>,<<"reason">>=><<"Diagnostic target changed during this run.">>}
            end,
            Record = maps:merge(Evidence,Result),
            erm_work_store:save(event(S,Id,<<"scoped_verification_finished">>,Record)),
            #{<<"id">>=>Id,<<"state">>=>State,<<"scoped_verification">>=>Record}
        end)
    end).

%% A failed merge is still queued. Reproduce that exact combined object,
%% even if main has since advanced. Never substitute the candidate or a
%% fresh merge, and never upgrade verification evidence from a module run.
diagnostic_target(Repo,#{<<"state">>:=<<"queued">>,<<"id">>:=Id,<<"integration">>:=Merge,
                         <<"onto">>:=Onto,<<"candidate">>:=Candidate})
        when is_binary(Merge), is_binary(Onto), is_binary(Candidate) ->
    Ref = <<"refs/erm/integration/",Id/binary,"/",Merge/binary>>,
    require(oid(Repo,Ref) =:= Merge andalso
            git(Repo,["rev-list","--parents","-1",Merge]) =:=
                <<Merge/binary," ",Onto/binary," ",Candidate/binary>>,
            "The recorded integration or its parents changed. Inspect work history."),
    #{<<"commit">>=>Merge,<<"target">>=><<"integration">>};
diagnostic_target(_,#{<<"state">>:=<<"queued">>}) ->
    require(false,"No recorded integration. Use Merge into main to run the queued checks.");
diagnostic_target(Repo,#{<<"state">>:=State,<<"candidate">>:=Candidate}) ->
    require(lists:member(State,reviewable()),["Cannot use that action while ",State]),
    require(is_binary(Candidate) andalso oid(Repo,Candidate) =:= Candidate,"Missing candidate"),
    #{<<"commit">>=>Candidate,<<"target">>=><<"candidate">>}.

%% Manual and automatic verification share the persisted failure policy and
%% strategy. A manual candidate-first check keeps its historical single-target
%% semantics; final integration tests the affected app on the exact combined commit.
manual_verify(S=#{repo:=Repo,home:=Home,main:=Main},
        I=#{<<"base">>:=Base,<<"candidate">>:=Candidate,<<"scope">>:=Scope,
            <<"path">>:=Path,<<"branch">>:=Branch},Profile) ->
    Policy=erm_work_pool:settings(Home),
    Strategy=maps:get(verification_strategy,Policy), Mode=maps:get(verification_mode,Policy),
    TestScope=case Profile of <<"eunit">> -> Scope; _ -> null end,
    Evidence=#{<<"resolution">>=>null,<<"eunit_scope">>=>TestScope,<<"verification_strategy">>=>Strategy,<<"verification_mode">>=>Mode,
               <<"preview">>=>null,<<"preview_main">>=>null,<<"preview_log">>=>null,<<"auto_log">>=>null},
    erm_work_pool:with_verification_mode(Mode,fun() ->
        case Strategy of
            <<"candidate_first">> -> verify(S,I,Candidate,Profile,Evidence);
            <<"merge_first">> ->
                clean(Repo,Path,Branch,Base),
                erm_work_os:checkpoint(),
                {Target,Resolution}=case Base =:= Main of
                    true -> {Candidate,null};
                    false ->
                        try erm_work_resolution:preview(Repo,Main,I,Profile)
                        catch throw:{work_error,Why}=Error ->
                            Log = filename:join(Home,<<(erm_work_os:key())/binary,".log">>),
                            erm_work_info:ensure_failure_log(Log,iolist_to_binary(Why)),
                            change(S,I,<<"merge_preview_failed">>,Evidence#{<<"state">>=><<"review">>,
                                <<"auto_log">>=>Log,<<"preview_log">>=>Log,
                                <<"profile">>=>null,<<"report_profile">>=>Profile,
                                <<"preview_main">>=>Main,<<"auto_error">>=>erm_work_info:display(Why,1200)}),
                            throw(Error)
                        end
                end,
                erm_work_os:checkpoint(),
                erm_work_store:ref(S,I,<<"preview">>,Target),
                verify(S,I,Target,Profile,Evidence#{<<"preview">>=>Target,<<"preview_main">>=>Main,
                                                   <<"resolution">>=>Resolution})
        end
    end).

%% An explicit resolution always verifies the merged tree, even when the
%% normal automatic worker is configured to try the original candidate first.
verify_resolution(S,I,Pin,Edits) ->
    verify_resolution(S,I,Pin,Edits,#{}).

%% A generated proposal is never a human example for merge memory, even
%% when the proposal later passes both preview and integration checks.
verify_pilot_resolution(S,I,Pin,Edits) ->
    require(erm_work_pilot_merge:owned(I) andalso erm_work_inbox:from_codex(S,I),
            "Only a native pilot submission can propose a resolution."),
    verify_resolution(S,I,Pin,Edits,#{<<"pilot">>=>true,<<"automatic">>=>true}).

verify_resolution(S=#{home:=Home,main:=Main},I,Pin,Edits,Origin) ->
    erm_work_resolution:submit(S,I,Pin,Edits,fun(Target,Raw) ->
        Receipt = maps:merge(Raw,Origin),
        Mode = maps:get(verification_mode,erm_work_pool:settings(Home)),
        Evidence = #{<<"resolution">>=>Receipt,<<"preview">>=>Target,<<"preview_main">>=>Main,
                     <<"verification_strategy">>=><<"merge_first">>,<<"verification_mode">>=>Mode,
                     <<"eunit_scope">>=>maps:get(<<"scope">>,I),<<"integration">>=>null,<<"onto">>=>null,
                     <<"report_profile">>=>null},
        {_,Passed,Log} = erm_work_pool:with_verification_mode(Mode,fun() ->
            verify(S,I,Target,<<"eunit">>,Evidence)
        end),
        Passed#{<<"log">>=>Log}
    end).

verify(S,I,Commit,Profile) ->
    Scope = case Profile of <<"eunit">> -> maps:get(<<"scope">>,I); _ -> null end,
    verify(S,I,Commit,Profile,#{<<"eunit_scope">>=>Scope,
        <<"verification_strategy">>=><<"merge_first">>,<<"verification_mode">>=><<"fail_fast">>}).
verify(S=#{repo:=Repo,home:=Home},I=#{<<"id">>:=Id,<<"state">>:=Before},Commit,Profile,Evidence) ->
    Log = filename:join(Home,<<(erm_work_os:key())/binary,".log">>),
    Fields=case maps:get(<<"preview">>,Evidence,null) of
        Commit when Commit =/= map_get(<<"candidate">>,I) -> Evidence#{<<"preview_log">>=>Log,<<"auto_log">>=>Log};
        _ -> Evidence
    end,
    Details = maps:merge(Fields,#{<<"commit">>=>Commit,<<"profile">>=>Profile,<<"log">>=>Log,<<"previous">>=>Before}),
    {S1,Pending} = change(event(S,Id,<<"verification">>,Details),I,<<"start_verify">>,
                          Fields#{<<"state">>=><<"verifying">>,<<"profile">>=>null,<<"auto_error">>=>null}),
    try
        erm_work_os:checkpoint(),
        PassedCheck = erm_work_verify:run_candidate(Repo,Commit,Profile,Log,
                          maps:get(<<"eunit_scope">>,Evidence)),
        erm_work_os:checkpoint(),
        require(PassedCheck,"Verification failed"),
        case maps:get(<<"preview_main">>,Evidence,null) of
            Pinned when is_binary(Pinned) ->
                require(oid(Repo,<<"refs/heads/main">>) =:= Pinned,
                        "Main advanced during verification. Retry against current main.");
            _ -> ok
        end
    catch
        throw:{work_cancelled,_}=Cancelled ->
            Back = case Before of <<"queued">> -> <<"queued">>; _ -> <<"review">> end,
            Partial = case filelib:is_regular(Log) of true -> Log; false -> null end,
            change(S1,Pending,<<"verification_aborted">>,#{<<"state">>=>Back,<<"profile">>=>null,
                <<"auto_error">>=><<"Verification aborted">>,<<"auto_log">>=>Partial,
                <<"preview_log">>=>null,<<"preview">>=>null,<<"preview_main">>=>null}),
            throw(Cancelled);
        Class:Reason:Stack ->
            Failed = case Before of <<"queued">> -> <<"queued">>; _ -> <<"review">> end,
            Failure = case Reason of
                {work_error,Detail} -> erm_work_info:display(Detail,1200);
                _ -> <<"Verifier stopped before completing. Check the local diagnostic log.">>
            end,
            erm_work_info:ensure_failure_log(Log,Failure),
            change(S1,Pending,<<"verify_failed">>,#{<<"state">>=>Failed,<<"profile">>=>null,
                <<"auto_log">>=>Log,<<"auto_error">>=>Failure,<<"report_profile">>=>Profile}),
            case Reason of
                {work_error,Msg} -> require(false,[Msg," (log ",Log,")"]);
                _ -> erlang:raise(Class,Reason,Stack)
            end
    end,
    State = case {Before,Profile} of
        {<<"queued">>,_} -> <<"queued">>;
        {_,<<"check">>} -> <<"checked">>;
        _ -> <<"verified">>
    end,
    Result = #{<<"state">>=>State,<<"profile">>=>Profile},
    Approved = case Evidence of
        #{<<"resolution">>:=#{<<"commit">>:=Commit}=Receipt} when Profile =:= <<"eunit">> ->
            Result#{<<"resolution">>=>Receipt#{<<"verified">>:=true}};
        _ -> Result
    end,
    {S2,Passed} = change(S1,Pending,<<"passed">>,Approved),
    {S2,Passed,Log}.

heads(#{repo:=Repo},#{<<"onto">>:=Old,<<"integration">>:=New},true) ->
    {Repo,<<"main">>,Old,New};
heads(_,#{<<"path">>:=Path,<<"branch">>:=Branch,<<"base">>:=Old,<<"candidate">>:=New},false) ->
    {Path,Branch,Old,New}.

advance(S=#{repo:=Repo},I,Main,Opts) ->
    {Path,Branch,Expected,Target} = heads(S,I,Main),
    clean(Repo,Path,Branch,Expected),
    %% An unattended action must still own its lease and the exact tested
    %% tree after the integration run. This callback never comes from CLI.
    case Opts of
        #{pilot_gate:=Gate} -> ok = Gate(Target);
        _ -> ok
    end,
    %% After this point complete the Git update and ledger receipt together.
    erm_work_os:checkpoint(),
    case Main of
        true -> erm_work_os:progress({merge, applying, Target});
        false -> ok
    end,
    %% A cancellation arriving after the final checkpoint cannot interrupt
    %% publication or its ledger receipt. The caller still observes the actual
    %% result, and a process/host crash remains recoverable from the intent.
    erm_work_os:with_cancel(fun() -> false end, fun() ->
        State = case Main of true -> <<"integrating">>; false -> <<"accepting">> end,
        {S1,Pending} = change(S,I,<<"advance">>,#{<<"state">>=>State}),
        git(Path,["merge","--no-autostash","--no-overwrite-ignore","--ff-only",Target]),
        clean(Repo,Path,Branch,Target),
        advanced(S1,Pending,Main)
    end).

advanced(S,I,true) -> erm_work_store:finish(S,I);
advanced(S,I,false) -> change(S,I,<<"accepted">>,#{<<"state">>=><<"accepted">>}).

integrate(S=#{repo:=Repo,main:=Main,home:=Home},I,Profile,Reviewed,Opts) ->
    require(lists:member(Profile,[<<"compile">>,<<"eunit">>]), "Integration requires compile or eunit"),
    require(Reviewed =:= null orelse Profile =:= <<"eunit">>,"Reviewed resolutions require EUnit."),
    #{<<"path">>:=Path,<<"candidate">>:=Candidate,<<"branch">>:=Branch,<<"id">>:=Id,
      <<"scope">>:=Scope,<<"title">>:=Title} = I,
    erm_work_os:progress({merge, preparing, Candidate}),
    clean(Repo,Repo,<<"main">>,Main),
    clean(Repo,Path,Branch,Candidate),
    erm_work_os:checkpoint(),
    Commit = try
        case Reviewed of
            %% Main may have advanced after approval or during a batch.
            %% Build directly from the current head and candidate. The exact
            %% result still goes through integration EUnit before publication.
            null when Profile =:= <<"eunit">>, is_binary(map_get(<<"token">>,I)),
                      Main =/= map_get(<<"base">>,I) ->
                {Target,_,_} = erm_work_git:verification_preview(Repo,maps:get(<<"base">>,I),
                    Main,Candidate,Scope,<<"Merge ",Title/binary,"\n\nERM-Work: ",Id/binary>>),
                Target;
            null -> erm_work_git:merge_candidate(Repo,Main,Candidate,Scope,
                <<"Merge ",Title/binary,"\n\nERM-Work: ",Id/binary>>);
            _ -> Reviewed
        end
    catch throw:{work_error,Why} = Error ->
        %% Conflicts precede verification, so there may be no log. Retain
        %% the reason against this exact pair without advancing either ref.
        Block = #{<<"main">>=>Main, <<"candidate">>=>Candidate,
                  <<"reason">>=>erm_work_info:display(Why, 300)},
        ConflictLog = filename:join(Home,<<(erm_work_os:key())/binary,".log">>),
        Reason = erm_work_info:display(Why,1200),
        erm_work_info:ensure_failure_log(ConflictLog,Reason),
        {Next,Updated} = change(S,I,<<"merge_diagnostic">>,#{<<"auto_error">>=>Reason,<<"auto_log">>=>ConflictLog,
            <<"preview_log">>=>ConflictLog,<<"preview_main">>=>Main,<<"report_profile">>=>Profile}),
        erm_work_store:save(event(Next,maps:get(<<"id">>,Updated),<<"merge_blocked">>,Block)),
        throw(Error)
    end,
    erm_work_os:checkpoint(),
    erm_work_store:ref(S,I,<<"integration">>,Commit),
    {S1,I1} = change(S,I,<<"merge_candidate">>,#{<<"onto">>=>Main,<<"integration">>=>Commit}),
    erm_work_os:progress({merge, testing, Commit}),
    {S2,Verified,Log} = erm_work_pool:with_verification_mode(<<"fail_fast">>,
        fun() -> verify(S1,I1,Commit,Profile) end),
    erm_work_os:progress({merge, rechecking, Commit}),
    clean(Repo,Path,Branch,Candidate),
    {_,Done} = advance(S2,Verified,true,Opts),
    Done#{<<"log">>=>Log}.

reconcile(S,#{<<"resolution">>:=#{<<"queued">>:=true}}=I,<<"verifying">>) ->
    change(S,I,<<"verification_interrupted">>,#{<<"state">>=><<"queued">>,<<"profile">>=>null});
reconcile(S,I,<<"verifying">>) ->
    Next = case maps:get(<<"integration">>,I) of null -> <<"review">>; _ -> <<"queued">> end,
    change(S,I,<<"verification_interrupted">>,#{<<"state">>=>Next,<<"profile">>=>null});
reconcile(S=#{repo:=Repo},I,State) ->
    Main = State =:= <<"integrating">>,
    {Path,Branch,Old,New} = heads(S,I,Main),
    Head = oid(Repo,<<"refs/heads/",Branch/binary>>),
    clean(Repo,Path,Branch,Head),
    case Head of
        New -> advanced(S,I,Main);
        Old ->
            Next = case Main of true -> <<"queued">>; false -> <<"review">> end,
            change(S,I,<<"advance_interrupted">>,#{<<"state">>=>Next,<<"profile">>=>null});
        _ when Main, Head =:= map_get(main,S) ->
            %% The fast-forward may have landed before a crash and then
            %% acquired descendants. Complete only the missing ledger write.
            require(erm_work_git:merge_status(S,I) =:= {merged,New},"Head diverged. Inspect history."),
            advanced(S,I,true);
        _ -> require(false,"Head diverged. Inspect history.")
    end.

learning_receipt(#{main:=Main},I,Data) ->
    Info = maps:get(<<"learner">>,Data,#{}),
    Total = maps:get(<<"total">>,Info,null),
    Summary = erm_work_info:summary(Data,Main),
    require(maps:get(<<"current">>,Summary,false) andalso
            not lists:member(<<"learner">>,maps:get(<<"unavailable">>,Data,[])) andalso
            maps:get(<<"integration">>,I) =:= Main andalso
            maps:get(<<"source_commit">>,Info,null) =:= Main andalso
            maps:get(<<"ready">>,Info,false) =:= true andalso
            maps:get(<<"phase">>,Info,null) =:= <<"idle">> andalso
            is_integer(Total) andalso Total > 0 andalso maps:get(<<"completed">>,Info,null) =:= Total
            andalso lists:all(fun(K) -> maps:get(K,Info,null) =:= 0 end,
                              [<<"queued">>,<<"inflight_count">>,<<"failed_count">>]),
            "No fresh, complete ECAI observation for this exact main commit"),
    iolist_to_binary(["ecai:",Main,":",integer_to_binary(maps:get(<<"created_at">>,Data)),
                      ":",integer_to_binary(Total)]).

acknowledge(S=#{repo:=Repo,main:=Main,learning:=Jobs},I,Receipt,Deployment) ->
    #{<<"integration">>:=Head,<<"id">>:=Id} = I,
    require(string:trim(Receipt) =/= <<>>,"Record a reference to evidence"),
    require(ancestor(Repo,Head,Main),"Integration no longer on main"),
    case Deployment of
        true -> change(S,I,<<"deployment_verified">>,#{<<"state">>=><<"completed">>,<<"deployed">>=>Receipt});
        false ->
            {Match,Others} = lists:partition(fun(J) ->
                maps:get(<<"head">>,J) =:= Head andalso maps:get(<<"item">>,J) =:= Id
            end,Jobs),
            require(length(Match) =:= 1,"Missing learning job. Run recover first."),
            Next = case maps:get(<<"security">>,I) of null -> <<"completed">>; _ -> <<"pending_deployment">> end,
            Updated = (hd(Match))#{<<"receipt">>=>Receipt},
            S1 = event(S#{learning:=[Updated|Others]},Id,<<"learning_evidence">>,#{<<"reference">>=>Receipt}),
            change(S1,I,<<"learning_acknowledged">>,#{<<"state">>=>Next})
    end.

%% The item selector is deliberately independent of state and ranking.
action(Cmd,S,I,Opts,Data) ->
    Reviewable = reviewable(),
    Early = [<<"active">>,<<"exported">>,<<"received">>,<<"repair">>,<<"verification_queued">>|Reviewable],
    Open = Early ++ [<<"accepted">>,<<"queued">>],
    Follow = maps:get(<<"--onto-main">>,Opts,false),
    States = case Cmd of
        <<"abandon">> -> Open;
        <<"scope">> -> [<<"exported">>|Reviewable];
        <<"export">> -> [<<"active">>,<<"exported">>];
        <<"checkpoint">> -> Early;
        <<"repair">> when is_map_key(<<"--patch">>,Opts) -> [<<"review">>];
        <<"repair">> when Follow -> Open;
        <<"repair">> -> Early;
        <<"prepare">> -> [<<"received">>,<<"repair">>];
        <<"review">> -> Reviewable ++ [<<"verification_queued">>,<<"auto_verifying">>,<<"accepted">>,<<"queued">>];
        <<"verify">> -> Reviewable;
        Manual when Manual =:= <<"conflicts">>; Manual =:= <<"resolve_conflicts">>; Manual =:= <<"discard_resolution">> ->
            [<<"queued">>|Reviewable];
        <<"retry">> -> Reviewable;
        <<"abort">> -> [<<"verification_queued">>,<<"auto_verifying">>];
        <<"accept">> -> [<<"checked">>,<<"verified">>];
        <<"queue">> -> [<<"accepted">>];
        <<"merge">> -> [<<"queued">>];
        <<"learned">> -> [<<"pending_learning">>];
        <<"deployed">> -> [<<"pending_deployment">>];
        <<"retire">> -> [<<"completed">>];
        _ -> any
    end,
    #{<<"id">>:=Id,<<"state">>:=State,<<"candidate">>:=Candidate,<<"path">>:=Path} = I,
    require(States =:= any orelse lists:member(State,States), ["Cannot use that action while ",State]),
    Repo = maps:get(repo,S),
    Profile = maps:get(<<"--profile">>,Opts,<<"eunit">>),
    case Cmd of
        <<"conflicts">> -> erm_work_resolution:plan(S,I);
        <<"resolve_conflicts">> ->
            {Pin,Edits} = maps:get(resolution,Opts),
            verify_resolution(S,I,Pin,Edits);
        <<"discard_resolution">> -> erm_work_resolution:discard(S,I);
        <<"scope">> -> expand_scope(S,I,maps:get(<<"--scope">>,Opts));
        <<"hint">> -> erm_work_info:enrich(S,I);
        <<"history">> -> #{<<"events">>=>[E || E=#{<<"item">>:=K} <- maps:get(events,S), K =:= Id]};
        <<"path">> -> #{<<"path">>=>Path};
        <<"rename">> ->
            Title = erm_work_info:display(maps:get(<<"--title">>,Opts),80),
            require(Title =/= <<>>,"Provide a title"),
            element(2,change(S,I,<<"renamed">>,#{<<"title">>=>Title}));
        <<"abandon">> ->
            S1 = event(S,Id,<<"reason">>,#{<<"text">>=>maps:get(<<"--reason">>,Opts)}),
            element(2,change(S1,I,<<"abandoned">>,#{<<"state">>=><<"abandoned">>}));
        <<"checkpoint">> -> element(2,checkpoint(S,I));
        <<"repair">> when is_map_key(<<"--patch">>,Opts) ->
            repair_patch(S,I,maps:get(<<"--patch">>,Opts),maps:get(<<"--expect-candidate">>,Opts));
        <<"repair">> when Follow ->
            {Next,Child} = create(S,<<"Follow-up for ",(maps:get(<<"intent">>,I))/binary>>,
                                  maps:get(<<"scope">>,I),Data,maps:get(<<"security">>,I),Id),
            {After,Result} = export(Next,Child,true),
            Linked = event(After,Id,<<"replaced_by">>,#{<<"replacement">>=>maps:get(<<"id">>,Child)}),
            change(Linked,I,<<"superseded">>,#{<<"state">>=><<"superseded">>}),
            Result;
        C when C =:= <<"export">>; C =:= <<"repair">> -> element(2,export(S,I,C =:= <<"repair">>));
        <<"prepare">> -> erm_work_inbox:prepare(S,I);
        <<"abort">> -> erm_work_auto:abort(S,I);
        <<"review">> ->
            {From,To} = case maps:is_key(<<"--preview">>,Opts) of
                false -> {maps:get(<<"base">>,I),Candidate};
                true ->
                    Preview = maps:get(<<"preview">>,I,null),
                    Against = maps:get(<<"preview_main">>,I,null),
                    require(is_binary(Preview) andalso is_binary(Against),
                            "No merged preview. Check history or retry the candidate."),
                    require(Against =:= maps:get(main,S),"Main advanced. Retry before reviewing the preview."),
                    {Against,Preview}
            end,
            Diff = git(Repo,["diff","--no-ext-diff","--no-textconv","--no-color",From,To]),
            I#{<<"diff">>=>Diff,<<"review_base">>=>From,<<"review_commit">>=>To};
        <<"retry">> ->
            require(is_binary(Candidate) andalso oid(Repo,Candidate) =:= Candidate,"Missing candidate"),
            clean(Repo,Path,maps:get(<<"branch">>,I),maps:get(<<"base">>,I)),
            element(2,change(S,I,<<"retry_verification">>,
                #{<<"state">>=><<"verification_queued">>,<<"resolution">>=>null,<<"profile">>=>null,<<"auto_error">>=>null,
                  <<"auto_log">>=>null,<<"preview_log">>=>null,<<"preview">>=>null,<<"preview_main">>=>null,
                  <<"report_profile">>=>null,<<"eunit_scope">>=>null,<<"verification_strategy">>=>null,<<"verification_mode">>=>null,
                  <<"retry_from_main">>=>erm_work_auto:retry_baseline(I),
                  <<"retry_main">>=>case erm_work_auto:retry_baseline(I) of
                      Old when is_binary(Old), Old =/= map_get(main,S) -> maps:get(main,S);
                      _ -> null
                  end,
                  <<"verification_order">>=>length(maps:get(events,S))+1}));
        <<"verify">> ->
            {_,Passed,Log} = manual_verify(S,I,Profile),
            Passed#{<<"log">>=>Log};
        <<"accept">> ->
            require(maps:get(<<"profile">>,I) =/= null, "Verification is missing"),
            case maps:get(<<"preview_main">>,I,null) of
                Pinned when is_binary(Pinned) ->
                    require(Pinned =:= maps:get(main,S) andalso Pinned =:= oid(Repo,<<"refs/heads/main">>),
                            "Main advanced. Retry verification before accepting.");
                _ -> ok
            end,
            erm_work_resolution:with_preview(S,I,fun(_) -> element(2,advance(S,I,false,Opts)) end);
        <<"queue">> -> element(2,change(S,I,<<"queued">>,#{<<"state">>=><<"queued">>}));
        <<"merge">> -> erm_work_resolution:with_preview(S,I,fun(C) -> integrate(S,I,Profile,C,Opts) end);
        <<"recover">> when State =:= <<"auto_verifying">> ->
            erm_work_auto:recover(S,I);
        <<"recover">> -> element(2,restore(S,I));
        <<"learned">> ->
            Receipt = case maps:find(<<"--receipt">>,Opts) of
                {ok,R} -> R;
                error -> learning_receipt(S,I,Data)
            end,
            element(2,acknowledge(S,I,Receipt,false));
        <<"deployed">> -> element(2,acknowledge(S,I,maps:get(<<"--receipt">>,Opts),true));
        <<"retire">> ->
            require(Repo =/= Path,"Retire from the main checkout"),
            clean(Repo,Path,maps:get(<<"branch">>,I),Candidate),
            require(git(Path,["ls-files","--others"]) =:= <<>>,"Untracked or ignored files remain"),
            git(Repo,["worktree","remove",Path]),
            element(2,change(S,I,<<"retired">>,#{<<"state">>=><<"retired">>}))
    end.
