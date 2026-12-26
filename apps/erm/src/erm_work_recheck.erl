%% Revisit immutable blocked candidates, including those blocked before this
%% worker was installed. No inbox replay, checkout edits or Codex turn.
-module(erm_work_recheck).
-export([collect/1, blocked/1, pending/1, probe/2, publish/4, stamp/2, origin/1, expected/1]).
-import(erm_work_os,[require/2]).

%% A status report is repository-wide, independent of the visible search.
collect(S=#{items:=Items,main:=Main}) ->
    Legacy = legacy_blocks(S),
    [(maps:with([<<"id">>,<<"title">>,<<"state">>,<<"base">>,<<"candidate">>,<<"scope">>,
                 <<"patch">>,<<"auto_error">>,<<"merge_check">>],I))#{<<"main">>=>Main}
     || I <- lists:reverse(Items), is_blocked(I,Legacy), erm_work_git:merge_status(S,I) =:= unmerged].

blocked(#{<<"state">>:=State,<<"candidate">>:=C,<<"auto_error">>:=<<"Cannot merge ",_/binary>>})
  when is_binary(C), (State =:= <<"review">> orelse State =:= <<"queued">>) -> true;
%% Older workers could persist the hold without copying its diagnostic.
blocked(#{<<"state">>:=State,<<"candidate">>:=C,<<"merge_check">>:=#{<<"status">>:=<<"blocked">>}}=I)
  when is_binary(C), (State =:= <<"review">> orelse State =:= <<"queued">>) ->
    maps:get(<<"auto_error">>,I,null) =:= null andalso maps:get(<<"preview">>,I,null) =:= null;
blocked(_) -> false.

%% Some older queued items only have a merge_blocked history event. Do
%% one pass over the journal, and ignore superseded attempts and candidates.
legacy_blocks(S) ->
    Queued = maps:from_keys([Id || #{<<"state">>:=<<"queued">>,<<"id">>:=Id}=I <- maps:get(items,S),
                                   maps:get(<<"auto_error">>,I,null) =:= null],true),
    Events = case map_size(Queued) of 0 -> []; _ -> maps:get(events,S,[]) end,
    lists:foldl(fun
        (#{<<"item">>:=Id,<<"action">>:=<<"merge_blocked">>,<<"detail">>:=D},Acc)
          when is_map_key(Id,Queued) ->
            try json:decode(D) of
                #{<<"candidate">>:=C,<<"reason">>:=<<"Cannot merge ",_/binary>>} -> Acc#{Id=>C};
                _ -> maps:remove(Id,Acc)
            catch error:_ -> maps:remove(Id,Acc) end;
        (#{<<"item">>:=Id,<<"action">>:=A},Acc) when
            A =:= <<"verification">>; A =:= <<"auto_start">>; A =:= <<"prepared">>;
            A =:= <<"scope_expanded">>; A =:= <<"resolution_discarded">>;
            A =:= <<"clean_merge_queued">>; A =:= <<"verification_aborted">> ->
            maps:remove(Id,Acc);
        (_,Acc) -> Acc
    end,#{},Events).

is_blocked(#{<<"state">>:=<<"queued">>,<<"id">>:=Id,<<"candidate">>:=C}=I,Legacy) when is_binary(C) ->
    blocked(I) orelse (maps:get(<<"auto_error">>,I,null) =:= null andalso maps:get(Id,Legacy,null) =:= C);
is_blocked(I,_) -> blocked(I).

%% Preserve the already accepted worktree throughout background checks,
%% including abort, crash recovery and worker lease replacement.
origin(#{<<"recheck_from">>:=<<"queued">>}) -> <<"queued">>;
origin(_) -> <<"review">>.

expected(#{<<"recheck_from">>:=<<"queued">>,<<"candidate">>:=C}) -> C;
expected(#{<<"base">>:=B}) -> B.

stamp(#{main:=Main}=S,I) ->
    key(Main,erm_work_merge_memory:revision(S),I).

key(Main,Revision,I) ->
    Identity = maps:with([<<"id">>,<<"token">>,<<"codex_token">>,<<"base">>,
                          <<"candidate">>,<<"patch">>,<<"scope">>],I),
    erm_work_os:digest(term_to_binary({recheck_v4,Main,Revision,Identity},[deterministic])).

%% Revisit a failed queued verification only after main moves. This
%% includes a failed integration attempt, whose original commit remains
%% reachable through its private ref and history.
baseline(#{<<"integration">>:=H,<<"onto">>:=Old}) when is_binary(H) -> Old;
baseline(I) -> maps:get(<<"preview_main">>,I,null).

failed_queue(#{<<"state">>:=<<"queued">>,<<"auto_error">>:=Why}=I,Main)
  when is_binary(Why), Why =/= <<"Verification aborted">> ->
    Old = baseline(I),
    is_binary(Old) andalso Old =/= Main;
failed_queue(_,_) -> false.

eligible(#{<<"state">>:=State,<<"token">>:=T,<<"candidate">>:=C,<<"base">>:=B}=I,
         #{main:=Main}=S,Legacy)
  when is_binary(T), is_binary(C), is_binary(B), (State =:= <<"review">> orelse State =:= <<"queued">>) ->
    Saved = maps:get(<<"resolution">>,I,null),
    Automatic = case Saved of #{<<"automatic">>:=true} -> true; _ -> false end,
    %% Preserve all saved human decisions, aborts and live verifier leases.
    Stale = case Saved of
        #{<<"automatic">>:=true,<<"verified">>:=true,<<"main">>:=Old} when is_binary(Old) ->
            State =:= <<"queued">> andalso Main =/= Old andalso maps:get(<<"auto_error">>,I,null) =:= null;
        _ -> false
    end,
    Failed = failed_queue(I,Main),
    (Saved =:= null orelse Automatic) andalso
        (Stale orelse Failed orelse is_blocked(I,Legacy)) andalso
        (maps:get(<<"integration">>,I,null) =:= null orelse Failed) andalso
        maps:get(<<"auto_job">>,I,null) =:= null andalso
        (not is_map(maps:get(<<"codex_handoff">>,I,null)) orelse erm_work_inbox:codex_bound(S,I));
eligible(_,_,_) -> false.

pending(#{main:=Main,items:=Items}=S) ->
    Revision = erm_work_merge_memory:revision(S),
    Legacy = legacy_blocks(S),
    [{I,K} || I <- lists:reverse(Items), eligible(I,S,Legacy),
              K <- [key(Main,Revision,I)], due(I,K)].

due(#{<<"merge_check">>:=#{<<"key">>:=Key,<<"retry_after">>:=At}},Key) ->
    erlang:system_time(second) >= At;
due(#{<<"merge_check">>:=#{<<"key">>:=Key}},Key) -> false;
due(_,_) -> true.

%% Use the current ECAI dependency graph only for scheduling. Low fan-out
%% modules come first, with the oldest item first on ties.
%% Learning can propose a resolution only via the validated Git review index.
choose(_, [Only]) -> Only;
choose(Main,Pending) ->
    Snapshot = erm_work_info:snapshot(),
    case erm_work_info:summary(Snapshot,Main) of
        #{<<"current">>:=true} ->
            Weights = maps:from_list([{{A,M},length(Rel)} ||
                #{<<"app">>:=A,<<"module">>:=M,<<"related">>:=Rel} <- maps:get(<<"modules">>,Snapshot,[]), is_list(Rel)]),
            {_,_,Pair} = lists:min([{impact(I,Weights),N,P} ||
                               {N,{I,_}=P} <- lists:enumerate(Pending)]),
            Pair;
        _ -> hd(Pending)
    end.

impact(#{<<"auto_error">>:=Reason},Weights) when is_binary(Reason) ->
    case re:run(Reason,
                <<"^Cannot merge apps/([^/]+)/src/([^/ ]+)[.]erl[.] ">>,[{capture,[1,2],binary}]) of
        {match,[App,Module]} -> min(64,maps:get({App,Module},Weights,32));
        _ -> 32
    end;
impact(_,_) -> 32.

%% Process at most one plan per poll. Expensive Git and isolated ECAI work
%% happens outside native.lock. An unchanged real conflict is checked once.
probe(S=#{repo:=Repo,main:=Main},Pending) ->
    {I,Key} = choose(Main,Pending),
    Result = try
        Old = baseline(I),
        case maps:get(<<"integration">>,I,null) of
            null -> ok;
            H ->
                C = maps:get(<<"candidate">>,I),
                require(erm_work_git:git(Repo,["show","-s","--format=%P",H]) =:=
                        <<Old/binary," ",C/binary>>, "Previous integration parents changed.")
        end,
        require(not is_binary(Old) orelse Old =:= Main orelse
            element(1,erm_work_git:run(Repo,["merge-base","--is-ancestor",Old,Main])) =:= 0,
            "Main was rewritten. Review manually."),
        #{<<"conflicts">>:=Rows,<<"automatic">>:=Auto,<<"learned">>:=Learned,
          <<"premerge">>:=Proof} =
            erm_work_resolution:plan(S,I),
        #{<<"status">>=>case Rows of [] -> <<"clean">>; _ -> <<"blocked">> end,
          <<"reason">>=>case Rows of [] -> null; [Row|_] -> diagnostic(Row) end,
          <<"pending">>=>[Path || #{<<"path">>:=Path} <- Rows],
          <<"automatic">>=>lists:sort(maps:keys(Auto)),<<"learned">>=>Learned,
          <<"premerge">>=>Proof}
    catch
        throw:{work_error,Why} ->
            %% A temporarily busy chat or dirty tree should not starve the
            %% rest of the queue, or trigger another attempt every 350 ms.
            Held = #{<<"status">>=><<"deferred">>,<<"reason">>=>erm_work_info:display(Why,300)},
            case transient(Why) of
                true -> Held#{<<"retry_after">>=>erlang:system_time(second)+60};
                false -> Held
            end
    end,
    {I,Key,Result#{<<"main">>=>Main,<<"key">>=>Key}}.

%% Use the same diagnostic as the verifier for a delete/modify overlap.
diagnostic(#{<<"kind">>:=<<"modify_delete">>,<<"path">>:=Path}) ->
    <<"Cannot merge addition, deletion, rename or mode conflict on ",Path/binary>>;
diagnostic(#{<<"reason">>:=Why}) -> Why.

transient(<<"Close this item",_/binary>>) -> true;
transient(<<"Recover the interrupted Codex",_/binary>>) -> true;
transient(<<"Uncommitted work in ",_/binary>>) -> true;
transient(<<"Managed worktree missing",_/binary>>) -> true;
transient(Why) -> binary:match(Why,<<" in progress. Resolve it in ">>) =/= nomatch.

publish(S=#{items:=Items},I,Key,Result) ->
    %% An editor, replacement patch, rewrite or other worker may have won.
    case lists:member(I,Items) andalso stamp(S,I) =:= Key andalso
         eligible(I,S,legacy_blocks(S)) andalso due(I,Key) of
        false -> S;
        true ->
            Fields = #{<<"merge_check">>=>Result},
            case maps:get(<<"status">>,Result) of
                <<"clean">> -> enqueue(S,I,Fields);
                <<"blocked">> ->
                    %% A new overlap invalidates an older automatic preview.
                    %% Never remove or replace a human resolution here.
                    New = Fields#{<<"auto_error">>=>maps:get(<<"reason">>,Result),
                                  <<"integration">>=>null,<<"onto">>=>null,<<"preview_main">>=>maps:get(main,S),
                                  <<"resolution">>=>null,<<"profile">>=>null,<<"preview">>=>null},
                    element(1,erm_work_store:change(S,I,<<"merge_rechecked">>,New));
                _ -> element(1,erm_work_store:change(S,I,<<"merge_rechecked">>,Fields))
            end
    end.

enqueue(S=#{main:=Main,events:=Events},I,Fields) ->
    Reset = maps:from_keys([<<"integration">>,<<"onto">>,<<"profile">>,<<"auto_job">>,<<"auto_error">>,<<"auto_log">>,
        <<"preview">>,<<"preview_log">>,<<"preview_main">>,<<"report_profile">>,
        <<"resolution">>,<<"verification_mode">>,<<"eunit_scope">>,<<"auto_profile">>],null),
    Next = (maps:merge(Reset,Fields))#{<<"state">>=><<"verification_queued">>,
        <<"recheck_from">>=>maps:get(<<"state">>,I),<<"verification_order">>=>length(Events)+1,
        <<"verification_strategy">>=><<"merge_first">>,<<"retry_main">>=>Main,
        <<"retry_from_main">>=>baseline(I)},
    element(1,erm_work_store:change(S,I,<<"clean_merge_queued">>,Next)).
