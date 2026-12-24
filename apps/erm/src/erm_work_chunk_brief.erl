%% Describe just the three alternatives in one diff3 block. These hints
%% never select a side. Keep arbitrary source out of labels and the VM's
%% atom table, including when the input is an incomplete Erlang clause.
-module(erm_work_chunk_brief).
-export([describe/2, review/2, references/1]).

-define(SCAN_LIMIT, 65536).

-spec describe(binary(), map()) -> binary().
describe(_, #{main := B, candidate := B, base := B}) ->
    <<"Both versions match the base here.">>;
describe(Path, #{main := M, candidate := C, base := B}) ->
    Kind = kind(Path),
    case M =:= C of
        true -> iolist_to_binary(["Both versions make the same change. Main ", change(Kind,B,M), "."]);
        false -> iolist_to_binary(["Main ",change(Kind,B,M),". The candidate ",change(Kind,B,C),"."])
    end.

kind(Path) ->
    case filename:extension(Path) of
        Ext when Ext =:= <<".erl">>; Ext =:= <<".hrl">>; Ext =:= <<".escript">> -> erlang;
        _ -> text
    end.

change(_,B,B) -> "keeps the base";
change(_,B,<<>>) -> ["removes ",lines(B)];
change(erlang,B,T) when byte_size(B)+byte_size(T) =< ?SCAN_LIMIT ->
    %% A moved button can have new guards or logic. Claim only the
    %% dispatch change, never that the handler's behaviour is identical.
    Handler = <<"^handle_info\\(\\{gtkgs, (wb_[a-z0-9_]{1,40}), click,">>,
    Click = <<"^click\\((wb_[a-z0-9_]{1,40}),">>,
    Old = ordsets:subtract(names(B,Handler), names(T,Handler)),
    New = ordsets:subtract(names(T,Click), names(B,Click)),
    case ordsets:intersection(Old,New) of
        [] -> describe_source(B,T);
        [Button] -> ["moves ",button(Button)," to click/2"];
        Many -> ["moves ",integer_to_binary(length(Many))," button handlers to click/2"]
    end;
change(_,B,T) -> counts(B,T).

button(<<"wb_copy">>) -> "Copy path";
button(<<"wb_start_worker">>) -> "Start worker";
button(<<"wb_stop_worker">>) -> "Stop worker";
button(<<"wb_",Name/binary>>) -> binary:replace(Name,<<"_">>,<<" ">>,[global]).

%% Recognise common UI changes by newly present structural fragments.
%% Do not quote arbitrary captions, comments, paths or string literals.
describe_source(B,T) ->
    Features = [
        {<<"register(wb_slow_verifier,">>, "tests the UI while verification is running"},
        {<<"OldMerge = W(wb_merge)">>, "saves the original Merge button for a later check"},
        {<<"handle_info({work_progress,">>, "adds progress handling for background work"},
        {<<"#{merge_progress := Merge, rows :=">>, "allows selection while merge checks run"},
        {<<"erm_work:perform_scope(">>, "adds scope confirmation handling"},
        {<<"start_release(Repo,Head,S)">>, "adds release confirmation handling"},
        {<<"handle_info({gtkgs, wb_pool_">>, "adds verifier settings handlers"},
        {<<"handle_info({gtkgs, wb_retry_eligible,">>, "handles Retry eligible"},
        {<<"click(_, S) ->">>, "adds a fallback for unhandled clicks"},
        {<<"set(wb_pool_apply,">>, "updates when verifier controls are enabled"},
        {<<"highlight(">>, "updates how selected cards are highlighted"},
        {<<"previewed := undefined">>, "clears the preview status"},
        {<<"selected := undefined">>, "clears the selection"},
        {<<"wb_pool_workers,">>, "includes verifier settings in the control list"},
        {<<"wb_conflicts ->">>, "changes the placement of conflict actions"}
    ],
    Removed = [
        {<<"wb_codex,">>, "drops the chat button from this list"},
        {<<"{Name, _, Text, Tip} <- actions()">>, "removes the shared action buttons here"}
    ],
    case [Label || {Key,Label} <- Features, added(Key,B,T)] ++
         [Label || {Key,Label} <- Removed, added(Key,T,B)] of
        [] -> describe_forms(B,T);
        [Only] -> Only;
        ["adds " ++ First,"adds " ++ Second|_] -> ["adds ",First," and ",Second];
        [First,Second|_] -> [First," and ",Second]
    end.

added(Key,B,T) -> binary:match(T,Key) =/= nomatch andalso binary:match(B,Key) =:= nomatch.

describe_forms(B,T) ->
    Pattern = <<"^(-?[a-z][a-zA-Z_0-9]{0,31})[ \\t]*\\(">>,
    Before = names(B,Pattern),
    After = names(T,Pattern),
    case {ordsets:subtract(After,Before),ordsets:subtract(Before,After),After} of
        {[],[],[]} -> counts(B,T);
        {[],[],[Name]} -> ["edits ",form(Name)];
        {[],[],_} -> counts(B,T);
        {[],[Name|_],_} -> ["removes ",form(Name)," here"];
        {[Name|_],[],_} -> ["adds ",form(Name)];
        {[New|_],[Old|_],_} -> ["replaces ",form(Old)," with ",form(New)," here"]
    end.

form(<<"-",Name/binary>>) -> ["the ",Name," declaration"];
form(Name) -> ["code for ",Name].

names(T,Pattern) ->
    case re:run(T,Pattern,[global,multiline,{capture,[1],binary}]) of
        nomatch -> [];
        {match,Hits} -> lists:usort([Name || [Name] <- Hits])
    end.

counts(<<>>,T) -> ["adds ", lines(T)];
counts(B,T) ->
    case {lines(B),lines(T)} of
        {N,N} -> ["edits ",N];
        {Old,New} -> ["replaces ",Old," with ",New]
    end.

lines(B) ->
    N = newlines(B) + case binary:last(B) of $\n -> 0; _ -> 1 end,
    case N of 1 -> "one line"; _ -> [integer_to_binary(N)," lines"] end.

newlines(<<H:8192/binary,Rest/binary>>) -> newlines(Rest) + length(binary:matches(H,<<"\n">>));
newlines(T) -> length(binary:matches(T,<<"\n">>)).

%% A note can mention literal identifiers. Only bounded ASCII names are
%% looked up, never a user-supplied pattern or command. Give chunk-relative
%% locations because the surrounding file may have repeated sections.
references(#{note := Note,main := M,candidate := C}) when Note =/= <<>>,
        byte_size(Note) =< 1024,byte_size(M)+byte_size(C) =< ?SCAN_LIMIT ->
    case re:run(Note,<<"\\b[a-zA-Z][a-zA-Z0-9]{0,30}_[a-zA-Z0-9_]{1,32}\\b">>,
                [global,{capture,first,binary}]) of
        nomatch -> <<>>;
        {match,Hits} ->
            Names = lists:sublist(lists:uniq([K || [K] <- Hits]),3),
            iolist_to_binary([location(Key,M,C) || Key <- Names])
    end;
references(_) -> <<>>.

location(Key,M,C) ->
    Pattern = <<"\\b",Key/binary,"\\b">>,
    Found = [[Side," line ",integer_to_binary(newlines(binary:part(Text,0,N))+1)]
             || {Side,Text} <- [{"main",M},{"candidate",C}],
                {match,[{N,_}]} <- [re:run(Text,Pattern,[{capture,first,index}])]],
    case Found of
        [] -> [Key," is absent from both sides of this chunk. "];
        _ -> [Key," in this chunk on ",lists:join(" and ",Found),". "]
    end.

%% Local review prompts only. In particular a clean line merge can still
%% put clauses in the wrong order or discard a guard on a moved handler.
-spec review(binary(), map()) -> binary().
review(_, #{main := T, candidate := T}) ->
    <<"Both versions agree here. Check the surrounding lines for duplicate changes.">>;
review(_, #{main := M,candidate := C,base := B}) when B =/= <<>>, (M =:= <<>> orelse C =:= <<>>) ->
    <<"One version deletes this section. Check whether the other version still needs it.">>;
review(_, #{auto := {clicks,_}}) ->
    <<"Check that each button has one handler in click/2 and still checks the job and confirmation state.">>;
review(_, #{auto := {panel_clicks,_}}) ->
    <<"Check each panel action in click/2, including its state pattern and guards. Keep the fallback last.">>;
review(_, #{auto := {fields,_}}) ->
    <<"Check that both resets run together so an earlier selection or review cannot carry over.">>;
review(_, #{auto := {exports,_}}) ->
    <<"Check that each exported function exists with the listed arity in every build mode.">>;
review(_, #{main := B,base := B}) ->
    <<"Only the candidate changed this section. Check that it still works with nearby changes on main.">>;
review(_, #{candidate := B,base := B}) ->
    <<"Only main changed this section. Check that it still works with the surrounding candidate edits.">>;
review(Path,#{base := B,main := M,candidate := C}) ->
    case kind(Path) of
        erlang when byte_size(B)+byte_size(M)+byte_size(C) =< ?SCAN_LIMIT ->
            guidance([B,M,C]);
        _ -> <<"Check the numbered diff for omissions or duplicate lines before choosing a version.">>
    end.

guidance(Parts) ->
    Risks = [
        {<<"wb_slow_verifier">>, <<"Keep slow verification coverage as well as any stale button checks.">>},
        {<<"work_progress">>, <<"Keep progress and completion handlers together before the catch-all clause.">>},
        {<<"wb_rows, select">>, <<"Check that browsing other items during a merge cannot change the merge target.">>},
        {<<"wb_abort">>, <<"Check that cancellation stops at a safe point and cannot interrupt publication.">>},
        {<<"wb_accept">>, <<"Check that Accept stays unavailable until the selected item has been reviewed.">>},
        {<<"wb_question">>, <<"Keep one confirmation bar and check that every action remains reachable.">>},
        {<<"wb_pool_workers">>, <<"Check that changes to verifier settings stay disabled while a job runs.">>},
        {<<"-export(">>, <<"Compare public function names and arities with the definitions and callers.">>},
        {<<"?assert">>, <<"Check that the combined test still exercises both versions' assertions.">>},
        {<<"click(">>, <<"Check that the moved handlers retain their guards and each click runs only once.">>}
    ],
    case [Advice || {Key,Advice} <- Risks, lists:any(fun(T) -> binary:match(T,Key) =/= nomatch end, Parts)] of
        [First|_] -> First;
        [] -> <<"Check the combined logic for lost branches, duplicate clauses and changed return values.">>
    end.
