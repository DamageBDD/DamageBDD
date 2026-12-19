%% Three-way merge for one literal registry. A supported form is -export/1
%% or a single zero-argument clause returning a map, a list of exact-path
%% route tuples, or a list of supervisor maps with id and start. Entries are
%% indivisible and retain their original spelling. No source is evaluated.
-module(ecai_merge_structured).
-export([merge/4]).

-spec merge(term(), binary(), binary(), binary()) -> {ok, binary()} | {conflict, term()}.
merge(Key, Base, Current, Incoming) ->
    try
        B = read(Key, Base),
        L = read(Key, Current),
        R = read(Key, Incoming),
        Kinds = lists:usort([Kind || #{kind := Kind} <- [B,L,R]]),
        require(length(Kinds) =:= 1, different_containers),
        All = lists:usort(keys(B) ++ keys(L) ++ keys(R)),
        Families = lists:usort([element(1, K) || K <- All]),
        require(length(Families) =< 1, mixed_registries),
        Values = [{K, choose(K, value(K,B), value(K,L), value(K,R))} || K <- All],
        Kept = maps:from_list([{K,V} || {K,V} <- Values, V =/= absent]),
        Order = order(Families, keys(B), keys(L), keys(R), Kept),
        [Head,Tail] = [choose(layout, maps:get(F,B), maps:get(F,L), maps:get(F,R))
                       || F <- [head,tail]],
        Sep = separator(Head, B, L, R),
        Out = iolist_to_binary([Head, lists:join(Sep, [maps:get(K,Kept) || K <- Order]), Tail]),
        %% Reparse the splice and verify every identity and every selected entry.
        #{order := Order, entries := Kept} = read(Key, Out),
        {ok, Out}
    catch
        throw:{conflict,Reason} -> {conflict,Reason};
        error:_ -> {conflict,unsupported_structure}
    end.

require(true, _) -> ok;
require(false, Reason) -> conflict(Reason).
conflict(Reason) -> throw({conflict,Reason}).
keys(#{order := Keys}) -> Keys.
value(K, #{entries := Entries}) -> maps:get(K, Entries, absent).

choose(_, _, X, X) -> X;
choose(_, X, X, Y) -> Y;
choose(_, X, Y, X) -> Y;
choose(K, _, _, _) -> conflict({concurrent_edit,K}).

%% Bind additions to the next existing key, or to the end. A supervisor
%% starts children in list order, so parallel additions in the same gap
%% require operator review. Exact, non-overlapping paths can share a gap.
order(Families, Base, L, R, Kept) ->
    Index = maps:from_keys(Base, true),
    Left = gaps(Base, Index, L),
    Right = gaps(Base, Index, R),
    Ordered = Families =:= [child] orelse Families =:= [route],
    Deleted = lists:any(fun(K) -> not maps:is_key(K, Kept) end, Base),
    require(not (Ordered andalso Deleted andalso (Left =/= #{} orelse Right =/= #{})),
            ambiguous_delete_insert),
    Result = lists:append([
        combine(Families, maps:get(K,Left,[]), maps:get(K,Right,[])) ++
        [K || maps:is_key(K, Kept)]
        || K <- Base ++ [last]]),
    require(lists:sort(Result) =:= lists:sort(maps:keys(Kept)), inconsistent_positions),
    Result.

gaps(Base, Index, Keys) ->
    Present = maps:from_keys(Keys, true),
    require([K || K <- Base, maps:is_key(K,Present)] =:=
            [K || K <- Keys, maps:is_key(K,Index)], reordered_keys),
    {_, Gaps} = lists:foldr(fun(K, {Anchor, Acc}) ->
        case maps:is_key(K, Index) of
            true -> {K, Acc};
            false -> {Anchor, Acc#{Anchor => [K|maps:get(Anchor,Acc,[])]}}
        end
    end, {last,#{}}, Keys),
    Gaps.

combine(_, X, X) -> X;
combine(_, [], X) -> X;
combine(_, X, []) -> X;
combine([child], _, _) -> conflict(ambiguous_child_order);
combine(_, X, Y) -> interleave(X, Y).

%% Preserve relative order within each input. Replaying individual exact
%% registrations into the same gap produces a stable result in any order.
interleave([], Y) -> Y;
interleave(X, []) -> X;
interleave([A|As], [B|_] = Y) when A < B -> [A|interleave(As, Y)];
interleave(X, [B|Bs]) -> [B|interleave(X, Bs)].

%% Use Erlang's parser for shape and identity, and the original token text
%% for output. Unknown syntax, macros and dynamic values fail closed.
read(Key, Bin) ->
    {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list(Bin), {1,1}, [text,return]),
    Bin = text(Tokens),
    {ok, Form} = erl_parse:parse_form([T || T <- Tokens, not trivia(T)]),
    {Kind, Keys, Open, Close} = shape(Key, Form),
    {Start, Rest} = prefix(Open, Tokens, []),
    {End, Body} = prefix(Close, lists:reverse(Rest), []),
    Rows = fragments(lists:reverse(Body), 0, [], []),
    {Before, Values, Sep, After} = layout(Keys, Rows),
    Entries = maps:from_list(lists:zip(Keys, Values)),
    require(map_size(Entries) =:= length(Keys), duplicate_key),
    #{kind => Kind, order => Keys, entries => Entries, sep => Sep,
      head => <<(text(Start))/binary,Before/binary>>,
      tail => <<After/binary,(text(lists:reverse(End)))/binary>>}.

shape({attribute,export,_}, {attribute,_,export,Exports}) ->
    Keys = [{export,F,A} || {F,A} <- Exports, is_atom(F), A >= 0, A =< 255],
    require(length(Keys) =:= length(Exports), bad_export),
    {export, Keys, ['-',atom,'(','['], [dot,')',']']};
shape({function,N,0}, {function,_,N,0,[{clause,_,[],[],[Expr]}]}) ->
    Open = [atom,'(',')','->'],
    case Expr of
        {map,_,Fields} ->
            {map, [{map,K} || {K,_} <- fields(Fields)], Open ++ ['#','{'], [dot,'}']};
        _ ->
            {list, [entry(E) || E <- elements(Expr)], Open ++ ['['], [dot,']']}
    end;
shape(_, _) -> conflict(unsupported_structure).

elements({nil,_}) -> [];
elements({cons,_,H,T}) -> [H|elements(T)];
elements(_) -> conflict(expected_literal_list).

entry({tuple,_,[Path,{atom,_,_}|Options]}) when length(Options) =< 1 ->
    lists:foreach(fun literal/1, Options),
    P = case key(Path) of
        {string,S} -> list_to_binary(S);
        {binary,B} -> B;
        _ -> conflict(nonliteral_route)
    end,
    require(re:run(P, <<"^/([a-zA-Z0-9_.~-]+(/[a-zA-Z0-9_.~-]+)*)?\\z">>,
                   [{capture,none}]) =:= match, nonliteral_route),
    require(not lists:any(fun(Seg) -> Seg =:= <<".">> orelse Seg =:= <<"..">> end,
                          binary:split(P, <<"/">>, [global])), nonliteral_route),
    {route,P};
entry({map,_,Fields}) ->
    M = maps:from_list(fields(Fields)),
    {tuple,_,[{atom,_,_},{atom,_,_},Args]} = maps:get({atom,start}, M),
    _ = elements(Args),
    {child,key(maps:get({atom,id}, M))};
entry(_) -> conflict(unsupported_list_element).

fields(Fields) ->
    Pairs = [{key(K),V} || {map_field_assoc,_,K,V} <- Fields],
    require(length(Pairs) =:= length(Fields), nonliteral_map),
    require(map_size(maps:from_list(Pairs)) =:= length(Pairs), duplicate_key),
    lists:foreach(fun({_,V}) -> literal(V) end, Pairs),
    Pairs.

key({T,_,V}) when T =:= atom; T =:= integer; T =:= string -> {T,V};
key({bin,_,[]}) -> {binary,<<>>};
key({bin,_,[{bin_element,_,{string,_,S},default,default}]}) -> {binary,list_to_binary(S)};
key(_) -> conflict(nonliteral_key).

literal({T,_,_}) when T =:= float; T =:= char -> ok;
literal({nil,_}) -> ok;
literal({cons,_,_,_} = E) -> lists:foreach(fun literal/1, elements(E));
literal({tuple,_,Es}) -> lists:foreach(fun literal/1, Es);
literal({map,_,Fs}) -> _ = fields(Fs), ok;
literal(E) -> _ = key(E), ok.

trivia(T) -> lists:member(erl_scan:category(T), [white_space,comment]).
text(Ts) -> unicode:characters_to_binary([erl_scan:text(T) || T <- Ts]).

prefix([], Ts, Acc) -> {lists:reverse(Acc), Ts};
prefix([Kind|Rest] = Expected, [T|Ts], Acc) ->
    case trivia(T) of
        true -> prefix(Expected, Ts, [T|Acc]);
        false ->
            Kind = erl_scan:category(T),
            prefix(Rest, Ts, [T|Acc])
    end.

fragments([], 0, Row, Acc) -> lists:reverse([trim(Row)|Acc]);
fragments([T|Ts], D, Row, Acc) ->
    case erl_scan:category(T) of
        comment -> conflict(comment_inside_registry);
        ',' when D =:= 0 -> fragments(Ts, 0, [], [trim(Row)|Acc]);
        C when C =:= '('; C =:= '{'; C =:= '['; C =:= '<<' ->
            fragments(Ts, D+1, [T|Row], Acc);
        C when C =:= ')'; C =:= '}'; C =:= ']'; C =:= '>>' ->
            fragments(Ts, D-1, [T|Row], Acc);
        _ -> fragments(Ts, D, [T|Row], Acc)
    end.

trim(Rev) ->
    {Tail, Ts} = lists:splitwith(fun trivia/1, Rev),
    {Head, Body} = lists:splitwith(fun trivia/1, lists:reverse(Ts)),
    {text(Head), text(Body), text(lists:reverse(Tail))}.

layout([], [{<<>>,<<>>,WS}]) -> {WS, [], none, <<>>};
layout(_, [{Head,First,Tail}|Rest]) ->
    {Seps, End} = lists:mapfoldl(fun({Before,_,After}, Prev) ->
        {<<Prev/binary,",",Before/binary>>, After}
    end, Tail, Rest),
    Sep = case lists:usort(Seps) of
        [] -> none;
        [One] -> One;
        _ -> conflict(mixed_separators)
    end,
    {Head, [First|[V || {_,V,_} <- Rest]], Sep, End}.

separator(Head, B, L, R) ->
    case lists:usort([S || #{sep := S} <- [B,L,R], S =/= none]) of
        [S] -> S;
        [] ->
            case re:run(Head, <<"([\\r]?\\n[ \\t]*)\\z">>, [{capture,[1],binary}]) of
                {match,[WS]} -> <<",",WS/binary>>;
                nomatch -> <<", ">>
            end;
        _ -> conflict(mixed_separators)
    end.
