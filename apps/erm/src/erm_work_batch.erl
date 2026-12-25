%% A batch is an ordered set of existing approvals. Every merge retains its
%% own integration commit, EUnit run, recovery boundary and learning job.
-module(erm_work_batch).
-export([plan/1,run/2]).
-import(erm_work_os,[require/2,checkpoint/0]).

plan(S) ->
    {Plan,_} = collect(S),
    Plan#{<<"blocked">>=>erm_work_recheck:collect(S)}.

collect(#{repo:=Repo,home:=Home,main:=Main,items:=Items}=S) ->
    _ = erm_work_trust:observe(Repo),
    Queued = [I || I=#{<<"state">>:=<<"queued">>} <- Items],
    Rows = erm_work_info:enrich_all(S,Queued),
    {Eligible,Held} = lists:partition(fun({_,Row}) -> ready(Row) end,lists:zip(Queued,Rows)),
    Ready = [I || {_,I} <- lists:keysort(1,[{order(I),I} || {I,_} <- Eligible])],
    %% Hash the complete private records, including revisions, receipts,
    %% candidate IDs and approval times. Expose only the review summary.
    Pin = erm_work_os:digest(term_to_binary({merge_ready_v1,Repo,Home,Main,Ready},[deterministic])),
    {#{<<"main">>=>Main,<<"pin">>=>Pin,
       <<"items">>=>[maps:with([<<"id">>,<<"title">>,<<"candidate">>,<<"scope">>,<<"preview">>],I)
                       || I <- Ready],
       <<"skipped">>=>[skip(I,held_reason(Row)) || {I,Row} <- Held]},Ready}.

%% The accepted work branch is a prerequisite. An interactive resolution
%% entered *after* queuing still needs a person to inspect both diffs.
manual_after_queue(#{<<"resolution">>:=R}) when is_map(R) ->
    maps:get(<<"queued">>,R,true) =/= false andalso maps:get(<<"automatic">>,R,false) =/= true;
manual_after_queue(_) -> false.

ready(#{<<"state">>:=<<"queued">>,<<"merge_status">>:=<<"unmerged">>,
        <<"profile">>:=P,<<"actions">>:=Actions,<<"status_label">>:=<<"Ready to merge">>}=I) ->
    (P =:= <<"eunit">> orelse P =:= <<"compile">>) andalso
    maps:get(<<"auto_job">>,I,null) =:= null andalso maps:get(<<"auto_error">>,I,null) =:= null
    andalso maps:get(<<"integration">>,I,null) =:= null
    andalso not manual_after_queue(I) andalso lists:member(<<"merge">>,Actions);
ready(_) -> false.

held_reason(#{<<"auto_error">>:=Why}) when is_binary(Why) -> Why;
held_reason(#{<<"profile">>:=<<"check">>}) ->
    <<"Only a structural check passed. Verify this item separately.">>;
held_reason(I) ->
    case manual_after_queue(I) of
        true -> <<"Inspect the reviewed resolution and merge this item individually.">>;
        false -> maps:get(<<"hint">>,I,<<"Check this work item individually.">>)
    end.

%% A manually reviewed tree cannot be transplanted. Put it first, then
%% automatic previews, then ordinary approvals in queue order.
order(#{<<"updated">>:=Time,<<"id">>:=Id}=I) ->
    Priority = case maps:get(<<"resolution">>,I,null) of
        #{<<"automatic">>:=true} -> 1;
        R when is_map(R) -> 0;
        _ -> 2
    end,
    {Priority,Time,Id}.

%% The caller holds the verifier gate across the batch. Release the ledger
%% between items, and reload it after every integrating or failed action.
run(WithStore,Pin) ->
    {#{<<"pin">>:=Current,<<"main">>:=Main},Ready} = WithStore(fun collect/1),
    require(Current =:= Pin,"Main or the ready queue changed. Review a new batch."),
    require(Ready =/= [],"No approved work items are ready to merge."),
    loop(WithStore,Ready,Main,[],[]).

loop(_,[],Main,Done,Skipped) ->
    report(Main,Done,lists:reverse(Skipped),<<"complete">>);
loop(WithStore,[I=#{<<"id">>:=Id}|Rest],Main,Done,Skipped) ->
    Result = try
        checkpoint(),
        process_item(WithStore,Main,I)
    catch
        throw:{work_cancelled,Why} -> {stop,<<"cancelled">>,Why};
        throw:{work_error,<<"Cannot merge ",_/binary>>=Why} -> {skip,Why};
        throw:{work_error,Why} -> {stop,<<"stopped">>,Why};
        _:_ -> {stop,<<"stopped">>,<<"Check the ledger and Git history before continuing.">>}
    end,
    case Result of
        {merged,Head} -> loop(WithStore,Rest,Head,[Id|Done],Skipped);
        {skip,Reason} -> loop(WithStore,Rest,Main,Done,[skip(I,Reason)|Skipped]);
        {stop,Status,Reason} ->
            Remaining = [skip(N,<<"Batch stopped before this item.">>) || N <- Rest],
            report(Main,Done,lists:reverse([skip(I,Reason)|Skipped],Remaining),Status)
    end.

skip(#{<<"id">>:=Id},Reason) ->
    #{<<"id">>=>Id,<<"reason">>=>erm_work_info:display(Reason,400)}.

report(Main,Done,Skipped,Status) ->
    #{<<"main">>=>Main,<<"merged">>=>lists:reverse(Done),<<"skipped">>=>Skipped,
      <<"status">>=>Status}.

process_item(WithStore,Main,I) ->
    Result = WithStore(fun(S) ->
        ensure_current(S,Main,I),
        case maps:get(<<"resolution">>,I,null) of
            #{<<"main">>:=Old,<<"automatic">>:=true} when Old =/= Main ->
                refresh(S,I);
            #{<<"main">>:=Old} when Old =/= Main ->
                {skip,<<"Main advanced. Review the saved manual resolution again.">>};
            _ ->
                require(ready(erm_work_info:enrich(S,I)),"Item no longer ready to merge."),
                checkpoint(),
                #{<<"integration">>:=New,<<"state">>:=<<"pending_learning">>} =
                    erm_work_flow:action(<<"merge">>,S,I,#{<<"--profile">>=><<"eunit">>,batch=>true},#{}),
                {merged,New}
        end
    end),
    case Result of
        {refreshed,Updated} -> process_item(WithStore,Main,Updated);
        _ -> Result
    end.

ensure_current(#{repo:=Repo,main:=Head}=S,Main,#{<<"id">>:=Id}=I) ->
    _ = erm_work_trust:observe(Repo),
    require(Main =:= Head andalso erm_work_store:resolve(S,Id) =:= I,
            "Main or a queued item changed during the batch. Review a new plan.").

%% An earlier item in this confirmed batch may have advanced main. Only a
%% fresh, entirely automatic resolution can replace an automatic preview.
%% Never reuse its old verification result or an interactive draft.
refresh(S,I) ->
    case erm_work_resolution:plan(S,I) of
        #{<<"conflicts">>:=[],<<"pin">>:=Pin,<<"automatic">>:=Edits} ->
            New = erm_work_flow:action(<<"resolve_conflicts">>,S,I,#{resolution=>{Pin,Edits}},#{}),
            {refreshed,maps:remove(<<"log">>,New)};
        _ -> {skip,<<"New conflict after an earlier merge. Review this item individually.">>}
    end.
