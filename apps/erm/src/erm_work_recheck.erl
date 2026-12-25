%% Revisit immutable blocked candidates, including those blocked before this
%% worker was installed. No inbox replay, checkout edits or Codex turn.
-module(erm_work_recheck).
-export([collect/1, blocked/1, pending/1, probe/2, publish/4, stamp/2, origin/1, expected/1]).
-import(erm_work_os,[require/2]).

%% A status report is repository-wide, independent of the visible search.
collect(S=#{items:=Items,main:=Main}) ->
    [(maps:with([<<"id">>,<<"title">>,<<"state">>,<<"base">>,<<"candidate">>,<<"scope">>,
                 <<"patch">>,<<"auto_error">>,<<"merge_check">>],I))#{<<"main">>=>Main}
     || I <- lists:reverse(Items), blocked(I), erm_work_git:merge_status(S,I) =:= unmerged].

blocked(#{<<"state">>:=State,<<"candidate">>:=C,<<"auto_error">>:=<<"Cannot merge ",_/binary>>})
  when is_binary(C), (State =:= <<"review">> orelse State =:= <<"queued">>) -> true;
blocked(_) -> false.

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
    erm_work_os:digest(term_to_binary({recheck_v1,Main,Revision,Identity},[deterministic])).

eligible(#{<<"state">>:=State,<<"token">>:=T,<<"candidate">>:=C,<<"base">>:=B}=I,Main)
  when is_binary(T), is_binary(C), is_binary(B), (State =:= <<"review">> orelse State =:= <<"queued">>) ->
    Saved = maps:get(<<"resolution">>,I,null),
    %% A previous automatic preview can be rebuilt after a batch advances
    %% main. A human decision always stays pinned to the approved inputs.
    Stale = case Saved of
        #{<<"automatic">>:=true,<<"verified">>:=true,<<"main">>:=Old} ->
            State =:= <<"queued">> andalso Main =/= Old andalso maps:get(<<"auto_error">>,I,null) =:= null;
        _ -> false
    end,
    (Stale orelse (blocked(I) andalso Saved =:= null)) andalso
        maps:get(<<"integration">>,I,null) =:= null andalso
        maps:get(<<"auto_job">>,I,null) =:= null andalso
        not is_map(maps:get(<<"codex_handoff">>,I,null));
eligible(_,_) -> false.

pending(#{main:=Main,items:=Items}=S) ->
    Revision = erm_work_merge_memory:revision(S),
    [{I,K} || I <- lists:reverse(Items), eligible(I,Main),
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
        Old = maps:get(<<"preview_main">>,I,null),
        require(not is_binary(Old) orelse Old =:= Main orelse
            element(1,erm_work_git:run(Repo,["merge-base","--is-ancestor",Old,Main])) =:= 0,
            "Main was rewritten. Review manually."),
        #{<<"conflicts">>:=Rows,<<"automatic">>:=Auto,<<"learned">>:=Learned} =
            erm_work_resolution:plan(S,I),
        #{<<"status">>=>case Rows of [] -> <<"clean">>; _ -> <<"blocked">> end,
          <<"reason">>=>case Rows of [] -> null; [Row|_] -> diagnostic(Row) end,
          <<"pending">>=>[Path || #{<<"path">>:=Path} <- Rows],
          <<"automatic">>=>lists:sort(maps:keys(Auto)),<<"learned">>=>Learned}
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
    case lists:member(I,Items) andalso stamp(S,I) =:= Key of
        false -> S;
        true ->
            Fields = #{<<"merge_check">>=>Result},
            case maps:get(<<"status">>,Result) of
                <<"clean">> -> enqueue(S,I,Fields);
                <<"blocked">> ->
                    %% A new overlap invalidates an older automatic preview.
                    %% Never remove or replace a human resolution here.
                    Current = Fields#{<<"auto_error">>=>maps:get(<<"reason">>,Result)},
                    New = case maps:get(<<"resolution">>,I,null) of
                        #{<<"automatic">>:=true} ->
                            Current#{<<"resolution">>=>null,<<"profile">>=>null,
                                     <<"preview">>=>null,<<"preview_main">>=>maps:get(main,S)};
                        _ -> Current
                    end,
                    element(1,erm_work_store:change(S,I,<<"merge_rechecked">>,New));
                _ -> element(1,erm_work_store:change(S,I,<<"merge_rechecked">>,Fields))
            end
    end.

enqueue(S=#{main:=Main,events:=Events},I,Fields) ->
    Reset = maps:from_keys([<<"profile">>,<<"auto_job">>,<<"auto_error">>,<<"auto_log">>,
        <<"preview">>,<<"preview_log">>,<<"preview_main">>,<<"report_profile">>,
        <<"resolution">>,<<"verification_mode">>,<<"eunit_scope">>,<<"auto_profile">>],null),
    Next = (maps:merge(Reset,Fields))#{<<"state">>=><<"verification_queued">>,
        <<"recheck_from">>=>maps:get(<<"state">>,I),<<"verification_order">>=>length(Events)+1,
        <<"verification_strategy">>=><<"merge_first">>,<<"retry_main">>=>Main,
        <<"retry_from_main">>=>maps:get(<<"preview_main">>,I,null)},
    element(1,erm_work_store:change(S,I,<<"clean_merge_queued">>,Next)).
