%% A three-way merge on Erlang source. No candidate code is loaded or evaluated.
%% erl_scan interns atoms. Feed external source through a disposable VM (see CLI).
-module(ecai_semantic_merge).
-export([merge/4, plan/3, cli/0]).
-type content() :: binary() | absent.
-type result() :: {ok, content(), map()} | {conflict, map()}.
-define(LIMIT, 4194304).

%% A plan is all-or-nothing. Changes are Path => {Original, Proposed}.
%% Reads are explicit preconditions, Path => Original bytes or absent.
-spec plan(map(), map(), map()) -> {ok, map(), map()} | {conflict, map()}.
plan(Current, Changes, Reads) ->
    Stale = maps:fold(fun(Path, Expected, Acc) ->
        case maps:get(Path, Current, absent) =:= Expected of
            true -> Acc;
            false -> Acc#{Path => #{reason => stale_read}}
        end
    end, #{}, Reads),
    {Tree, Report, Errors} = maps:fold(fun(Path, {Base, Proposed}, {T, R, E}) ->
        case merge(Path, Base, maps:get(Path, Current, absent), Proposed) of
            {ok, absent, Info} -> {maps:remove(Path, T), R#{Path => Info}, E};
            {ok, Content, Info} -> {T#{Path => Content}, R#{Path => Info}, E};
            {conflict, Info} -> {T, R, E#{Path => Info}}
        end
    end, {Current, #{}, Stale}, Changes),
    case map_size(Errors) of
        0 -> {ok, Tree, Report};
        _ -> {conflict, Errors}
    end.

-spec merge(binary() | string(), content(), content(), content()) -> result().
merge(_, _, Same, Same) -> {ok, Same, #{strategy => identical}};
merge(_, Base, Current, Base) -> {ok, Current, #{strategy => keep_current}};
merge(_, Base, Base, New) -> {ok, New, #{strategy => fast_forward}};
merge(_, absent, _, _) -> conflict(add_add);
merge(_, _, absent, _) -> conflict(delete_modify);
merge(_, _, _, absent) -> conflict(modify_delete);
merge(Path, Base, Current, New) ->
    case filename:extension(Path) of
        <<".erl">> -> reconcile(Base, Current, New);
        ".erl" -> reconcile(Base, Current, New);
        _ -> conflict(content_overlap)
    end.

conflict(Reason) -> {conflict, #{reason => Reason}}.
ensure(true, _) -> ok;
ensure(false, Why) -> throw({review, Why}).

parse(Source, Side) ->
    ensure(byte_size(Source) =< ?LIMIT, {too_large, Side}),
    case ecai_merge_forms:split(Source) of
        {ok, Forms} ->
            case ecai_merge_forms:module(Forms) of
                {ok, Mod} -> {Mod, Forms};
                {error, Why} -> throw({review, {Side, Why}})
            end;
        {error, Why} -> throw({review, {Side, Why}})
    end.

reconcile(Bin, Ours, Theirs) ->
    try
        {Mod, Base} = parse(Bin, base),
        {M1, Left} = parse(Ours, current),
        {M2, Right} = parse(Theirs, incoming),
        ensure(Mod =:= M1 andalso Mod =:= M2, module_changed),
        B = maps:from_list(Base),
        L = maps:from_list(Left),
        R = maps:from_list(Right),
        %% Concurrent edits to records, macros, includes, conditional blocks
        %% or spec declarations need a reviewer. Treat whole functions as units.
        Static = static_attributes(Base),
        ensure(Static =:= static_attributes(Left)
            andalso Static =:= static_attributes(Right), attribute_context_changed),
        LeftAdds = additions(Base, B, Left, L),
        RightAdds = additions(Base, B, Right, R),
        ensure_anchors(LeftAdds, RightAdds),
        Context = context(Mod, Base),
        {Chunks, Details} = lists:mapfoldl(fun({Key, V}, Acc) ->
            Added = union_at(Key, LeftAdds, RightAdds),
            {Extra, Acc1} = lists:mapfoldl(fun(K, A) ->
                LV = maps:get(K, L, absent),
                RV = maps:get(K, R, absent),
                ensure(LV =:= absent orelse RV =:= absent orelse LV =:= RV,
                       {K, add_add}),
                {case LV of absent -> RV; _ -> LV end, A#{K => added}}
            end, Acc, Added),
            {Value, How} = pick(Key, V, maps:get(Key, L, absent),
                                maps:get(Key, R, absent), Context),
            Acc2 = case How of unchanged -> Acc1; _ -> Acc1#{Key => How} end,
            {[Extra, case Value of absent -> <<>>; _ -> Value end], Acc2}
        end, #{}, Base),
        Result = iolist_to_binary(Chunks),
        {FinalMod, Final} = parse(Result, candidate),
        Expected = lists:sort([K || K <- lists:usort(maps:keys(L) ++ maps:keys(R)),
            not maps:is_key(K, B) orelse (maps:is_key(K, L) andalso maps:is_key(K, R))]),
        ensure(FinalMod =:= Mod andalso lists:sort(keys(Final)) =:= Expected,
               candidate_structure_changed),
        {ok, Result, #{strategy => erlang_forms, module => Mod, forms => Details}}
    catch
        throw:{review, Reason} -> conflict(Reason);
        error:Failure -> conflict({parser_error, Failure})
    end.

keys(Forms) -> [K || {K,_} <- Forms].
static_attributes(Forms) ->
    [{K,V} || {K = {attribute,Name,_},V} <- Forms, Name =/= export].

%% Merge only a known use of this exact, unchanged macro body.
context(damage_dashboard, Base) ->
    Defines = [string:trim(V) || {{attribute,define,_},V} <- Base],
    Blocked = lists:any(fun
        ({{attribute, conditional, _}, _}) -> true;
        ({{attribute, undef, _}, _}) -> true;
        (_) -> false
    end, Base),
    case {Defines, Blocked} of
        {[<<"-define(TPL(Name), (filename:join(\"ui/dashboard\", Name))).">>], false} ->
            trusted_dashboard_tpl;
        _ -> normal
    end;
context(_, _) -> normal.

%% Keep base order, anchor a new function just before the next surviving form.
%% A removed function and a modified version of it conflict in pick/5.
additions(Base, B, Side, S) ->
    ensure([K || {K,_} <- Base, maps:is_key(K,S)] =:=
           [K || {K,_} <- Side, maps:is_key(K,B)], reordered_forms),
    ensure([K || {K={attribute,_,_},_} <- Base] =:=
           [K || {K={attribute,_,_},_} <- Side], attribute_layout_changed),
    {_, Adds} = lists:foldr(fun({K,_}, {Next,A}) ->
        case maps:is_key(K,B) of
            true -> {K,A};
            false ->
                ensure(element(1,K) =:= function andalso Next =/= none, {K,bad_anchor}),
                {Next,A#{Next => [K|maps:get(Next,A,[])]}}
        end
    end, {none,#{}}, Side),
    Adds.

ensure_anchors(A, B) ->
    Index = maps:from_list([{K,Anchor} || {Anchor, Ks} <- maps:to_list(A), K <- Ks]),
    maps:foreach(fun(Anchor,Ks) ->
        [ensure(maps:get(K,Index,Anchor) =:= Anchor, {K,different_anchors}) || K <- Ks]
    end,B).

union_at(Key, A, B) ->
    LA = maps:get(Key,A,[]),
    LB = maps:get(Key,B,[]),
    case LA =:= LB of
        true -> LA;
        false ->
            %% Unrelated function declarations have no dispatch order. Keep
            %% each side's order and break ties independently of argument order.
            ensure(not lists:any(fun(K) -> lists:member(K,LB) end,LA),
                   {Key,overlapping_additions}),
            weave(LA,LB)
    end.

weave([], R) -> R;
weave(L, []) -> L;
weave([A|As], [B|_]=R) when A < B -> [A|weave(As,R)];
weave(L, [B|Bs]) -> [B|weave(L,Bs)].

pick(_, V, V, V, _) -> {V,unchanged};
pick(_, _, Same, Same, _) -> {Same,identical};
pick(_, Base, Base, R, _) -> {R,incoming};
pick(_, Base, L, Base, _) -> {L,current};
pick(K, _, absent, _, _) -> throw({review,{K,delete_modify}});
pick(K, _, _, absent, _) -> throw({review,{K,modify_delete}});
pick(K={function,_,_}, B, L, R, Context) ->
    Dispatch = case {K,Context} of
        {{function,render_component,2},trusted_dashboard_tpl} ->
            ecai_merge_clauses:merge(K,B,L,R,trusted_dashboard_tpl);
        _ -> ecai_merge_clauses:merge(K,B,L,R)
    end,
    case Dispatch of
        {ok, Out} -> {Out,clause_insertions};
        {conflict,unsupported} -> structured(K,B,L,R);
        {conflict,Why} -> throw({review,{K,Why}})
    end;
pick(K={attribute,export,_}, B, L, R, _) -> structured(K,B,L,R);
pick(K,_,_,_,_) -> throw({review,{K,overlapping_edits}}).

structured(K,B,L,R) ->
    case ecai_merge_structured:merge(K,B,L,R) of
        {ok,Out} -> {Out,keyed_elements};
        {conflict,Why} -> throw({review,{K,Why}})
    end.

%% File protocol for the CLI. The working directory belongs to the caller.
%% Only the fixed input names below are read, no candidate path is evaluated.
cli() ->
    Read = fun(File) -> {ok,Bytes} = file:read_file(File), Bytes end,
    case merge(<<"input.erl">>,Read("base"),Read("current"),Read("incoming")) of
        {ok,Bytes,Report} ->
            ok = file:write_file("result",Bytes,[exclusive]),
            io:format("~0tp~n",[Report]), halt(0);
        {conflict,#{reason := Reason}} ->
            io:format("~0tp~n",[Reason]), halt(1)
    end.
