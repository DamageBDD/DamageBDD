%% Conservative insertion-only merge for dispatch functions. Only literal
%% first-argument atoms are disjoint. A run of clauses for one atom (including
%% its guards and access checks) is indivisible. Never sort within a run.
-module(ecai_merge_clauses).
-export([merge/4, merge/5]).

merge(Key, Base, Current, Incoming) ->
    merge(Key, Base, Current, Incoming, plain).

%% The caller must establish the same literal definition of ?TPL(Name) as
%% (filename:join("ui/dashboard", Name)) in all three dashboard sources.
merge({function, render_component, 2} = Key, B, C, I, trusted_dashboard_tpl) ->
    combine(Key, B, C, I, trusted_dashboard_tpl);
merge({function, _, Arity} = Key, B, C, I, plain) when Arity > 0 ->
    combine(Key, B, C, I, plain);
merge(_, _, _, _, _) ->
    {conflict, unsupported}.

combine(Key, B, C, I, Mode) ->
    try
        {Prefix, Base} = groups(Key, B, Mode),
        {Prefix, Current} = groups(Key, C, Mode),
        {Prefix, Incoming} = groups(Key, I, Mode),
        %% A single non-dispatch clause belongs to a different merge strategy.
        true = length(Current) > 1 andalso length(Incoming) > 1,
        Old = maps:from_list(Base),
        {Left, LKeys} = additions(Current, Base, Old, [], #{}, #{}),
        {Right, RKeys} = additions(Incoming, Base, Old, [], #{}, #{}),
        case lists:sort(maps:keys(maps:intersect(LKeys, RKeys))) of
            [] -> ok;
            [K | _] -> reject({overlapping_clause, K})
        end,
        Combined = lists:append([
            ordered(maps:get(K, Left, []), maps:get(K, Right, [])) ++ [Pair]
            || {K, _} = Pair <- Base
        ]),
        Bin = iolist_to_binary([Prefix | [Text || {_, Text} <- Combined]]),
        %% Reparse the exact bytes, including separators and comment boundaries.
        {Prefix, Combined} = groups(Key, Bin, Mode),
        {ok, Bin}
    catch
        throw:{reject, Why} -> {conflict, Why};
        error:_ -> {conflict, unsupported}
    end.

reject(Why) -> throw({reject, Why}).

%% Weave distinct keys without ever splitting or reordering a branch's groups.
ordered([], R) -> R;
ordered(L, []) -> L;
ordered([{A, _}=H|T], [{B, _}|_] = R) when A < B -> [H|ordered(T,R)];
ordered(L, [H|T]) -> [H|ordered(L,T)].

additions([], [], _, [], ByAnchor, Added) ->
    {ByAnchor, Added};
additions([Pair = {K, _} | Rest], [Pair | Base], Old, Pending, ByAnchor, Added) ->
    additions(Rest, Base, Old, [], ByAnchor#{K => lists:reverse(Pending)}, Added);
additions([{K, _} | _], _, Old, _, _, _) when is_map_key(K, Old) ->
    reject({changed_or_moved_clause, K});
additions([Pair = {K, _} | Rest], Base, Old, Pending, ByAnchor, Added) ->
    additions(Rest, Base, Old, [Pair | Pending], ByAnchor, Added#{K => true});
additions([], _, _, _, _, _) ->
    reject(missing_clause).

groups({function, Name, Arity}, Bin, Mode) ->
    {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list(Bin), {1, 1}, [text, return]),
    Code = [T || T <- Tokens, element(1, T) =/= white_space, element(1, T) =/= comment],
    {ok, {function, _, Name, Arity, Clauses}} = erl_parse:parse_form(expand(Code, Mode)),
    Starts = starts(Clauses, none, #{}, []),
    Offsets = boundaries(Tokens, Starts, Bin, 0, first, []),
    [{_, First} | _] = Offsets,
    {binary:part(Bin, 0, First), slices(Offsets, Bin)}.

%% Only expand the known dashboard call with a single literal string argument.
%% Other macros remain unparseable. No epp, file lookup, transforms or evaluation.
expand([{'?', A}, {var, _, 'TPL'}, {'(', _}, {string, _, _} = S, {')', _} | Rest],
       trusted_dashboard_tpl) ->
    [{'(', A}, {atom, A, filename}, {':', A}, {atom, A, join}, {'(', A},
     {string, A, "ui/dashboard"}, {',', A}, S, {')', A}, {')', A} | expand(Rest, trusted_dashboard_tpl)];
expand([{'?', _} | _], _) -> reject(unsupported);
expand([T | Rest], Mode) -> [T | expand(Rest, Mode)];
expand([], _) -> [].

%% Fallback is outside the literal-key namespace (including the atom fallback).
starts([{clause, A, Patterns, [], _}], _, _, Acc) ->
    Names = [V || {var, _, V} <- Patterns],
    Bound = [V || V <- Names, V =/= '_'],
    true = length(Names) =:= length(Patterns),
    true = length(Bound) =:= length(lists:usort(Bound)),
    lists:reverse([{erl_anno:location(A), fallback} | Acc]);
starts([{clause, A, [{atom, _, K} | _], _, _} | Rest], Prev, Seen, Acc) ->
    case {atom, K} of
        Prev -> starts(Rest, Prev, Seen, Acc);
        _ when is_map_key(K, Seen) -> reject({noncontiguous_clause, K});
        Key -> starts(Rest, Key, Seen#{K => true}, [{erl_anno:location(A), Key} | Acc])
    end;
starts(_, _, _, _) ->
    reject(unsupported).

%% Use parser-provided head locations, never a textual split at ';'. Include
%% same-line trailing comments with their owner. Preserve following blank lines,
%% indentation and comments with the next group. Verify the lexer is lossless.
boundaries([], [], Bin, Size, _, Acc) when Size =:= byte_size(Bin) ->
    lists:reverse(Acc);
boundaries([T | Ts], Starts, Bin, At, Prev, Acc) ->
    Text = unicode:characters_to_binary(erl_scan:text(T)),
    Next = At + byte_size(Text),
    Text = binary:part(Bin, At, Next - At),
    Loc = erl_scan:location(T),
    {Remaining, Out} = case Starts of
        [{Loc, Key} | Rest] -> {Rest, [{Key, cut(Bin, Prev, At)} | Acc]};
        _ -> {Starts, Acc}
    end,
    Last = case element(1, T) of
        white_space -> Prev;
        comment -> Prev;
        ';' -> {separator, Next};
        _ -> other
    end,
    boundaries(Ts, Remaining, Bin, Next, Last, Out).

cut(_, first, At) -> At;
cut(Bin, {separator, End}, At) ->
    case binary:match(binary:part(Bin, End, At - End), <<"\n">>) of
        {N, 1} -> End + N + 1;
        nomatch -> At
    end.

slices([{K, Start}, {_, End} = Head | T], Bin) ->
    [{K, binary:part(Bin, Start, End - Start)} | slices([Head | T], Bin)];
slices([{K, Start}], Bin) ->
    [{K, binary:part(Bin, Start, byte_size(Bin) - Start)}].
