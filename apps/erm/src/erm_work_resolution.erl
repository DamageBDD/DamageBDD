%% An explicit, local review of one immutable merge. Never rebase the work
%% branch, migrate the Codex journal or install a repository merge driver.
-module(erm_work_resolution).
-export([plan/2, submit/5, with_preview/3, discard/2]).
-import(erm_work_os,[require/2,digest/1]).
-import(erm_work_git,[git/2,oid/2]).

-import(erm_codex_store,[binding/2]).

identity(I) ->
    Fields = maps:with([<<"id">>,<<"base">>,<<"candidate">>,<<"scope">>,<<"token">>,
                        <<"codex_token">>,<<"patch">>,<<"branch">>,<<"path">>],I),
    digest(term_to_binary(Fields,[deterministic])).

%% Do not hold a lock while a person edits. A second selection check in
%% erm_work and this digest protect against changes while the editor is open.
pin(I,Chat,Git) ->
    Stamp = digest([identity(I),Chat,Git]),
    <<Stamp/binary,Git/binary>>.

check_item(S=#{repo:=Repo,main:=Main},I) ->
    #{<<"state">>:=State,<<"base">>:=Base,<<"candidate">>:=Candidate,
      <<"branch">>:=Branch,<<"path">>:=Path} = I,
    require(lists:member(State,[<<"review">>,<<"checked">>,<<"verified">>,<<"queued">>])
            andalso is_binary(Candidate) andalso (Base =/= Main orelse is_map(maps:get(<<"resolution">>,I,null)))
            andalso maps:get(<<"auto_job">>,I,null) =:= null
            andalso erm_work_git:merge_status(S,I) =:= unmerged,
            "Select an unmerged candidate with changes on main."),
    Expected = case State of <<"queued">> -> Candidate; _ -> Base end,
    erm_work_git:clean(Repo,Path,Branch,Expected).

plan(S=#{repo:=Repo,main:=Main},I) ->
    check_item(S,I),
    erm_codex_store:with_idle(binding(S,I),fun(Chat) ->
        #{<<"base">>:=Base,<<"candidate">>:=Candidate,<<"scope">>:=Scope} = I,
        {Git,Rows} = erm_work_git:conflict_plan(Repo,Base,Main,Candidate,Scope),
        #{<<"pin">>=>pin(I,Chat,Git),<<"conflicts">>=>previous(Repo,I,Git,Rows)}
    end).

%% Let the user correct a failed attempt or inspect an approved result after
%% reopening Workbench. Even a saved result must be reviewed again on edit.
previous(Repo,I,Git,Rows) ->
    Identity = identity(I),
    case maps:get(<<"resolution">>,I,null) of
        #{<<"plan">>:=Git,<<"input">>:=Identity,<<"commit">>:=Commit} ->
            [begin
                Text = erm_work_git:raw(Repo,["cat-file","blob",<<Commit/binary,":",Path/binary>>]),
                erm_work_git:check_resolution(Text),
                Row#{<<"proposed">>:=Text}
             end || #{<<"path">>:=Path}=Row <- Rows];
        _ -> Rows
    end.

submit(S=#{repo:=Repo,main:=Main},I,Pin,Edits,Verify) ->
    check_item(S,I),
    erm_codex_store:with_idle(binding(S,I),fun(Chat) ->
        require(is_binary(Pin) andalso byte_size(Pin) =:= 128,"Invalid conflict review."),
        <<_:64/binary,Git/binary>> = Pin,
        require(pin(I,Chat,Git) =:= Pin,
                "The work item or Codex history changed. Reopen conflict review."),
        #{<<"id">>:=Id,<<"title">>:=Title,<<"base">>:=Base,<<"candidate">>:=Candidate,
          <<"scope">>:=Scope,<<"state">>:=State} = I,
        Message = <<"Merge ",Title/binary,"\n\nERM-Work: ",Id/binary>>,
        Target = erm_work_git:resolve_conflicts(Repo,Base,Main,Candidate,Scope,Git,Edits,Message),
        erm_work_os:checkpoint(),
        Tree = git(Repo,["rev-parse",<<Target/binary,"^{tree}">>]),
        Receipt = #{<<"plan">>=>Git,<<"input">>=>identity(I),<<"main">>=>Main,
                    <<"candidate">>=>Candidate,<<"commit">>=>Target,<<"tree">>=>Tree,
                    <<"edits">>=>digest(term_to_binary(Edits,[deterministic])),
                    <<"paths">>=>lists:sort(maps:keys(Edits)),<<"verified">>=>false,
                    <<"queued">>=>State =:= <<"queued">>},
        erm_work_store:ref(S,I,<<"preview">>,Target),
        Verify(Target,Receipt)
    end).

%% Reuse only the exact reviewed two-parent commit. The ordinary integration
%% path still runs EUnit a second time and rechecks the heads before advancing.
with_preview(S=#{repo:=Repo,main:=Main},I=#{<<"resolution">>:=R},Fun) when is_map(R) ->
    erm_codex_store:with_idle(binding(S,I),fun(_) ->
        #{<<"id">>:=Id,<<"candidate">>:=Candidate,<<"scope">>:=Scope,<<"base">>:=Base} = I,
        Commit = maps:get(<<"commit">>,R),
        Ref = <<"refs/erm/preview/",Id/binary,"/",Commit/binary>>,
        require(maps:get(<<"verified">>,R) =:= true andalso maps:get(<<"input">>,R) =:= identity(I)
                andalso maps:get(<<"main">>,R) =:= Main andalso maps:get(<<"candidate">>,R) =:= Candidate
                andalso maps:get(<<"preview">>,I,null) =:= Commit
                andalso maps:get(<<"preview_main">>,I,null) =:= Main
                andalso oid(Repo,Ref) =:= Commit andalso oid(Repo,<<"refs/heads/main">>) =:= Main
                andalso erm_work_git:merge_status(S,I) =:= unmerged
                andalso git(Repo,["rev-list","--parents","-1",Commit]) =:=
                    <<Commit/binary," ",Main/binary," ",Candidate/binary>>
                andalso git(Repo,["rev-parse",<<Commit/binary,"^{tree}">>]) =:= maps:get(<<"tree">>,R),
                "Resolution missing, stale or unverified. Reopen Resolve conflicts or discard the resolution."),
        Allowed = erm_work_git:validate_delta(Repo,Base,Candidate,Scope),
        Changes = erm_work_git:validate_delta(Repo,Main,Commit,Scope),
        require(Changes -- Allowed =:= [],"Resolution edits files outside the proposal."),
        Fun(Commit)
    end);
with_preview(_,_,Fun) -> Fun(null).

discard(S,I) ->
    check_item(S,I),
    require(is_map(maps:get(<<"resolution">>,I,null)),"No saved resolution."),
    erm_codex_store:with_idle(binding(S,I),fun(_) ->
        State = case maps:get(<<"state">>,I) of <<"queued">> -> <<"queued">>; _ -> <<"review">> end,
        Reset = maps:from_keys([<<"resolution">>,<<"preview">>,<<"preview_main">>,<<"preview_log">>,
            <<"auto_error">>,<<"auto_log">>,<<"profile">>,<<"report_profile">>,<<"eunit_scope">>,
            <<"verification_strategy">>,<<"verification_mode">>,<<"integration">>,<<"onto">>], null),
        element(2,erm_work_store:change(S,I,<<"resolution_discarded">>,Reset#{<<"state">>=>State}))
    end).
