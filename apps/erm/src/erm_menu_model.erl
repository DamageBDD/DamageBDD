%% Immutable menu snapshot. Filtering only permutes original positions, so
%% equal labels, a changing query and clipped previews cannot alias values.
-module(erm_menu_model).
-export([new/3, query/2, move/2, page/1, selection/1, choose/2, info/1]).

new(Items, Size, Rank) when is_list(Items), is_integer(Size), Size > 0, Size =< 20 ->
    Rows = list_to_tuple([prepare(I) || I <- Items]),
    query(#{rows => Rows, size => Size, rank => Rank}, <<>>).

prepare(B) when is_binary(B) -> prepare(#{label => B, value => B});
prepare(#{label := L, value := _} = Item) ->
    Label = line(L),
    Detail = line(maps:get(detail, Item, <<>>)),
    Name = fold(Label),
    Extra = fold([Detail, " ", maps:get(keywords, Item, <<>>)]),
    {Item#{label => Label, detail => Detail}, Name, Extra}.

line(Text) ->
    re:replace(unicode:characters_to_binary(Text), <<"[\\x00-\\x1f\\x7f]+">>, <<" ">>,
               [global, {return,binary}]).

fold(Text) ->
    string:casefold(unicode:characters_to_nfc_binary(Text)).

query(#{query := Text} = S, Text) -> S;
query(#{rows := Rows, rank := Rank} = S, Text) ->
    Words = string:lexemes(fold(Text), " \t\n\r"),
    Ids = lists:seq(1, tuple_size(Rows)),
    Visible = case Words of
        [] -> Ids;
        _ ->
            Scores = [{Score,I} || I <- Ids,
                          {_,Name,Extra} <- [element(I,Rows)],
                          Score <- [score(Words,Name,Extra,0)], Score =/= miss],
            Ordered = case Rank of true -> lists:keysort(1,Scores); false -> Scores end,
            [I || {_,I} <- Ordered]
    end,
    S#{query => Text, matches => list_to_tuple(Visible), pos => 1}.

%% Exact > prefix > substring > extra field > ordered abbreviation.
%% Each query word must match. An empty query always keeps provider order.
score([], _, _, Acc) -> Acc;
score([Word|Rest], Name, Extra, Acc) ->
    case weight(Word,Name,Extra) of
        miss -> miss;
        N -> score(Rest,Name,Extra,Acc+N)
    end.

weight(Name,Name,_) -> 0;
weight(Word,Name,Extra) ->
    case binary:match(Name,Word) of
        {0,_} -> 1;
        {_,_} -> 2;
        nomatch ->
            case binary:match(Extra,Word) of
                nomatch -> abbreviation(Word,Name);
                _ -> 3
            end
    end.

abbreviation(<<>>,_) -> 4;
abbreviation(<<C/utf8,Rest/binary>>, Name) ->
    case binary:split(Name, <<C/utf8>>) of
        [_,Tail] -> abbreviation(Rest,Tail);
        [_] -> miss
    end.

move(#{matches := {}} = S, _) -> S;
move(#{pos := P, size := Size, matches := Matches} = S, Dir) ->
    N = tuple_size(Matches),
    Next = case Dir of
        next -> P rem N + 1;
        previous -> (P + N - 2) rem N + 1;
        page_down -> min(N,P+Size);
        page_up -> max(1,P-Size)
    end,
    S#{pos => Next}.

info(#{pos := P, matches := M, rows := Rows}) ->
    {min(P,tuple_size(M)), tuple_size(M), tuple_size(Rows)}.

page(#{rows := Rows, matches := M, pos := P, size := Size}) ->
    Start = ((P-1) div Size)*Size + 1,
    [{Id,I=:=P,maps:without([value,keywords],Item)}
     || I <- lists:seq(Start,min(tuple_size(M),Start+Size-1)),
        Id <- [element(I,M)], {Item,_,_} <- [element(Id,Rows)]].

selection(#{matches := {}}) -> none;
selection(#{pos := P, matches := M} = S) -> choose(S,element(P,M)).

choose(#{rows := Rows} = S, Id) ->
    case lists:keymember(Id,1,page(S)) of
        true ->
            {#{value := Value},_,_} = element(Id,Rows),
            {ok,Value};
        false -> none
    end.
