%% Read-only projection of erm_work_info:enrich_all/2. A stage marker is
%% a summary of the current item, never authority to execute an action.
-module(erm_work_visual_model).
-export([group/1, stages/1, retryable/1, outcome/1]).

-spec group(map()) -> attention | running | waiting | ready | merged | other.
group(Item) -> element(1, project(Item)).

%% Worktree, Patch, Checks, Accept on work branch, Local main.
-spec stages(map()) -> [done | current | blocked | pending | unknown].
stages(Item) ->
    case project(Item) of
        {_, unknown} -> lists:duplicate(5, unknown);
        {_, N, Marker} ->
            lists:duplicate(N-1, done) ++ [Marker | lists:duplicate(5-N, pending)]
    end.

%% The Git observation takes priority over a missing or outdated ledger.
project(#{<<"state">> := S}) when S =:= <<"abandoned">>; S =:= <<"superseded">> ->
    {other, unknown};
project(#{<<"merge_status">> := <<"merged">>, <<"state">> := S})
  when S =:= <<"pending_learning">>; S =:= <<"pending_deployment">>;
       S =:= <<"completed">>; S =:= <<"retired">> ->
    {merged, 5, done};
project(#{<<"merge_status">> := <<"unmerged">>, <<"state">> := S} = I) ->
    stage(S, maps:get(<<"status_label">>, I, <<>>), I);
project(_) -> {attention, unknown}.

%% A manual in-flight ledger state seen after refresh requires recovery.
%% A live foreground job is signalled separately by the Workbench.
stage(<<"integrating">>, _, _) -> {attention, 5, blocked};
stage(<<"accepting">>, _, _) -> {attention, 4, blocked};
stage(<<"verifying">>, _, #{<<"integration">> := SHA}) when is_binary(SHA) ->
    {attention, 5, blocked};
stage(<<"verifying">>, _, _) -> {attention, 3, blocked};
stage(<<"creating">>, _, _) -> {attention, 1, blocked};
stage(_, <<"Recovery needed">>, _) -> {attention, 1, blocked};
stage(_, <<"Checkout needs attention">>, _) -> {attention, 1, blocked};
stage(_, <<"Snapshot missing">>, _) -> {attention, 2, blocked};
stage(<<"repair">>, _, _) -> {attention, 2, blocked};
stage(S, _, _) when S =:= <<"active">>; S =:= <<"exported">> -> {waiting, 2, current};
stage(<<"received">>, _, _) -> {ready, 2, current};
stage(<<"verification_queued">>, _, _) -> {waiting, 3, current};
stage(<<"auto_verifying">>, _, _) -> {running, 3, current};
stage(<<"queued">>, <<"Ready to merge">>, I) ->
    case failed(I) orelse invalid_resolution(I) of
        true -> {attention, 5, blocked};
        false -> {ready, 5, current}
    end;
stage(<<"queued">>, _, _) -> {attention, 5, blocked};
stage(<<"accepted">>, _, _) -> {ready, 5, current};
stage(<<"review">>, <<"Ready for review">>, I) ->
    case failed(I) orelse invalid_resolution(I) of
        true -> {attention, 3, blocked};
        false -> {ready, 3, current}
    end;
stage(<<"review">>, _, _) -> {attention, 3, blocked};
stage(<<"checked">>, _, _) -> {ready, 3, current};
stage(<<"verified">>, _, I) ->
    Profile = maps:get(<<"profile">>, I, null),
    Main = maps:get(<<"main_head">>, I, null),
    PreviewMain = maps:get(<<"preview_main">>, I, null),
    case (Profile =:= <<"compile">> orelse Profile =:= <<"eunit">>) andalso
         (PreviewMain =:= null orelse PreviewMain =:= Main) andalso
         not failed(I) andalso not invalid_resolution(I) of
        true -> {ready, 4, current};
        false -> {attention, 3, blocked}
    end;
stage(_, _, _) -> {attention, unknown}.

failed(I) -> maps:get(<<"auto_error">>, I, null) =/= null.

invalid_resolution(I) ->
    case maps:get(<<"resolution">>, I, null) of
        null -> false;
        #{<<"verified">> := true, <<"main">> := Main, <<"commit">> := P}
          when is_binary(Main), is_binary(P) ->
            Main =/= maps:get(<<"main_head">>, I, null) orelse P =/= maps:get(<<"preview">>, I, null);
        _ -> true
    end.

%% Restrict the shortcut to a pinned failed review. The caller must also
%% check foreground-job state and revalidate identity before dispatch.
-spec retryable(map()) -> boolean().
retryable(#{<<"merge_status">> := <<"unmerged">>, <<"state">> := <<"review">>,
            <<"status_label">> := <<"Verification failed">>, <<"actions">> := Actions} = I)
  when is_list(Actions) ->
    lists:member(<<"retry">>, Actions) andalso not lists:member(<<"abort">>, Actions) andalso
    maps:get(<<"auto_error">>, I, null) =/= <<"Verification aborted">> andalso
    lists:all(fun(K) -> V = maps:get(K, I, null), is_binary(V) andalso V =/= <<>> end,
              [<<"id">>, <<"repository">>, <<"candidate">>, <<"patch">>, <<"main_head">>, <<"token">>]) andalso
    lists:all(fun(K) -> maps:get(K, I, null) =:= null end,
              [<<"resolution">>, <<"auto_job">>, <<"codex_handoff">>, <<"integration">>,
               <<"merged_commit">>, <<"active_job">>, <<"job">>]);
retryable(_) -> false.

%% Presentation only. Read plain, already redacted EUnit output. An unfamiliar
%% format keeps the excerpt and never affects eligibility or workflow state.
outcome(Text) ->
    Stats = case re:run(Text, <<"Failed: *([0-9]+)\\. *Skipped: *([0-9]+)\\. *Passed: *([0-9]+)\\.">>,
                        [{capture,all_but_first,binary}]) of
        {match,[F,S,P]} -> [F," failed    ",P," passed    ",S," skipped"];
        _ -> []
    end,
    Pair = case re:run(Text, <<"\\{expected, *([a-zA-Z0-9_@.-]{1,48})\\},\\s*"
                               "\\{value, *([a-zA-Z0-9_@.-]{1,48})\\}">>,
                       [{capture,all_but_first,binary}]) of
        {match,[Expected,Actual]} -> ["Expected ",Expected,", got ",Actual];
        _ -> []
    end,
    unicode:characters_to_binary(lists:join("     ·     ",[P0 || P0 <- [Pair,Stats], P0 =/= []])).
